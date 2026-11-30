import AppKit
import AudioToolbox
import CoreAudio
import EarqCore
import Foundation

// MARK: - Real-time render context
//
// Everything the IOProc touches lives in one trivially-copyable struct allocated once
// (`UnsafeMutablePointer<IOContext>`). The callback performs no Swift allocation, no ARC
// traffic, no locks and no Objective-C messaging: it reads plain fields, does pointer
// arithmetic and calls the C11 `earq_engine_render`. Channel maps and scratch buffers are
// only rewritten while IO is stopped (format-generation quiesce). Counters are plain aligned
// 64-bit stores read by the watchdog off-thread (a benign torn-free race on arm64/x86_64).

struct ChannelMap {
    var buffer: Int32 = -1     // AudioBufferList index, -1 = unmapped
    var channel: Int32 = 0     // channel offset inside the (possibly interleaved) buffer
    var stride: Int32 = 1      // channels per frame in that buffer
    var valid: Bool { buffer >= 0 && stride > 0 && channel < stride }
}

struct IOContext {
    var engine: OpaquePointer?
    var gate: Int32 = 1                 // non-zero: output silence (quiesce / format change)
    var heartbeat: UInt64 = 0           // incremented every IO cycle (watchdog)
    var zeroInputCycles: UInt64 = 0     // cycles whose captured input was all zeros (TCC heuristic)
    var liveInputCycles: UInt64 = 0     // cycles with any non-zero captured sample
    var invalidBufferCycles: UInt64 = 0 // cycles dropped because a mapped buffer was null/short
    var inL = ChannelMap(), inR = ChannelMap(), outL = ChannelMap(), outR = ChannelMap()
    var maxFrames: UInt32 = 0
    var scratchL: UnsafeMutablePointer<Float>?
    var scratchR: UnsafeMutablePointer<Float>?

    static func allocate(maxFrames: UInt32) -> UnsafeMutablePointer<IOContext> {
        let p = UnsafeMutablePointer<IOContext>.allocate(capacity: 1)
        p.initialize(to: IOContext())
        p.pointee.maxFrames = maxFrames
        p.pointee.scratchL = .allocate(capacity: Int(maxFrames))
        p.pointee.scratchR = .allocate(capacity: Int(maxFrames))
        p.pointee.scratchL!.initialize(repeating: 0, count: Int(maxFrames))
        p.pointee.scratchR!.initialize(repeating: 0, count: Int(maxFrames))
        return p
    }
}

@inline(__always)
private func mappedSamples(_ abl: UnsafeMutableAudioBufferListPointer, _ m: ChannelMap, frames: UInt32)
    -> UnsafeMutablePointer<Float>? {
    guard m.valid, Int(m.buffer) < abl.count else { return nil }
    let b = abl[Int(m.buffer)]
    guard let data = b.mData, Int(b.mDataByteSize) >= Int(frames) * Int(m.stride) * 4 else { return nil }
    return data.assumingMemoryBound(to: Float.self) + Int(m.channel)
}

/// The audio-thread body shared by the Core Audio IOProc and the simulated backend.
func earqdRender(_ ctx: UnsafeMutablePointer<IOContext>,
                 _ input: UnsafePointer<AudioBufferList>?,
                 _ output: UnsafeMutablePointer<AudioBufferList>?) {
    ctx.pointee.heartbeat &+= 1
    guard let output else { return }
    let outs = UnsafeMutableAudioBufferListPointer(output)
    var i = 0
    while i < outs.count {
        if let d = outs[i].mData { memset(d, 0, Int(outs[i].mDataByteSize)) }
        i += 1
    }
    guard ctx.pointee.gate == 0, let engine = ctx.pointee.engine,
          let sl = ctx.pointee.scratchL, let sr = ctx.pointee.scratchR else { return }
    let mapL = ctx.pointee.outL, mapR = ctx.pointee.outR
    guard mapL.valid, Int(mapL.buffer) < outs.count else { return }
    let frames = outs[Int(mapL.buffer)].mDataByteSize / UInt32(4 * mapL.stride)
    guard frames > 0, let oL = mappedSamples(outs, mapL, frames: frames) else {
        ctx.pointee.invalidBufferCycles &+= 1; return
    }
    let oR = mappedSamples(outs, mapR, frames: frames)
    var iL: UnsafeMutablePointer<Float>? = nil, iR: UnsafeMutablePointer<Float>? = nil
    if let input {
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        iL = mappedSamples(ins, ctx.pointee.inL, frames: frames)
        iR = mappedSamples(ins, ctx.pointee.inR, frames: frames) ?? iL
    }
    let inStrideL = Int(ctx.pointee.inL.stride), inStrideR = Int(ctx.pointee.inR.valid ? ctx.pointee.inR.stride : ctx.pointee.inL.stride)
    let outStrideL = Int(mapL.stride), outStrideR = Int(mapR.stride)
    let maxFrames = ctx.pointee.maxFrames
    var nonZero = false
    var done: UInt32 = 0
    while done < frames {
        let n = min(frames - done, maxFrames)
        var f = 0
        if let iL, let iR {
            while f < Int(n) {
                let l = iL[(Int(done) + f) * inStrideL], r = iR[(Int(done) + f) * inStrideR]
                if l != 0 || r != 0 { nonZero = true }
                sl[f] = l; sr[f] = r
                f += 1
            }
            earq_engine_render(engine, sl, sr, sl, sr, n)
        } else {
            earq_engine_render(engine, nil, nil, sl, sr, n)
        }
        f = 0
        if let oR {
            while f < Int(n) {
                oL[(Int(done) + f) * outStrideL] = sl[f]
                oR[(Int(done) + f) * outStrideR] = sr[f]
                f += 1
            }
        } else { // mono output: fold down
            while f < Int(n) { oL[(Int(done) + f) * outStrideL] = 0.5 * (sl[f] + sr[f]); f += 1 }
        }
        done += n
    }
    if iL != nil {
        if nonZero { ctx.pointee.liveInputCycles &+= 1 } else { ctx.pointee.zeroInputCycles &+= 1 }
    }
}

/// C-convention IOProc: no captures, the context arrives as clientData.
private let earqdIOProc: AudioDeviceIOProc = { _, _, inInputData, _, outOutputData, _, clientData in
    guard let clientData else { return noErr }
    earqdRender(clientData.assumingMemoryBound(to: IOContext.self), inInputData, outOutputData)
    return noErr
}

// MARK: - Backend abstraction

struct OutputDevice: Equatable { var uid: String; var name: String; var rate: Double }
struct AppProcess: Equatable { var bundleID: String; var name: String; var pid: Int32; var runningOutput: Bool }

/// What the backend currently has (desired state lives in the daemon).
struct AudioSnapshot: Equatable {
    var outputUID: String?
    var outputPresent = false
    var outputName: String?
    var aggregateReady = false
    var aggregateError: String?
    var tapSource: String?
    var tapAttached = false
    var tapError: String?
    var tapPIDs: [Int32] = []
    var sourcePresent = false
    var sourceRunningOutput = false
    var ioRunning = false
    var sampleRate: Double = 0
    var formatGeneration = 0
    var formatError: String?
}

/// Events are delivered on the daemon's control queue.
protocol AudioBackendDelegate: AnyObject {
    func backendDevicesChanged()
    func backendProcessesChanged()
    func backendFormatChanged()
}

/// All methods are called on the daemon's control queue only.
protocol AudioBackend: AnyObject {
    var delegate: AudioBackendDelegate? { get set }
    var context: UnsafeMutablePointer<IOContext> { get }
    var snapshot: AudioSnapshot { get }
    func start(queue: DispatchQueue)
    func outputDevices() -> [OutputDevice]
    func apps() -> [AppProcess]
    /// Build/tear down the private aggregate for `outputUID` and attach/detach the tap for `tapSource`
    /// (bundle ID or "system"). Topology changes leave IO stopped; the daemon restarts it.
    func configure(outputUID: String?, tapSource: String?)
    /// Quiesce on a format-generation change and re-validate. Leaves IO stopped.
    func revalidateFormat()
    func setIO(_ on: Bool)
    func shutdown()
}

// MARK: - Core Audio helpers

enum CA {
    static func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                     _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: el)
    }
    static func scalar<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T,
                          scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var a = addr(sel, scope); var v = initial; var size = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
        return st == noErr ? v : nil
    }
    static func ids(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = addr(sel, scope); var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &out) == noErr else { return [] }
        return Array(out.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel); var v: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr, let s = v else { return nil }
        return s.takeRetainedValue() as String
    }
    /// Channels per buffer from kAudioDevicePropertyStreamConfiguration (the IOProc's ABL layout).
    static func streamLayout(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [Int] {
        var a = addr(kAudioDevicePropertyStreamConfiguration, scope); var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return [] }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.map { Int($0.mNumberChannels) }
    }
    static func streamFormats(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [AudioStreamBasicDescription] {
        ids(dev, kAudioDevicePropertyStreams, scope: scope).compactMap {
            scalar($0, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
        }
    }
    static func err(_ s: OSStatus) -> String {
        let n = UInt32(bitPattern: s)
        let chars = [24, 16, 8, 0].map { UInt8((n >> $0) & 0xFF) }
        if chars.allSatisfy({ $0 >= 32 && $0 < 127 }) { return "'\(String(decoding: chars, as: UTF8.self))' (\(s))" }
        return "\(s)"
    }
}

/// Maps the first two channels of a buffer layout to L/R.
func channelMaps(layout: [Int]) -> (ChannelMap, ChannelMap) {
    var maps: [ChannelMap] = []
    for (b, n) in layout.enumerated() where n > 0 {
        for c in 0..<n where maps.count < 2 { maps.append(ChannelMap(buffer: Int32(b), channel: Int32(c), stride: Int32(n))) }
        if maps.count == 2 { break }
    }
    return (maps.first ?? ChannelMap(), maps.count > 1 ? maps[1] : ChannelMap())
}

func validatePCM(_ f: AudioStreamBasicDescription) -> String? {
    if f.mFormatID != kAudioFormatLinearPCM { return "stream format is not linear PCM" }
    if f.mFormatFlags & kAudioFormatFlagIsFloat == 0 || f.mBitsPerChannel != 32 { return "stream format is not float32" }
    if f.mChannelsPerFrame == 0 { return "stream has no channels" }
    return nil
}

// MARK: - Core Audio backend

/// Persistent private aggregate (clock master = output.device) + dynamic private process tap.
@available(macOS 14.4, *)
final class CoreAudioBackend: AudioBackend {
    weak var delegate: AudioBackendDelegate?
    let context: UnsafeMutablePointer<IOContext>
    private(set) var snapshot = AudioSnapshot()
    private var queue: DispatchQueue!

    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapUUID: String?
    private var tapProcesses: [AudioObjectID] = []
    private var tapSourceActual: String?
    private var formatValid = false

    private var systemListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var aggregateListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var processListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private let aggregateUID = "com.earq.earqd.aggregate.\(getpid())"

    init(maxFrames: UInt32) { context = IOContext.allocate(maxFrames: maxFrames) }

    func start(queue: DispatchQueue) {
        self.queue = queue
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            addSystemListener(sel) { [weak self] in self?.delegate?.backendDevicesChanged() }
        }
        // macOS 14.4–15.x: no processRestoreEnabled, so follow the process list ourselves.
        addSystemListener(kAudioHardwarePropertyProcessObjectList) { [weak self] in
            self?.refreshProcessListeners(); self?.delegate?.backendProcessesChanged()
        }
    }

    private func addSystemListener(_ sel: AudioObjectPropertySelector, _ f: @escaping () -> Void) {
        var a = CA.addr(sel)
        let block: AudioObjectPropertyListenerBlock = { _, _ in f() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block) == noErr {
            systemListeners.append((a, block))
        }
    }

    // MARK: discovery

    func outputDevices() -> [OutputDevice] {
        CA.ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).compactMap { id in
            guard id != aggregateID,
                  !CA.ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).isEmpty,
                  let uid = CA.string(id, kAudioDevicePropertyDeviceUID), !uid.hasPrefix("com.earq.earqd.") else { return nil }
            return OutputDevice(uid: uid, name: CA.string(id, kAudioObjectPropertyName) ?? uid,
                                rate: CA.scalar(id, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0)
        }
    }

    private func deviceID(uid: String) -> AudioObjectID? {
        CA.ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).first {
            CA.string($0, kAudioDevicePropertyDeviceUID) == uid
        }
    }

    private struct ProcessInfo_ { var id: AudioObjectID; var pid: Int32; var bundleID: String; var running: Bool }

    private func processes() -> [ProcessInfo_] {
        CA.ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).map { id in
            ProcessInfo_(id: id, pid: CA.scalar(id, kAudioProcessPropertyPID, pid_t(-1)) ?? -1,
                         bundleID: CA.string(id, kAudioProcessPropertyBundleID) ?? "",
                         running: (CA.scalar(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0)
        }
    }

    private var selfProcessObject: AudioObjectID? {
        var a = CA.addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid(); var out = AudioObjectID(kAudioObjectUnknown); var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let s = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a,
                                           UInt32(MemoryLayout<pid_t>.size), &pid, &size, &out)
        return s == noErr && out != kAudioObjectUnknown ? out : nil
    }

    func apps() -> [AppProcess] {
        var seen = Set<String>()
        return processes().compactMap { p in
            guard !p.bundleID.isEmpty, p.pid != getpid(), seen.insert(p.bundleID).inserted else { return nil }
            let name = NSRunningApplication(processIdentifier: p.pid)?.localizedName ?? p.bundleID
            return AppProcess(bundleID: p.bundleID, name: name, pid: p.pid, runningOutput: p.running)
        }
    }

    private func matching(_ source: String, _ all: [ProcessInfo_]) -> [ProcessInfo_] {
        source == "system" ? all.filter { $0.pid != getpid() } : all.filter { $0.bundleID == source }
    }

    /// IsRunningOutput listeners on the processes that feed the tap (idle-sleep gating).
    private func refreshProcessListeners() {
        let want = Set(snapshot.tapSource.map { matching($0, processes()).map(\.id) } ?? [])
        for (id, block) in processListeners where !want.contains(id) {
            var a = CA.addr(kAudioProcessPropertyIsRunningOutput)
            AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)
            processListeners[id] = nil
        }
        for id in want where processListeners[id] == nil {
            var a = CA.addr(kAudioProcessPropertyIsRunningOutput)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.updateRunningOutput(); self?.delegate?.backendProcessesChanged()
            }
            if AudioObjectAddPropertyListenerBlock(id, &a, queue, block) == noErr { processListeners[id] = block }
        }
        updateRunningOutput()
    }

    private func updateRunningOutput() {
        guard let src = snapshot.tapSource else { snapshot.sourcePresent = false; snapshot.sourceRunningOutput = false; return }
        let m = matching(src, processes())
        snapshot.sourcePresent = src == "system" || !m.isEmpty
        snapshot.sourceRunningOutput = m.contains { $0.running }
    }

    // MARK: topology

    func configure(outputUID: String?, tapSource: String?) {
        let dev = outputUID.flatMap(deviceID(uid:))
        snapshot.outputUID = outputUID
        snapshot.outputPresent = dev != nil
        snapshot.outputName = dev.flatMap { CA.string($0, kAudioObjectPropertyName) }

        let aggregateStale = aggregateID != kAudioObjectUnknown &&
            (dev == nil || snapshot.aggregateError != nil || outputUID != aggregateOutputUID)
        if aggregateStale { destroyAggregate() }
        if aggregateID == kAudioObjectUnknown, let uid = outputUID, dev != nil { createAggregate(outputUID: uid) }

        snapshot.tapSource = tapSource
        refreshProcessListeners()
        reconcileTap(tapSource)
    }

    private var aggregateOutputUID: String?

    private func createAggregate(outputUID: String) {
        var desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "earqd",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: 1,          // dies with the process (crash safety)
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID, // explicit clock master
            kAudioAggregateDeviceClockDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapAutoStartKey: 0,
        ]
        // A tap that outlived the previous aggregate (route change) goes straight into the composition.
        if let uid = tapUUID {
            desc[kAudioAggregateDeviceTapListKey] = [[kAudioSubTapUIDKey: uid, kAudioSubTapDriftCompensationKey: 1]]
        }
        var id = AudioObjectID(kAudioObjectUnknown)
        let s = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id)
        guard s == noErr, id != kAudioObjectUnknown else {
            snapshot.aggregateError = "AudioHardwareCreateAggregateDevice failed: \(CA.err(s))"; return
        }
        aggregateID = id; aggregateOutputUID = outputUID
        var proc: AudioDeviceIOProcID?
        let ps = AudioDeviceCreateIOProcID(id, earqdIOProc, UnsafeMutableRawPointer(context), &proc)
        guard ps == noErr, let proc else {
            snapshot.aggregateError = "AudioDeviceCreateIOProcID failed: \(CA.err(ps))"; destroyAggregate(); return
        }
        procID = proc
        snapshot.aggregateReady = true; snapshot.aggregateError = nil
        snapshot.tapAttached = tapUUID != nil
        for (sel, scope) in [(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
                             (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput),
                             (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput),
                             (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal)] {
            var a = CA.addr(sel, scope)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                self.context.pointee.gate = 1      // gate immediately; daemon quiesces + revalidates
                self.delegate?.backendFormatChanged()
            }
            if AudioObjectAddPropertyListenerBlock(id, &a, queue, block) == noErr { aggregateListeners.append((a, block)) }
        }
        validateFormat()
    }

    private func destroyAggregate() {
        setIO(false)
        detachTapFromAggregate()
        for (a, block) in aggregateListeners {
            var a = a; AudioObjectRemovePropertyListenerBlock(aggregateID, &a, queue, block)
        }
        aggregateListeners.removeAll()
        if let p = procID { AudioDeviceDestroyIOProcID(aggregateID, p); procID = nil }
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown); aggregateOutputUID = nil
        snapshot.aggregateReady = false; snapshot.aggregateError = nil
        snapshot.tapAttached = false; formatValid = false
        clearMaps()
    }

    private func reconcileTap(_ source: String?) {
        guard let source, aggregateID != kAudioObjectUnknown else { destroyTap(); return }
        let all = processes()
        let m = matching(source, all)
        if source != "system" && m.isEmpty { destroyTap(); snapshot.tapError = nil; return }
        // system mode taps everything except our own process object (feedback-loop guard)
        let wantIDs = source == "system" ? (selfProcessObject.map { [$0] } ?? []) : m.map(\.id).sorted()
        if tapID != kAudioObjectUnknown && tapProcesses == wantIDs && tapSourceActual == source && snapshot.tapAttached { return }
        destroyTap()
        let desc = source == "system"
            ? CATapDescription(stereoGlobalTapButExcludeProcesses: wantIDs)
            : CATapDescription(stereoMixdownOfProcesses: wantIDs)
        desc.name = "earqd tap"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        let uuid = UUID(); desc.uuid = uuid
        var id = AudioObjectID(kAudioObjectUnknown)
        let s = AudioHardwareCreateProcessTap(desc, &id)
        guard s == noErr, id != kAudioObjectUnknown else {
            snapshot.tapError = "AudioHardwareCreateProcessTap failed: \(CA.err(s)) (system audio recording permission?)"; return
        }
        tapID = id; tapUUID = uuid.uuidString; tapProcesses = wantIDs; tapSourceActual = source
        snapshot.tapPIDs = source == "system" ? [] : m.map(\.pid)
        attachTap()
    }

    /// Dynamic attach via kAudioAggregateDevicePropertyTapList, then drift compensation on the sub-tap.
    private func attachTap() {
        guard let uid = tapUUID else { return }
        setIO(false)
        var a = CA.addr(kAudioAggregateDevicePropertyTapList)
        var list = [uid] as CFArray
        let s = withUnsafePointer(to: &list) { AudioObjectSetPropertyData(aggregateID, &a, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0) }
        guard s == noErr else { snapshot.tapError = "attaching tap failed: \(CA.err(s))"; return }
        // equivalent of kAudioSubTapDriftCompensationKey = 1 in a static composition
        for sub in CA.ids(aggregateID, kAudioAggregateDevicePropertySubTapList) {
            var d = CA.addr(kAudioSubTapPropertyDriftCompensation); var one: UInt32 = 1
            AudioObjectSetPropertyData(sub, &d, 0, nil, UInt32(MemoryLayout<UInt32>.size), &one)
        }
        snapshot.tapAttached = true; snapshot.tapError = nil
        validateFormat()
    }

    private func detachTapFromAggregate() {
        guard aggregateID != kAudioObjectUnknown, snapshot.tapAttached else { return }
        setIO(false)
        var a = CA.addr(kAudioAggregateDevicePropertyTapList)
        var list = [] as CFArray
        _ = withUnsafePointer(to: &list) { AudioObjectSetPropertyData(aggregateID, &a, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0) }
        snapshot.tapAttached = false
        validateFormat()
    }

    private func destroyTap() {
        detachTapFromAggregate()
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown); tapUUID = nil; tapProcesses = []; tapSourceActual = nil
        snapshot.tapAttached = false; snapshot.tapPIDs = []
    }

    // MARK: format generation

    private func clearMaps() {
        context.pointee.gate = 1
        context.pointee.inL = ChannelMap(); context.pointee.inR = ChannelMap()
        context.pointee.outL = ChannelMap(); context.pointee.outR = ChannelMap()
    }

    /// Requires IO stopped. Validates ASBDs and the channel mapping, publishes new maps.
    @discardableResult
    private func validateFormat() -> Bool {
        setIO(false)
        clearMaps()
        formatValid = false
        snapshot.formatGeneration += 1
        guard aggregateID != kAudioObjectUnknown else { return false }
        let rate = CA.scalar(aggregateID, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0
        guard rate >= 1000, rate <= 768_000 else { snapshot.formatError = "invalid nominal sample rate \(rate)"; return false }
        let outFormats = CA.streamFormats(aggregateID, kAudioObjectPropertyScopeOutput)
        guard let of = outFormats.first else { snapshot.formatError = "aggregate has no output stream"; return false }
        if let e = validatePCM(of) { snapshot.formatError = "output: \(e)"; return false }
        let (oL, oR) = channelMaps(layout: CA.streamLayout(aggregateID, kAudioObjectPropertyScopeOutput))
        guard oL.valid else { snapshot.formatError = "output channel mapping failed"; return false }
        var iL = ChannelMap(), iR = ChannelMap()
        if snapshot.tapAttached {
            if let f = CA.streamFormats(aggregateID, kAudioObjectPropertyScopeInput).first, let e = validatePCM(f) {
                snapshot.formatError = "tap input: \(e)"; return false
            }
            (iL, iR) = channelMaps(layout: CA.streamLayout(aggregateID, kAudioObjectPropertyScopeInput))
        }
        context.pointee.outL = oL; context.pointee.outR = oR
        context.pointee.inL = iL; context.pointee.inR = iR
        snapshot.sampleRate = rate
        snapshot.formatError = nil
        formatValid = true
        return true
    }

    func revalidateFormat() {
        guard aggregateID != kAudioObjectUnknown else { return }
        let alive = CA.scalar(aggregateID, kAudioDevicePropertyDeviceIsAlive, UInt32(1)) ?? 0
        if alive == 0 { destroyAggregate(); return }
        validateFormat()
    }

    // MARK: IO

    func setIO(_ on: Bool) {
        guard let p = procID, aggregateID != kAudioObjectUnknown else { snapshot.ioRunning = false; return }
        if on && !snapshot.ioRunning && formatValid {
            context.pointee.gate = 0
            let s = AudioDeviceStart(aggregateID, p)
            snapshot.ioRunning = s == noErr
            if s != noErr { context.pointee.gate = 1; snapshot.formatError = "AudioDeviceStart failed: \(CA.err(s))" }
        } else if !on && snapshot.ioRunning {
            context.pointee.gate = 1
            AudioDeviceStop(aggregateID, p) // returns once the IOProc is no longer running
            snapshot.ioRunning = false
        }
    }

    func shutdown() {
        destroyTap()
        destroyAggregate()
        for (id, block) in processListeners {
            var a = CA.addr(kAudioProcessPropertyIsRunningOutput); AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)
        }
        processListeners.removeAll()
        for (a, block) in systemListeners {
            var a = a; AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block)
        }
        systemListeners.removeAll()
    }
}

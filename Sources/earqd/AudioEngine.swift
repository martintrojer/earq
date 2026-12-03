import AppKit
import AudioToolbox
import CoreAudio
import EarqCore
import Foundation

// MARK: - Real-time boundary
//
// The IOProc is the C11 function `earq_io_proc` (Sources/earq_dsp/io.c): no Swift runtime on
// the audio thread. The gate and IO statistics are C11 atomics reached only through earq_io_*.
// Layouts are published with IO quiesced and re-validated against every callback's buffers.

func makeIO(_ engine: OpaquePointer, maxFrames: UInt32) -> OpaquePointer {
    guard let io = earq_io_create(engine, maxFrames) else { fatalError("earq_io_create failed") }
    return io
}

func ioStats(_ io: OpaquePointer) -> earq_io_stats {
    var s = earq_io_stats()
    earq_io_read_stats(io, &s)
    return s
}

/// Publishes a buffer layout (channels per buffer). Requires IO stopped.
@discardableResult
func publishLayout(_ io: OpaquePointer, input: [Int], output: [Int]) -> Bool {
    let i = input.map { UInt32($0) }, o = output.map { UInt32($0) }
    return i.withUnsafeBufferPointer { ip in
        o.withUnsafeBufferPointer { op in
            earq_io_set_layout(io, ip.baseAddress, UInt32(i.count), op.baseAddress, UInt32(o.count)) == EARQ_OK
        }
    }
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
    /// Bumped each time an aggregate is created: tone arming is bound to one route instance.
    var aggregateInstance = 0
    var aggregateError: String?
    var tapSource: InputSource?
    var tapAttached = false
    var tapError: String?
    var tapPIDs: [Int32] = []
    var sourcePresent = false
    var sourceRunningOutput = false
    /// IO may still be running: true until AudioDeviceStop or AudioDeviceDestroyIOProcID succeeds.
    var ioRunning = false
    /// Last AudioDeviceStart failure (cleared by a successful start); not a format problem.
    var ioStartError: String?
    /// IO teardown failed: the gate stays closed and nothing that needs quiesced IO
    /// (layout, engine reset, IOProc replacement) may happen until quiescence is confirmed.
    var ioStopError: String?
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
    /// The C11 IO boundary shared with the audio thread.
    var io: OpaquePointer { get }
    var snapshot: AudioSnapshot { get }
    func start(queue: DispatchQueue)
    func outputDevices() -> [OutputDevice]
    func apps() -> [AppProcess]
    /// Build/tear down the private aggregate for `outputUID` and attach/detach the tap for `tapSource`
    /// (one app or all apps). Topology changes leave IO stopped; the daemon restarts it.
    /// Returns false if teardown couldn't finish and configuration needs to be retried.
    func configure(outputUID: String?, tapSource: InputSource?) -> Bool
    /// Quiesce on a format-generation change and re-validate. Returns false if it needs to be
    /// retried; a reportable format error with IO safely stopped is not a deferred revalidation.
    func revalidateFormat() -> Bool
    /// Start/stop the IOProc. A failed start sets `ioStartError`; a failed stop keeps the gate
    /// closed, leaves `ioRunning` true and sets `ioStopError`.
    func setIO(_ on: Bool)
    /// Poll state that Core Audio property listeners can miss (notably IsRunningOutput on
    /// process objects). Returns true if topology changed and needs full reconciliation.
    func poll(full: Bool) -> Bool
    func shutdown()
}

// MARK: - Core Audio helpers

enum CA {
    static func addr(
        _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: el)
    }
    static func scalar<T>(
        _ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> T? {
        var a = addr(sel, scope); var v = initial; var size = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
        return st == noErr ? v : nil
    }
    static func ids(
        _ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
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
    static func streamFormats(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [AudioStreamBasicDescription]
    {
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

/// Feedback guard for `input.source = system`: the global tap must exclude earqd's own process
/// object. If Core Audio cannot resolve it, refuse to tap (fail closed) rather than tap everything.
func systemTapExclusion(selfObject: AudioObjectID?) throws -> [AudioObjectID] {
    guard let o = selfObject, o != AudioObjectID(kAudioObjectUnknown) else {
        throw EarqError(
            "self_exclusion_failed",
            "cannot resolve earqd's own Core Audio process object; refusing a system-wide tap (feedback guard)")
    }
    return [o]
}

func validatePCM(_ f: AudioStreamBasicDescription) -> String? {
    if f.mFormatID != kAudioFormatLinearPCM { return "stream format is not linear PCM" }
    if f.mFormatFlags & kAudioFormatFlagIsFloat == 0 || f.mBitsPerChannel != 32 {
        return "stream format is not float32"
    }
    if f.mChannelsPerFrame == 0 { return "stream has no channels" }
    return nil
}

/// Called after attempting stop, with the gate closed. Keep the handle even if stop
/// succeeded: a failed destroy must be retried before replacing that IOProc.
func destroyQuiescingIOProc(_ snapshot: inout AudioSnapshot, _ destroy: () -> OSStatus) -> Bool {
    let status = destroy()
    guard status == noErr else {
        if snapshot.ioStopError == nil || !snapshot.ioRunning {
            snapshot.ioStopError = "AudioDeviceDestroyIOProcID failed: \(CA.err(status))"
        }
        return false
    }
    snapshot.ioRunning = false
    snapshot.ioStopError = nil
    return true
}

/// A route teardown was canceled (the desired route is the retained aggregate again) after the
/// stop was confirmed but before the IOProc could be destroyed. That IOProc is quiesced and still
/// valid, so clear the teardown error and let the daemon resume it; nothing else would retry it.
func resumeRetainedIOProc(_ snapshot: inout AudioSnapshot) {
    if !snapshot.ioRunning && snapshot.ioStopError != nil { snapshot.ioStopError = nil }
}

// MARK: - Core Audio backend

/// Persistent private aggregate (clock master = output.device) + dynamic private process tap.
@available(macOS 14.4, *)
final class CoreAudioBackend: AudioBackend {
    weak var delegate: AudioBackendDelegate?
    let io: OpaquePointer
    private(set) var snapshot = AudioSnapshot()
    private var queue: DispatchQueue!

    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapUUID: String?
    private var tapProcesses: [AudioObjectID] = []
    private var tapSourceActual: InputSource?
    private var formatValid = false

    private var systemListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var aggregateListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var processListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var errorRetryAt: TimeInterval = 0
    private var errorRetries = 0
    private let aggregateUID = "com.earq.earqd.aggregate.\(getpid())"

    init(engine: OpaquePointer, maxFrames: UInt32) { io = makeIO(engine, maxFrames: maxFrames) }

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
                let uid = CA.string(id, kAudioDevicePropertyDeviceUID), !uid.hasPrefix("com.earq.earqd.")
            else { return nil }
            return OutputDevice(
                uid: uid, name: CA.string(id, kAudioObjectPropertyName) ?? uid,
                rate: CA.scalar(id, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0)
        }
    }

    private func deviceID(uid: String) -> AudioObjectID? {
        CA.ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).first {
            CA.string($0, kAudioDevicePropertyDeviceUID) == uid
        }
    }

    private struct ProcessInfo_ { var id: AudioObjectID; var pid: Int32; var bundleID: String?; var running: Bool }

    private func processes() -> [ProcessInfo_] {
        CA.ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).map { id in
            ProcessInfo_(
                id: id, pid: CA.scalar(id, kAudioProcessPropertyPID, pid_t(-1)) ?? -1,
                bundleID: CA.string(id, kAudioProcessPropertyBundleID).flatMap { $0.isEmpty ? nil : $0 },
                running: (CA.scalar(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0)
        }
    }

    private var selfProcessObject: AudioObjectID? {
        var a = CA.addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid(); var out = AudioObjectID(kAudioObjectUnknown);
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let s = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &a,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &out)
        return s == noErr && out != kAudioObjectUnknown ? out : nil
    }

    func apps() -> [AppProcess] {
        var seen = Set<String>()
        return processes().compactMap { p in
            guard let bundleID = p.bundleID, p.pid != getpid(), seen.insert(bundleID).inserted else { return nil }
            let name = NSRunningApplication(processIdentifier: p.pid)?.localizedName ?? bundleID
            return AppProcess(bundleID: bundleID, name: name, pid: p.pid, runningOutput: p.running)
        }
    }

    private func matching(_ source: InputSource, _ all: [ProcessInfo_]) -> [ProcessInfo_] {
        switch source {
        case .system: return all.filter { $0.pid != getpid() }
        case .app(let id): return all.filter { $0.bundleID == id }
        }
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
        guard let src = snapshot.tapSource else {
            snapshot.sourcePresent = false; snapshot.sourceRunningOutput = false; return
        }
        let m = matching(src, processes())
        snapshot.sourcePresent = src == .system || !m.isEmpty
        snapshot.sourceRunningOutput = m.contains { $0.running }
    }

    func poll(full: Bool) -> Bool {
        if snapshot.tapSource != nil, !processListeners.isEmpty {
            var running = false
            var stale = false
            for id in processListeners.keys {
                if let r = CA.scalar(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) {
                    if r != 0 { running = true }
                } else {
                    stale = true
                }
            }
            if stale { return true }
            snapshot.sourceRunningOutput = running
        }
        guard full else { return false }
        if snapshot.aggregateError == nil && snapshot.tapError == nil {
            errorRetries = 0; errorRetryAt = 0
        } else if !snapshot.ioRunning {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= errorRetryAt {
                errorRetries += 1
                errorRetryAt = now + min(30, pow(2, Double(min(errorRetries - 1, 5))))
                return true
            }
        }
        if let uid = snapshot.outputUID, (deviceID(uid: uid) != nil) != snapshot.outputPresent { return true }
        guard let src = snapshot.tapSource else { return false }
        let m = matching(src, processes())
        snapshot.sourcePresent = src == .system || !m.isEmpty
        snapshot.sourceRunningOutput = m.contains { $0.running }
        if Set(m.map(\.id)) != Set(processListeners.keys) { return true }
        if snapshot.aggregateReady && !snapshot.tapAttached && snapshot.tapError == nil
            && (src == .system || !m.isEmpty)
        {
            return true
        }
        return false
    }

    // MARK: topology

    func configure(outputUID: String?, tapSource: InputSource?) -> Bool {
        let dev = outputUID.flatMap(deviceID(uid:))
        let aggregateStale =
            aggregateID != kAudioObjectUnknown
            && (dev == nil || snapshot.aggregateError != nil || outputUID != aggregateOutputUID)
        if aggregateStale && !destroyAggregate() { return false }
        if aggregateID != kAudioObjectUnknown { resumeRetainedIOProc(&snapshot) }
        snapshot.outputUID = outputUID
        snapshot.outputPresent = dev != nil
        snapshot.outputName = dev.flatMap { CA.string($0, kAudioObjectPropertyName) }
        if aggregateID == kAudioObjectUnknown, let uid = outputUID, dev != nil { createAggregate(outputUID: uid) }

        guard reconcileTap(tapSource) else { return false }
        snapshot.tapSource = tapSource
        refreshProcessListeners()
        return true
    }

    private var aggregateOutputUID: String?

    private func createAggregate(outputUID: String) {
        var desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "earqd",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: 1,  // dies with the process (crash safety)
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,  // explicit clock master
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
        let ps = AudioDeviceCreateIOProcID(id, earq_io_proc, UnsafeMutableRawPointer(io), &proc)
        guard ps == noErr, let proc else {
            let err = "AudioDeviceCreateIOProcID failed: \(CA.err(ps))"
            destroyAggregate()
            snapshot.aggregateError = err
            return
        }
        procID = proc
        snapshot.aggregateReady = true; snapshot.aggregateError = nil
        snapshot.aggregateInstance += 1
        snapshot.tapAttached = tapUUID != nil
        for (sel, scope) in [
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
            (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput),
            (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput),
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
        ] {
            var a = CA.addr(sel, scope)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.aggregateID == id else { return }
                earq_io_set_gate(self.io, false)  // atomic: silence now; daemon quiesces + revalidates
                self.delegate?.backendFormatChanged()
            }
            if AudioObjectAddPropertyListenerBlock(id, &a, queue, block) == noErr {
                aggregateListeners.append((a, block))
            }
        }
        validateFormat()
    }

    @discardableResult
    private func destroyAggregate() -> Bool {
        guard aggregateID != kAudioObjectUnknown else { return true }
        setIO(false)
        if let p = procID {
            let id = aggregateID
            guard destroyQuiescingIOProc(&snapshot, { AudioDeviceDestroyIOProcID(id, p) }) else { return false }
            procID = nil
        }
        // Aggregate destruction is asynchronous, NOT an IOProc quiescence barrier.
        // Detach the tap and discard maps only after confirmed quiescence.
        detachTapFromAggregate(revalidate: false)
        for (a, block) in aggregateListeners {
            var a = a; AudioObjectRemovePropertyListenerBlock(aggregateID, &a, queue, block)
        }
        aggregateListeners.removeAll()
        let status = AudioHardwareDestroyAggregateDevice(aggregateID)
        if status != noErr && status != kAudioHardwareBadObjectError {
            snapshot.aggregateError = "AudioHardwareDestroyAggregateDevice failed: \(CA.err(status))"
            return false
        }
        aggregateID = AudioObjectID(kAudioObjectUnknown); aggregateOutputUID = nil
        snapshot.aggregateReady = false; snapshot.aggregateError = nil
        snapshot.tapAttached = false; formatValid = false
        clearMaps()
        return true
    }

    private func reconcileTap(_ source: InputSource?) -> Bool {
        let all = processes()
        let m = source.map { matching($0, all) } ?? []
        var wantIDs: [AudioObjectID]?
        var error: String?
        if let source, aggregateID != kAudioObjectUnknown {
            // A system tap must exclude our own process object (feedback guard).
            if source == .system {
                do { wantIDs = try systemTapExclusion(selfObject: selfProcessObject) } catch let e {
                    error = (e as? EarqError)?.message ?? "\(e)"
                }
            } else if !m.isEmpty {
                wantIDs = m.map(\.id).sorted()
            }
        }
        if let wantIDs, tapID != kAudioObjectUnknown, tapProcesses == wantIDs,
            tapSourceActual == source, snapshot.tapAttached
        {
            return true
        }
        if tapID != kAudioObjectUnknown || wantIDs != nil {
            setIO(false)
            guard !snapshot.ioRunning else { return false }
            destroyTap()
        }
        snapshot.tapError = error
        guard let source, let wantIDs else { return true }
        let desc =
            source == .system
            ? CATapDescription(stereoGlobalTapButExcludeProcesses: wantIDs)
            : CATapDescription(stereoMixdownOfProcesses: wantIDs)
        desc.name = "earqd tap"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        let uuid = UUID(); desc.uuid = uuid
        var id = AudioObjectID(kAudioObjectUnknown)
        let s = AudioHardwareCreateProcessTap(desc, &id)
        guard s == noErr, id != kAudioObjectUnknown else {
            snapshot.tapError =
                "AudioHardwareCreateProcessTap failed: \(CA.err(s)) (system audio recording permission?)";
            return true
        }
        tapID = id; tapUUID = uuid.uuidString; tapProcesses = wantIDs; tapSourceActual = source
        snapshot.tapPIDs = source == .system ? [] : m.map(\.pid)
        attachTap()
        return true
    }

    /// Dynamic attach via kAudioAggregateDevicePropertyTapList, then drift compensation on the sub-tap.
    private func attachTap() {
        guard let uid = tapUUID else { return }
        setIO(false)
        guard !snapshot.ioRunning else {
            let err = "IO could not be stopped to attach the tap"
            destroyTap()
            snapshot.tapError = err
            return
        }
        var a = CA.addr(kAudioAggregateDevicePropertyTapList)
        var list = [uid] as CFArray
        let s = withUnsafePointer(to: &list) {
            AudioObjectSetPropertyData(aggregateID, &a, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
        }
        guard s == noErr else {
            let err = "attaching tap failed: \(CA.err(s))"
            destroyTap()
            snapshot.tapError = err
            return
        }
        // equivalent of kAudioSubTapDriftCompensationKey = 1 in a static composition
        for sub in CA.ids(aggregateID, kAudioAggregateDevicePropertySubTapList) {
            var d = CA.addr(kAudioSubTapPropertyDriftCompensation); var one: UInt32 = 1
            AudioObjectSetPropertyData(sub, &d, 0, nil, UInt32(MemoryLayout<UInt32>.size), &one)
        }
        snapshot.tapAttached = true; snapshot.tapError = nil
        validateFormat()
    }

    private func detachTapFromAggregate(revalidate: Bool = true) {
        guard aggregateID != kAudioObjectUnknown, snapshot.tapAttached else { return }
        precondition(!snapshot.ioRunning)
        var a = CA.addr(kAudioAggregateDevicePropertyTapList)
        var list = [] as CFArray
        _ = withUnsafePointer(to: &list) {
            AudioObjectSetPropertyData(aggregateID, &a, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
        }
        snapshot.tapAttached = false
        if revalidate { validateFormat() }
    }

    private func destroyTap() {
        detachTapFromAggregate()
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown); tapUUID = nil; tapProcesses = []; tapSourceActual = nil
        snapshot.tapAttached = false; snapshot.tapPIDs = []
    }

    // MARK: format generation

    private func clearMaps() {
        earq_io_set_gate(io, false)
        publishLayout(io, input: [], output: [])  // IO is stopped by every caller
    }

    /// Requires IO stopped. Validates ASBDs and the channel mapping, publishes new maps.
    @discardableResult
    private func validateFormat() -> Bool {
        setIO(false)
        // A callback may still be in flight: never rewrite the layout under it.
        guard !snapshot.ioRunning else { formatValid = false; return false }
        clearMaps()
        formatValid = false
        snapshot.formatGeneration += 1
        guard aggregateID != kAudioObjectUnknown else { return false }
        let rate = CA.scalar(aggregateID, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0
        guard rate >= 1000, rate <= 768_000 else {
            snapshot.formatError = "invalid nominal sample rate \(rate)"; return false
        }
        let outFormats = CA.streamFormats(aggregateID, kAudioObjectPropertyScopeOutput)
        guard !outFormats.isEmpty else { snapshot.formatError = "aggregate has no output stream"; return false }
        for f in outFormats {
            if let e = validatePCM(f) { snapshot.formatError = "output: \(e)"; return false }
        }
        let outLayout = CA.streamLayout(aggregateID, kAudioObjectPropertyScopeOutput)
        var inLayout: [Int] = []
        if snapshot.tapAttached {
            for f in CA.streamFormats(aggregateID, kAudioObjectPropertyScopeInput) {
                if let e = validatePCM(f) { snapshot.formatError = "tap input: \(e)"; return false }
            }
            inLayout = CA.streamLayout(aggregateID, kAudioObjectPropertyScopeInput)
            guard inLayout.reduce(0, +) > 0 else { snapshot.formatError = "tap has no input channels"; return false }
        }
        guard publishLayout(io, input: inLayout, output: outLayout) else {
            snapshot.formatError = "output channel mapping failed (layout \(outLayout))"; return false
        }
        snapshot.sampleRate = rate
        snapshot.formatError = nil
        formatValid = true
        return true
    }

    func revalidateFormat() -> Bool {
        guard aggregateID != kAudioObjectUnknown else { return true }
        let alive = CA.scalar(aggregateID, kAudioDevicePropertyDeviceIsAlive, UInt32(1)) ?? 0
        if alive == 0 || procID == nil { return destroyAggregate() }
        validateFormat()
        return !snapshot.ioRunning
    }

    // MARK: IO

    func setIO(_ on: Bool) {
        guard let p = procID, aggregateID != kAudioObjectUnknown else { snapshot.ioRunning = false; return }
        if on && !snapshot.ioRunning && formatValid {
            let s = AudioDeviceStart(aggregateID, p)
            snapshot.ioRunning = s == noErr
            if s == noErr {
                snapshot.ioStartError = nil
                earq_io_set_gate(io, true)
            } else {
                snapshot.ioStartError = "AudioDeviceStart failed: \(CA.err(s))"
            }
        } else if !on && snapshot.ioRunning {
            earq_io_set_gate(io, false)
            let s = AudioDeviceStop(aggregateID, p)  // returns once the IOProc is no longer running
            guard s == noErr else {
                snapshot.ioStopError = "AudioDeviceStop failed: \(CA.err(s)); output kept silent until it stops"
                return
            }
            snapshot.ioRunning = false; snapshot.ioStopError = nil
        }
    }

    func shutdown() {
        if destroyAggregate() { destroyTap() }
        for (id, block) in processListeners {
            var a = CA.addr(kAudioProcessPropertyIsRunningOutput);
            AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)
        }
        processListeners.removeAll()
        for (a, block) in systemListeners {
            var a = a; AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block)
        }
        systemListeners.removeAll()
    }
}

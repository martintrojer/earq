import AudioToolbox
import EarqCore
import Foundation

/// In-process stand-in for Core Audio (`earqd --simulate`). It renders through the same
/// `earqdRender` path at real-time pace on its own thread, so tone timing, marks, idle gating,
/// the watchdog and the TCC heuristic all behave as with a live DAC. Hot-plug, process
/// launch/playback, rate changes, sleep and stalls are injected via `debug.*` IPC methods.
final class SimulatedBackend: AudioBackend {
    struct Device { var uid: String; var name: String; var rate: Double; var present: Bool }
    struct App { var bundleID: String; var name: String; var pid: Int32; var present: Bool; var runningOutput: Bool }

    weak var delegate: AudioBackendDelegate?
    let io: OpaquePointer
    /// nil simulates the HAL failing to translate earqd's PID to a process object.
    var selfProcessObject: AudioObjectID? = 0x5E1F
    private(set) var snapshot = AudioSnapshot()

    var devices: [Device] = [
        Device(uid: "sim-dac", name: "Simulated USB DAC", rate: 48000, present: true),
        Device(uid: "sim-speakers", name: "Simulated Speakers", rate: 44100, present: true),
    ]
    var appList: [App] = [
        App(bundleID: "com.apple.Music", name: "Music", pid: 90001, present: true, runningOutput: false)
    ]

    private let renderQueue = DispatchQueue(label: "earqd.sim.io", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var stalled = false  // guarded by lock
    private var holdFirstCallback = false  // guarded by lock
    private var firstCallbackPending = false  // renderQueue or quiesced
    private var feedInput = false  // guarded by lock
    private var badBuffers = false  // guarded by lock: callbacks arrive with a mismatched output layout
    private var rate: Double = 48000  // guarded by lock
    private var startHeld = false
    private var startFailures = 0  // injected AudioDeviceStart failures still to come
    private var destroyFails = false
    private var formatValid = false
    private var stopFails = false  // injected AudioDeviceStop failure
    private var framesDue: Double = 0
    private var lastTick: UInt64 = 0
    private var phase: Double = 0
    private(set) var manualRender = false  // written on renderQueue, read on renderQueue or control
    var tccDenied = false
    private let chunk = 512
    private let inABL: UnsafeMutableAudioBufferListPointer
    private let outABL: UnsafeMutableAudioBufferListPointer
    private let badOutABL: UnsafeMutableAudioBufferListPointer

    init(engine: OpaquePointer, maxFrames: UInt32) {
        io = makeIO(engine, maxFrames: maxFrames)
        inABL = AudioBufferList.allocate(maximumBuffers: 1)
        outABL = AudioBufferList.allocate(maximumBuffers: 1)
        badOutABL = AudioBufferList.allocate(maximumBuffers: 1)
        for abl in [inABL, outABL, badOutABL] {
            let bytes = chunk * 2 * MemoryLayout<Float>.size
            abl[0] = AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(bytes),
                mData: UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16))
            memset(abl[0].mData, 0, bytes)
        }
        badOutABL[0].mNumberChannels = 1  // the validated layout is [2]
    }

    func start(queue: DispatchQueue) {}

    func outputDevices() -> [OutputDevice] {
        devices.filter(\.present).map { OutputDevice(uid: $0.uid, name: $0.name, rate: $0.rate) }
    }
    func apps() -> [AppProcess] {
        appList.filter(\.present).map {
            AppProcess(bundleID: $0.bundleID, name: $0.name, pid: $0.pid, runningOutput: $0.runningOutput)
        }
    }

    func configure(outputUID: String?, tapSource: InputSource?) -> Bool {
        let dev = devices.first { $0.uid == outputUID && $0.present }
        if snapshot.aggregateReady && (dev == nil || aggregateUID != outputUID) {
            guard destroyAggregate() else { return false }
        }
        if snapshot.aggregateReady { resumeRetainedIOProc(&snapshot) }
        let create = !snapshot.aggregateReady && dev != nil
        let m = tapSource.map(matching) ?? []
        var attach = dev != nil && tapSource != nil && (tapSource == .system || !m.isEmpty)
        var tapError: String?
        if attach && tapSource == .system {
            do { _ = try systemTapExclusion(selfObject: selfProcessObject) } catch {
                attach = false; tapError = (error as? EarqError)?.message ?? "\(error)"
            }
        }
        let pids = attach && tapSource != .system ? m.map(\.pid) : []
        let remap = create || attach != snapshot.tapAttached || snapshot.tapPIDs != pids
        if remap {
            setIO(false)
            guard !snapshot.ioRunning else { return false }
        }
        snapshot.outputUID = outputUID
        snapshot.outputPresent = dev != nil
        snapshot.outputName = dev?.name
        if create, let dev {
            snapshot.aggregateReady = true; aggregateUID = dev.uid
            snapshot.aggregateInstance += 1
            snapshot.sampleRate = dev.rate
            lock.lock(); rate = dev.rate; lock.unlock()
            snapshot.formatGeneration += 1
        }
        snapshot.tapSource = tapSource
        snapshot.sourcePresent = tapSource == .system || !m.isEmpty
        snapshot.sourceRunningOutput = m.contains { $0.runningOutput }
        snapshot.tapAttached = attach; snapshot.tapPIDs = pids; snapshot.tapError = tapError
        if remap && snapshot.aggregateReady { mapChannels() }
        updateFeed()
        return true
    }

    private var aggregateUID: String?

    private func matching(_ source: InputSource) -> [App] {
        appList.filter { a in
            guard a.present else { return false }
            if case .app(let id) = source { return a.bundleID == id }
            return true
        }
    }

    private func clearMaps() {
        earq_io_set_gate(io, false)
        publishLayout(io, input: [], output: [])
    }

    private func mapChannels() {
        precondition(!snapshot.ioRunning)
        formatValid = publishLayout(io, input: snapshot.tapAttached ? [2] : [], output: [2])
    }

    private func destroyAggregate() -> Bool {
        setIO(false)
        let status: OSStatus = destroyFails ? kAudioHardwareUnspecifiedError : noErr
        guard destroyQuiescingIOProc(&snapshot, { status }) else { return false }
        quiesceTimer()
        snapshot.aggregateReady = false; snapshot.tapAttached = false; aggregateUID = nil
        formatValid = false
        clearMaps()
        return true
    }

    private func updateFeed() {
        lock.lock(); feedInput = snapshot.tapAttached && snapshot.sourceRunningOutput && !tccDenied; lock.unlock()
    }

    /// Next revalidation finds the aggregate dead (like kAudioDevicePropertyDeviceIsAlive == 0).
    private var aggregateDead = false
    func killAggregate() { aggregateDead = true }

    func revalidateFormat() -> Bool {
        if aggregateDead {
            guard destroyAggregate() else { return false }
            aggregateDead = false
            return true
        }
        setIO(false)
        formatValid = false
        guard !snapshot.ioRunning else { return false }
        clearMaps()
        guard snapshot.aggregateReady, let d = devices.first(where: { $0.uid == aggregateUID && $0.present }) else {
            snapshot.aggregateReady = false; snapshot.tapAttached = false; return true
        }
        snapshot.sampleRate = d.rate
        lock.lock(); rate = d.rate; lock.unlock()
        snapshot.formatGeneration += 1
        mapChannels()
        return true
    }

    func setIO(_ on: Bool) {
        if on && !snapshot.ioRunning && formatValid {
            if startHeld || startFailures > 0 {
                if startFailures > 0 { startFailures -= 1 }
                snapshot.ioStartError = "AudioDeviceStart failed: simulated"
                return
            }
            snapshot.ioStartError = nil
            lock.lock(); stalled = false; lock.unlock()
            snapshot.ioRunning = true
            lastTick = DispatchTime.now().uptimeNanoseconds; framesDue = 0
            firstCallbackPending = true
            let t = DispatchSource.makeTimerSource(queue: renderQueue)
            t.schedule(deadline: .now(), repeating: .milliseconds(5))
            t.setEventHandler { [weak self] in self?.renderTick() }
            timer = t; t.resume()
            earq_io_set_gate(io, true)
        } else if !on && snapshot.ioRunning {
            earq_io_set_gate(io, false)
            if stopFails {  // the simulated IOProc keeps being called, with the gate closed
                snapshot.ioStopError = "AudioDeviceStop failed: simulated; output kept silent until it stops"
                return
            }
            snapshot.ioStopError = nil
            quiesceTimer()
            snapshot.ioRunning = false
        }
    }

    private func quiesceTimer() {
        timer?.cancel(); timer = nil
        renderQueue.sync {}  // quiesce: no render in flight after this returns
    }

    private func renderTick() {
        lock.lock()
        let st = stalled || (firstCallbackPending && holdFirstCallback)
        let feed = feedInput, sr = rate, bad = badBuffers
        lock.unlock()
        let now = DispatchTime.now().uptimeNanoseconds
        if st || manualRender { framesDue = 0; lastTick = now; return }
        framesDue += Double(now - lastTick) * sr / 1e9; lastTick = now
        framesDue = min(framesDue, sr)  // never try to catch up more than 1 s
        while framesDue >= Double(chunk) {
            renderBlock(chunk, feed: feed, rate: sr, bad: bad)
            framesDue -= Double(chunk)
        }
    }

    private func renderBlock(_ frames: Int, feed: Bool, rate: Double, bad: Bool) {
        firstCallbackPending = false
        let inp = inABL[0].mData!.assumingMemoryBound(to: Float.self)
        for f in 0..<frames {
            let v = feed ? Float(0.01 * sin(phase)) : 0
            phase += 2 * .pi * 440 / rate
            inp[2 * f] = v; inp[2 * f + 1] = v
        }
        if phase > 2 * .pi * 1000 { phase = fmod(phase, 2 * .pi) }
        let out = bad ? badOutABL : outABL
        let bytes = UInt32(frames * 2 * MemoryLayout<Float>.size)
        inABL[0].mDataByteSize = bytes; out[0].mDataByteSize = bytes
        earq_io_render(io, UnsafePointer(inABL.unsafePointer), out.unsafeMutablePointer)
    }

    /// Replace the real-time scheduler with test-driven frame advances, using the actual IO boundary.
    func setManualRender(_ manual: Bool) {
        renderQueue.sync {
            manualRender = manual
            framesDue = 0; lastTick = DispatchTime.now().uptimeNanoseconds
        }
    }

    func advanceFrames(_ frames: Int) throws -> Double {
        guard manualRender, snapshot.ioRunning, earq_io_gate_open(io) else {
            throw EarqError("usage", "advancing frames requires manual rendering and running IO")
        }
        return try renderQueue.sync {
            lock.lock(); let feed = feedInput, sr = rate, held = holdFirstCallback; lock.unlock()
            guard !(firstCallbackPending && held) else { throw EarqError("callback_held", "first callback is held") }
            var peak: Float = 0
            let out = outABL[0].mData!.assumingMemoryBound(to: Float.self)
            for offset in stride(from: 0, to: frames, by: chunk) {
                let n = min(chunk, frames - offset)
                renderBlock(n, feed: feed, rate: sr, bad: false)
                for i in 0..<(2 * n) { peak = max(peak, abs(out[i])) }
            }
            return Double(peak)
        }
    }

    func poll(full: Bool) -> Bool {
        guard let src = snapshot.tapSource else { return false }
        let m = matching(src)
        let running = m.contains { $0.runningOutput }
        let present = src == .system || !m.isEmpty
        let changed = running != snapshot.sourceRunningOutput || present != snapshot.sourcePresent
        snapshot.sourcePresent = present
        snapshot.sourceRunningOutput = running
        if changed { updateFeed() }
        guard full else { return false }
        let pids = src == .system ? [] : m.map(\.pid)
        let wantAttach = snapshot.aggregateReady && (src == .system || !m.isEmpty)
        if wantAttach && !snapshot.tapAttached && snapshot.tapError == nil { return true }
        if snapshot.tapAttached && src != .system && snapshot.tapPIDs != pids { return true }
        return false
    }

    func shutdown() {
        if destroyAggregate() { snapshot = AudioSnapshot() }
    }

    // MARK: injected events (control queue)

    func simulateStall() { lock.lock(); stalled = true; lock.unlock() }
    func setFirstCallbackHeld(_ held: Bool) { lock.lock(); holdFirstCallback = held; lock.unlock() }
    func setIOFailures(start: Int?, startHeld: Bool?, stop: Bool?, destroy: Bool?) {
        if let start { startFailures = start }
        if let startHeld { self.startHeld = startHeld }
        if let stop { stopFails = stop }
        if let destroy { destroyFails = destroy }
    }
    func setBadBuffers(_ on: Bool) { lock.lock(); badBuffers = on; lock.unlock() }
    func setDevice(uid: String, present: Bool, rate: Double?, name: String?) {
        if let i = devices.firstIndex(where: { $0.uid == uid }) {
            devices[i].present = present
            if let rate { devices[i].rate = rate }
            if let name { devices[i].name = name }
        } else {
            devices.append(Device(uid: uid, name: name ?? uid, rate: rate ?? 48000, present: present))
        }
    }
    func setApp(bundleID: String, present: Bool, runningOutput: Bool) {
        if let i = appList.firstIndex(where: { $0.bundleID == bundleID }) {
            appList[i].present = present; appList[i].runningOutput = runningOutput
        } else {
            appList.append(
                App(
                    bundleID: bundleID, name: bundleID, pid: Int32(90001 + appList.count),
                    present: present, runningOutput: runningOutput))
        }
    }
    func setTCC(denied: Bool) { tccDenied = denied; updateFeed() }
    func setSelfProcessResolvable(_ ok: Bool) { selfProcessObject = ok ? 0x5E1F : nil }
}

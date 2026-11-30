import CoreAudio
import Darwin
import Foundation
import Testing

@testable import EarqCore

// Regression tests for the review_daemon_audio findings (one section per finding task).

// MARK: daemon_audio_stale_route_arming

@Suite("stale route arming")
struct StaleRouteArmingTests {
    func token(_ d: Daemon) throws -> [String: JSONValue] {
        let t = try d.call("tone.status")
        return ["route": t["route"], "generation": t["route_generation"]]
    }

    @Test func confirmationForAnotherRouteIsRejected() throws {
        let d = try Daemon()
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        let shown = try token(d)  // dialog opened for the DAC…
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-speakers")])
        #expect(d.error("debug.arm", shown) == "route_changed")  // …Allow clicked after the switch
        let t = try d.call("tone.status")
        #expect(t["armed"].bool == false && t["route"].string == "sim-speakers")
        #expect(d.error("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)]) == "not_armed")
    }

    @Test func sameUIDReconnectInvalidatesConfirmation() throws {
        let d = try Daemon()
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        let shown = try token(d)
        try d.call("debug.device", ["uid": .string("sim-dac"), "present": .bool(false)])
        try d.call("debug.device", ["uid": .string("sim-dac"), "present": .bool(true)])
        #expect(try d.call("tone.status")["route"].string == "sim-dac")  // same UID is back…
        #expect(d.error("debug.arm", shown) == "route_changed")  // …but a new route instance
        #expect(try d.call("tone.status")["armed"].bool == false)
        let fresh = try token(d)
        #expect(fresh["generation"] != shown["generation"])
        try d.call("debug.arm", fresh)
        #expect(try d.call("tone.status")["armed"].bool == true)
    }

    @Test func sleepWakeInvalidatesConfirmation() throws {
        let d = try Daemon()
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        let shown = try token(d)
        try d.call("debug.sleep")
        try d.call("debug.wake")
        #expect(d.error("debug.arm", shown) == "route_changed")
    }
}

// MARK: daemon_audio_invalid_buffer_read + daemon_audio_rt_boundary (C11 IOProc, direct)

final class IOFixture {
    let engine: OpaquePointer
    let io: OpaquePointer
    var allocations: [UnsafeMutableRawPointer] = []
    init(frames: UInt32 = 64) throws {
        engine = try #require(earq_engine_create(48000, frames))
        io = try #require(earq_io_create(engine, frames))
    }
    deinit {
        earq_io_destroy(io); earq_engine_destroy(engine)
        for a in allocations { a.deallocate() }
    }
    /// A buffer of `capacity` floats, of which only `declared` are covered by mDataByteSize.
    func buffer(_ values: [Float], declared: Int, channels: UInt32) -> AudioBuffer {
        let p = UnsafeMutableRawPointer.allocate(byteCount: values.count * 4, alignment: 16)
        allocations.append(p)
        p.assumingMemoryBound(to: Float.self).update(from: values, count: values.count)
        return AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(declared * 4), mData: p)
    }
    func list(_ buffers: [AudioBuffer]) -> UnsafeMutableAudioBufferListPointer {
        let l = AudioBufferList.allocate(maximumBuffers: buffers.count)
        allocations.append(UnsafeMutableRawPointer(l.unsafeMutablePointer))
        for (i, b) in buffers.enumerated() { l[i] = b }
        return l
    }
    func floats(_ b: AudioBuffer, _ n: Int) -> [Float] {
        Array(UnsafeBufferPointer(start: b.mData!.assumingMemoryBound(to: Float.self), count: n))
    }
    var stats: earq_io_stats { var s = earq_io_stats(); earq_io_read_stats(io, &s); return s }
    func layout(_ input: [UInt32], _ output: [UInt32]) -> earq_status {
        input.withUnsafeBufferPointer { i in
            output.withUnsafeBufferPointer { o in
                earq_io_set_layout(io, i.baseAddress, UInt32(input.count), o.baseAddress, UInt32(output.count))
            }
        }
    }
}

@Suite("C11 IOProc boundary")
struct IOBoundaryTests {
    /// Reviewer's case: input layout [1, 2]; L in a 1-channel buffer, R in a 2-channel buffer.
    @Test func nullRightInputNeverReadsPastLeftBuffer() throws {
        let f = try IOFixture()
        #expect(f.layout([1, 2], [2]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        // 4 declared left frames followed by sentinels outside mDataByteSize
        let left = f.buffer([1, 2, 3, 4, 99, 99, 99, 99], declared: 4, channels: 1)
        let rightNull = AudioBuffer(mNumberChannels: 2, mDataByteSize: 32, mData: nil)
        let out = f.list([f.buffer([Float](repeating: -1, count: 8), declared: 8, channels: 2)])
        earq_io_render(f.io, UnsafePointer(f.list([left, rightNull]).unsafePointer), out.unsafeMutablePointer)
        let o = f.floats(out[0], 8)
        #expect(!o.contains(99))
        #expect(o.allSatisfy { $0 == 0 })  // mismatched input → rendered as silence
        #expect(f.stats.invalid_buffer_cycles == 1)
        #expect(f.stats.live_input_cycles == 0 && f.stats.zero_input_cycles == 0)
    }

    @Test func validSplitInputPassesThrough() throws {
        let f = try IOFixture()
        #expect(f.layout([1, 2], [2]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let left = f.buffer([0.1, 0.2, 0.3, 0.4], declared: 4, channels: 1)
        let right = f.buffer([0.5, 9, 0.5, 9, 0.5, 9, 0.5, 9], declared: 8, channels: 2)
        let out = f.list([f.buffer([Float](repeating: 0, count: 8), declared: 8, channels: 2)])
        earq_io_render(f.io, UnsafePointer(f.list([left, right]).unsafePointer), out.unsafeMutablePointer)
        let o = f.floats(out[0], 8)
        let l = stride(from: 0, to: 8, by: 2).map { o[$0] }, r = stride(from: 1, to: 8, by: 2).map { o[$0] }
        #expect(zip(l, [0.1, 0.2, 0.3, 0.4] as [Float]).allSatisfy { abs($0 - $1) < 1e-5 })
        #expect(r.allSatisfy { abs($0 - 0.5) < 1e-5 })
        #expect(f.stats.live_input_cycles == 1 && f.stats.invalid_buffer_cycles == 0)
    }

    @Test func shortOrMismatchedBuffersAreRejected() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [2]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let out = f.list([f.buffer([Float](repeating: 0, count: 8), declared: 8, channels: 2)])
        // short input (2 frames declared for a 4-frame cycle)
        let short = f.buffer([1, 1, 1, 1, 99, 99, 99, 99], declared: 4, channels: 2)
        earq_io_render(f.io, UnsafePointer(f.list([short]).unsafePointer), out.unsafeMutablePointer)
        #expect(!f.floats(out[0], 8).contains(99))
        // wrong channel count for the validated layout
        let mono = f.buffer([1, 1, 1, 1, 1, 1, 1, 1], declared: 8, channels: 1)
        earq_io_render(f.io, UnsafePointer(f.list([mono]).unsafePointer), out.unsafeMutablePointer)
        // output list that does not match the validated output layout
        let badOut = f.list([f.buffer([Float](repeating: 7, count: 4), declared: 4, channels: 1)])
        earq_io_render(f.io, nil, badOut.unsafeMutablePointer)
        #expect(f.floats(badOut[0], 4).allSatisfy { $0 == 0 })
        #expect(f.stats.invalid_buffer_cycles == 3)
        #expect(f.stats.rendered_cycles == 2)  // bad input still renders (silence in); bad output never does
    }

    @Test func monoInputDuplicatesWithItsOwnStride() throws {
        let f = try IOFixture()
        #expect(f.layout([1], [2]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.buffer([0.25, 0.25, 0.25, 0.25, 99, 99, 99, 99], declared: 4, channels: 1)
        let out = f.list([f.buffer([Float](repeating: 0, count: 8), declared: 8, channels: 2)])
        earq_io_render(f.io, UnsafePointer(f.list([inp]).unsafePointer), out.unsafeMutablePointer)
        #expect(f.floats(out[0], 8).allSatisfy { abs($0 - 0.25) < 1e-5 })
    }

    @Test func closedGateZeroesOutputAndSkipsDSPAndInputAccounting() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [2]) == EARQ_OK)
        var tone = earq_sweep_params(
            signal: EARQ_SIG_SINE, channel: EARQ_CH_BOTH, from_hz: 1000, to_hz: 2000, octaves_per_second: 1,
            level_dbfs: -20, hold_silence: false, base: EARQ_TONE_BASE_OFF, pulsed: false, loops: 1,
            has_inject: false, inject: earq_band())
        try #require(earq_tone_start_sweep(f.engine, &tone, 1) == EARQ_OK)
        let inp = f.list([f.buffer([Float](repeating: 0.3, count: 16), declared: 16, channels: 2)])
        let out = f.list([f.buffer([Float](repeating: 7, count: 16), declared: 16, channels: 2)])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer)  // gate starts closed
        #expect(f.floats(out[0], 16).allSatisfy { $0 == 0 })
        let s = f.stats
        #expect(s.heartbeat == 1 && s.live_input_cycles == 0 && s.zero_input_cycles == 0)
        #expect(s.invalid_buffer_cycles == 0 && s.rendered_cycles == 0)
        var mark = earq_mark()
        #expect(earq_tone_mark_at(f.engine, false, &mark) == EARQ_ERR_INVALID)  // DSP clock never advanced
        earq_io_set_gate(f.io, true)
        let silent = f.list([f.buffer([Float](repeating: 0, count: 16), declared: 16, channels: 2)])
        earq_io_render(f.io, UnsafePointer(silent.unsafePointer), out.unsafeMutablePointer)
        #expect(earq_tone_mark_at(f.engine, false, &mark) == EARQ_OK)  // open: the tone clock runs
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer)
        #expect(f.stats.live_input_cycles == 1 && f.stats.zero_input_cycles == 1)
    }

    @Test func monoOutputReceivesTheFoldDown() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [1]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([0.2, 0.6, 0.2, 0.6, 0.2, 0.6, 0.2, 0.6], declared: 8, channels: 2)])
        let out = f.list([f.buffer([Float](repeating: 7, count: 4), declared: 4, channels: 1)])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer)
        #expect(f.floats(out[0], 4).allSatisfy { abs($0 - 0.4) < 1e-6 })
    }

    @Test func extraOutputChannelsAreSilencedAndStridesHonoured() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [4]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([0.1, 0.5, 0.1, 0.5], declared: 4, channels: 2)])
        let out = f.list([f.buffer([Float](repeating: 7, count: 8), declared: 8, channels: 4)])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer)
        let o = f.floats(out[0], 8)
        #expect(zip(o, [0.1, 0.5, 0, 0, 0.1, 0.5, 0, 0] as [Float]).allSatisfy { abs($0 - $1) < 1e-6 })
    }

    @Test func callbacksLongerThanMaxFramesRenderInChunks() throws {
        let f = try IOFixture(frames: 16)
        #expect(f.layout([2], [2]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let n = 100
        let values = (0..<n).flatMap { i -> [Float] in [Float(i) / 1000, -Float(i) / 1000] }
        let inp = f.list([f.buffer(values, declared: 2 * n, channels: 2)])
        let out = f.list([f.buffer([Float](repeating: 7, count: 2 * n), declared: 2 * n, channels: 2)])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer)
        let o = f.floats(out[0], 2 * n)
        #expect(zip(o, values).allSatisfy { abs($0 - $1) < 1e-7 })  // no gaps or offsets between chunks
    }

    @Test func zeroInputIsCountedForTheTCCHeuristic() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [2]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([Float](repeating: 0, count: 8), declared: 8, channels: 2)])
        let out = f.list([f.buffer([Float](repeating: 0, count: 8), declared: 8, channels: 2)])
        for _ in 0..<3 { earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer) }
        #expect(f.stats.zero_input_cycles == 3 && f.stats.live_input_cycles == 0)
    }

    @Test func ioProcRendersThroughClientDataAndSilencesWithoutIt() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [2]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([Float](repeating: 0.25, count: 8), declared: 8, channels: 2)])
        let out = f.list([f.buffer([Float](repeating: 7, count: 8), declared: 8, channels: 2)])
        var ts = AudioTimeStamp()
        #expect(
            earq_io_proc(
                0, &ts, UnsafePointer(inp.unsafePointer), &ts, out.unsafeMutablePointer, &ts,
                UnsafeMutableRawPointer(f.io)) == 0)
        #expect(f.floats(out[0], 8).allSatisfy { abs($0 - 0.25) < 1e-6 })
        #expect(f.stats.heartbeat == 1)
        let stray = f.list([f.buffer([Float](repeating: 7, count: 8), declared: 8, channels: 2)])
        #expect(
            earq_io_proc(0, &ts, UnsafePointer(inp.unsafePointer), &ts, stray.unsafeMutablePointer, &ts, nil) == 0)
        #expect(f.floats(stray[0], 8).allSatisfy { $0 == 0 })  // no client: silence, never stale data
        #expect(f.stats.heartbeat == 1)
    }

    @Test func gateAndCountersAreAtomicAcrossThreads() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [2]) == EARQ_OK)
        // the IOProc is the C function itself (no Swift thunk on the audio thread)
        let proc: AudioDeviceIOProc = earq_io_proc
        _ = proc
        let inp = f.list([f.buffer([Float](repeating: 0.1, count: 128), declared: 128, channels: 2)])
        let out = f.list([f.buffer([Float](repeating: 0, count: 128), declared: 128, channels: 2)])
        #expect(earq_io_gate_open(f.io) == false)
        let n = 20_000
        let done = DispatchSemaphore(value: 0)
        let io = f.io
        let inPtr = UnsafePointer(inp.unsafePointer), outPtr = out.unsafeMutablePointer
        Thread.detachNewThread {  // a dedicated thread: the GCD pool is tiny on CI runners
            for _ in 0..<n { earq_io_render(io, inPtr, outPtr) }
            done.signal()
        }
        var reads = 0
        while done.wait(timeout: .now()) == .timedOut {
            earq_io_set_gate(io, reads % 2 == 0)  // control thread toggles while rendering
            _ = f.stats
            reads += 1
        }
        let s = f.stats
        #expect(s.heartbeat == UInt64(n))
        #expect(s.live_input_cycles + s.zero_input_cycles <= UInt64(n))
        #expect(f.layout([], []) == EARQ_ERR_INVALID)  // no output channels: refused
    }
}

// MARK: daemon_audio_system_tap_exclusion

@Suite("system tap self-exclusion")
struct SystemTapExclusionTests {
    @Test func failsClosedWhenSelfProcessCannotBeResolved() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.call("config", ["key": .string("input.source"), "value": .string("system")])
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        #expect(try d.status()["input"]["tap"].string == "attached")
        let s = try d.call("debug.selfprocess", ["resolvable": .bool(false)])
        #expect(s["input"]["tap"].string == "error")
        #expect(s["input"]["error"].string?.contains("refusing") == true)
        #expect(s["io"]["running"].bool == false)  // nothing captured, nothing re-captured
        let ok = try d.call("debug.selfprocess", ["resolvable": .bool(true)])
        #expect(ok["input"]["tap"].string == "attached")
    }
}

// MARK: daemon_audio_concurrent_start

@Suite("single owner")
struct ConcurrentStartTests {
    func launch(_ dir: URL) throws -> Process {
        let p = Process()
        p.executableURL = try Bin.earqd()
        p.arguments = ["--headless", "--simulate"]
        p.environment = ProcessInfo.processInfo.environment.merging(["EARQ_SUPPORT_DIR": dir.path]) { $1 }
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        return p
    }

    @Test func simultaneousLaunchesYieldExactlyOneOwner() throws {
        for _ in 0..<4 {
            var tmpl = Array("/tmp/eqd-XXXXXX".utf8CString)
            let dir = URL(fileURLWithPath: String(cString: try #require(mkdtemp(&tmpl))))
            defer { try? FileManager.default.removeItem(at: dir) }
            let ps = try (0..<3).map { _ in try launch(dir) }
            defer { for p in ps where p.isRunning { p.terminate(); p.waitUntilExit() } }
            let client = IPCClient(socketPath: dir.appendingPathComponent("earqd.sock").path, timeout: 2)
            #expect(eventually(10) { ps.filter { !$0.isRunning }.count == 2 && (try? client.call("ping")) != nil })
            let losers = ps.filter { !$0.isRunning }
            #expect(losers.allSatisfy { $0.terminationStatus == 3 })
            let owner = try #require(ps.first { $0.isRunning })
            #expect(try client.call("status")["pid"].number == Double(owner.processIdentifier))
        }
    }

    @Test func crashedOwnerLeavesNoBlockingState() throws {
        let d = try Daemon()
        kill(d.proc.processIdentifier, SIGKILL); d.proc.waitUntilExit()
        #expect(FileManager.default.fileExists(atPath: d.paths.socketURL.path))  // stale socket left behind
        let p = try launch(d.dir)
        defer { p.terminate(); p.waitUntilExit() }
        #expect(eventually(10) { (try? d.call("ping")) != nil })
        #expect(try d.status()["pid"].number == Double(p.processIdentifier))
    }
}

// MARK: daemon_audio_config_reload_recovery

@Suite("config reload recovery")
struct ConfigRecoveryTests {
    func atomicReplace(_ url: URL, _ data: Data) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".cfg.swp")
        try data.write(to: tmp)
        guard rename(tmp.path, url.path) == 0 else { throw EarqError("rename", "rename failed") }
    }

    @Test func invalidThenExactLastGoodClearsError() throws {
        let d = try Daemon()
        try d.call("config", ["key": .string("switch.crossfade_ms"), "value": .number(12)])
        let good = try Data(contentsOf: d.paths.configURL)
        try atomicReplace(d.paths.configURL, Data(#"{"state": 7}"#.utf8))
        #expect(eventually { (try? d.status())?["config_error"].string != nil })
        try atomicReplace(d.paths.configURL, good)  // exact last-good bytes
        #expect(eventually { (try? d.status())?["config_error"].isNull == true })
        #expect(d.error("config", ["key": .string("log.level"), "value": .string("debug")]) == nil)
    }

    @Test func invalidThenRemovedClearsError() throws {
        let d = try Daemon()
        try atomicReplace(d.paths.configURL, Data("{ nope".utf8))
        #expect(eventually { (try? d.status())?["config_error"].string != nil })
        try FileManager.default.removeItem(at: d.paths.configURL)
        #expect(eventually { (try? d.status())?["config_error"].isNull == true })
        try d.call("config", ["key": .string("log.level"), "value": .string("debug")])
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().log.level == .debug)  // file recreated
    }

    @Test func inPlaceConfigEditIsApplied() throws {
        let d = try Daemon()
        var c = try EarqPaths(supportDir: d.dir).loadConfig()
        c.switch.crossfadeMs = 33
        let h = try FileHandle(forWritingTo: d.paths.configURL)  // same inode, no rename
        try h.truncate(atOffset: 0)
        try h.write(contentsOf: try JSONEncoder().encode(c))
        try h.close()
        #expect(eventually { (try? d.status())?["config"]["switch"]["crossfade_ms"].number == 33 })
    }
}

// MARK: daemon_audio_wait_returns_early

/// A `--wait` call on its own connection and dedicated OS thread (not the GCD pool, which a few
/// blocked calls can exhaust on a small CI runner); `result()` blocks until it returns.
final class BackgroundWait: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var value: Result<JSONValue, Error>?
    init(_ d: Daemon, _ method: String, _ params: [String: JSONValue]) {
        let client = IPCClient(socketPath: d.paths.socketURL.path, timeout: 10)
        var p = params
        p["wait"] = .bool(true)
        Thread.detachNewThread {
            self.value = Result { try client.call(method, p, timeout: 330) }
            self.done.signal()
        }
    }
    func result(timeout: TimeInterval = 10) throws -> JSONValue {
        guard done.wait(timeout: .now() + timeout) == .success else {
            throw EarqError("wait_hung", "--wait did not return")
        }
        return try value!.get()
    }
}

@Suite("--wait contract")
struct WaitContractTests {
    func running(_ d: Daemon) -> Bool { eventually { (try? d.call("tone.status"))?["status"].string == "running" } }

    @Test func waitSupportsFullValidSweepRangeAndRejectsOverCap() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        try d.fastSweeps(0.01)  // 200 → 3200 Hz = 400 s (> 300 s DSP cap)
        let p: [String: JSONValue] = ["from_hz": .number(200), "to_hz": .number(3200), "wait": .bool(true)]
        #expect(d.error("tone.sweep", p) == "invalid_tone")
        #expect(try d.call("tone.status")["status"].string == "idle")  // nothing started
        // the longest valid sweep (3 octaves at 0.01 oct/s = 300 s) is accepted with --wait…
        let w = BackgroundWait(d, "tone.sweep", ["from_hz": .number(250), "to_hz": .number(2000)])
        #expect(running(d))
        #expect(try d.call("tone.status")["run"]["duration_s"].number == 300)
        _ = try d.call("tone.stop")
        #expect(try w.result()["status"].string == "stopped")  // …and the wait ends with the run
    }

    @Test func waitReturnsOnlyAfterTheRunEnds() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        try d.fastSweeps(1)
        let clock = ContinuousClock()
        let t0 = clock.now
        let r = try d.client.call(
            "tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "wait": .bool(true)], timeout: 30)
        #expect(r["status"].string == "completed")
        #expect(clock.now - t0 >= .milliseconds(950))
        #expect(try d.call("tone.status")["status"].string != "running")
    }

    @Test func waitReturnsWhenTheRunIsStopped() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        try d.fastSweeps(0.01)
        let w = BackgroundWait(d, "tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)])
        #expect(eventually { (try? d.call("tone.status"))?["current_hz"].number != nil })
        _ = try d.call("tone.stop")
        let r = try w.result()
        #expect(r["status"].string == "stopped" && r["stops"].array.count == 1)
    }

    @Test func waitReturnsWhenTheRunIsReplaced() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        try d.fastSweeps(0.01)
        let w = BackgroundWait(d, "tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)])
        #expect(running(d))
        try d.call("tone.audition", ["at_hz": .number(1000), "burst_seconds": .number(0.5)])
        #expect(try w.result()["status"].string == "replaced")
    }

    @Test func waitReturnsWhenTheRunIsAborted() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        try d.fastSweeps(0.01)
        let w = BackgroundWait(d, "tone.audition", ["at_hz": .number(1000), "burst_seconds": .number(6)])
        #expect(running(d))
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-speakers")])
        #expect(try w.result()["status"].string == "aborted: route_change")
    }
}

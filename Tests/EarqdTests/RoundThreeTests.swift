import CoreAudio
import Darwin
import Foundation
import Testing
import earq_dsp

@testable import EarqCore

// Regression tests for the third review round (daemon side).

@Suite("C11 IOProc boundary (round three)")
struct IOBoundaryEdgeTests {
    @Test func splitOutputWritesEachChannelToItsOwnBuffer() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [1, 1]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([0.1, 0.5, 0.2, 0.6, 0.3, 0.7, 0.4, 0.8], declared: 8, channels: 2)])
        // sentinels past each output buffer's declared size must survive
        let l = f.buffer([7, 7, 7, 7, 99], declared: 4, channels: 1)
        let r = f.buffer([7, 7, 7, 7, 99], declared: 4, channels: 1)
        let out = f.list([l, r])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer)
        #expect(zip(f.floats(out[0], 4), [0.1, 0.2, 0.3, 0.4] as [Float]).allSatisfy { abs($0 - $1) < 1e-6 })
        #expect(zip(f.floats(out[1], 4), [0.5, 0.6, 0.7, 0.8] as [Float]).allSatisfy { abs($0 - $1) < 1e-6 })
        #expect(f.floats(out[0], 5)[4] == 99 && f.floats(out[1], 5)[4] == 99)
        #expect(f.stats.rendered_cycles == 1 && f.stats.invalid_buffer_cycles == 0)
        // a split output whose right buffer is short or missing is rejected as a whole, silenced
        let short = f.list([
            f.buffer([7, 7, 7, 7], declared: 4, channels: 1), f.buffer([7, 7], declared: 2, channels: 1),
        ])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), short.unsafeMutablePointer)
        let missing = f.list([
            f.buffer([7, 7, 7, 7], declared: 4, channels: 1),
            AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: nil),
        ])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), missing.unsafeMutablePointer)
        #expect(f.floats(short[0], 4).allSatisfy { $0 == 0 } && f.floats(short[1], 2).allSatisfy { $0 == 0 })
        #expect(f.floats(missing[0], 4).allSatisfy { $0 == 0 })
        #expect(f.stats.invalid_buffer_cycles == 2 && f.stats.rendered_cycles == 1)
    }

    @Test func nullOutputListCountsAHeartbeatAndRendersNothing() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [2]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([Float](repeating: 0.25, count: 8), declared: 8, channels: 2)])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), nil)
        earq_io_render(f.io, nil, nil)
        let s = f.stats
        #expect(s.heartbeat == 2 && s.rendered_cycles == 0 && s.invalid_buffer_cycles == 0)
        #expect(s.live_input_cycles == 0 && s.zero_input_cycles == 0)
    }

    @Test func zeroFrameCallbacksAreInvalidAndNeverAdvanceTheDSPClock() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [2]) == EARQ_OK)
        var tone = earq_sweep_params(
            signal: EARQ_SIG_SINE, channel: EARQ_CH_BOTH, from_hz: 1000, to_hz: 2000, octaves_per_second: 1,
            level_dbfs: -20, hold_silence: false, base: EARQ_TONE_BASE_OFF, pulsed: false, loops: 1,
            has_inject: false, inject: earq_band())
        try #require(earq_tone_start_sweep(f.engine, &tone, 1) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([Float](repeating: 0.25, count: 8), declared: 0, channels: 2)])
        let out = f.list([f.buffer([Float](repeating: 7, count: 8), declared: 0, channels: 2)])
        for _ in 0..<3 { earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer) }
        #expect(f.floats(out[0], 8).allSatisfy { $0 == 7 })  // nothing declared, nothing written
        let s = f.stats
        #expect(s.heartbeat == 3 && s.invalid_buffer_cycles == 3 && s.rendered_cycles == 0)
        #expect(s.live_input_cycles == 0 && s.zero_input_cycles == 0)
        var mark = earq_mark()
        #expect(earq_tone_mark_at(f.engine, false, &mark) == EARQ_ERR_INVALID)  // no frame rendered
    }
}

@Suite("IO quiescence")
struct IOQuiescenceTests {
    func playing(_ d: Daemon) throws {
        try d.setUpPresetA()
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        #expect(try d.status()["io"]["running"].bool == true)
    }
    func route(_ d: Daemon) throws -> String? { try d.call("tone.status")["route"].string }

    /// A route change while AudioDeviceStop fails: the old aggregate, layout and route stay until a
    /// stop succeeds, then the change is replayed before IO restarts.
    @Test func routeChangeWaitsForAStopAndIsReplayed() throws {
        let d = try Daemon()
        try playing(d)
        let gen = try #require(try d.status()["io"]["format_generation"].number)
        try d.arm()
        try d.call("debug.render", ["manual": .bool(true)])
        try d.call("debug.iofail", ["stop": .bool(true), "destroy": .bool(true)])
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-speakers")])
        var s = try d.status()
        #expect(try route(d) == "sim-dac")  // the route actually built
        #expect(s["output"]["device"].string == "sim-dac" && s["tone"]["armed"].bool == false)
        #expect(s["io"]["sample_rate"].number == 48000 && s["io"]["format_generation"].number == gen)
        #expect(s["io"]["error"].string?.contains("AudioDeviceStop") == true)
        #expect(s["effective_state"].string == "detached")
        #expect(d.error("debug.render", ["frames": .number(64)]) == "usage")  // the gate is closed
        try d.call("debug.iofail", ["stop": .bool(false), "destroy": .bool(false)])
        #expect(eventually(5) { (try? route(d)) == "sim-speakers" })
        #expect(eventually(5) { (try? d.status())?["io"]["running"].bool == true })
        s = try d.status()
        #expect(s["io"]["sample_rate"].number == 44100 && s["io"]["error"].isNull)
        #expect(s["effective_state"].string == "a" && s["output"]["device"].string == "sim-speakers")
        try d.call("debug.render", ["frames": .number(64)])  // the new gate is open
    }

    /// AudioDeviceDestroyIOProcID is the other quiescence barrier: a teardown proceeds at once.
    @Test func destroyingTheIOProcQuiescesWhenStopFails() throws {
        let d = try Daemon()
        try playing(d)
        try d.call("debug.iofail", ["stop": .bool(true)])
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-speakers")])
        #expect(try route(d) == "sim-speakers")
        let s = try d.status()
        #expect(s["io"]["sample_rate"].number == 44100 && s["io"]["running"].bool == true)
    }

    /// With both barriers failing nothing is torn down; once the IOProc can be destroyed the
    /// pending teardown completes even though stop still fails.
    @Test func pendingTeardownRetriesTheDestroyBarrier() throws {
        let d = try Daemon()
        try playing(d)
        try d.call("debug.iofail", ["stop": .bool(true), "destroy": .bool(true)])
        try d.call("debug.device", ["uid": .string("sim-dac"), "present": .bool(false)])
        #expect(try d.status()["io"]["error"].string?.contains("AudioDeviceStop") == true)
        try d.call("debug.iofail", ["destroy": .bool(false)])
        #expect(eventually(5) { (try? d.status())?["output"]["aggregate"].string == "absent" })
        try d.call("debug.device", ["uid": .string("sim-dac"), "present": .bool(true)])
        try d.call("debug.iofail", ["stop": .bool(false)])
        #expect(eventually(5) { (try? d.status())?["io"]["running"].bool == true })
    }

    @Test func routeChangeCanDestroyAnIOProcWithPendingFormatRevalidation() throws {
        let d = try Daemon()
        try playing(d)
        try d.call("debug.iofail", ["stop": .bool(true)])
        let blocked = try d.call("debug.device", ["uid": .string("sim-dac"), "rate": .number(96000)])
        #expect(blocked["io"]["error"].string?.contains("AudioDeviceStop") == true)
        #expect(blocked["io"]["sample_rate"].number == 48000)
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-speakers")])
        let recovered = try d.status()
        #expect(recovered["tone"]["route"].string == "sim-speakers")
        #expect(recovered["io"]["sample_rate"].number == 44100 && recovered["io"]["running"].bool == true)
        #expect(recovered["io"]["error"].isNull)
    }

    /// The no-progress watchdog revalidates through the deferred path: a failed stop is replayed.
    @Test func noProgressRevalidationIsDeferredUntilAStopSucceeds() throws {
        let d = try Daemon(env: Daemon.fastWatchdog)
        try playing(d)
        let gen = try #require(try d.status()["io"]["format_generation"].number)
        try d.call("debug.iofail", ["stop": .bool(true), "destroy": .bool(true)])
        try d.call("debug.badbuffers", ["on": .bool(true)])
        #expect(eventually(5) { (try? d.status())?["io"]["error"].string?.contains("AudioDeviceStop") == true })
        #expect(try d.status()["io"]["format_generation"].number == gen)  // nothing rewritten under the IOProc
        try d.call("debug.badbuffers", ["on": .bool(false)])
        try d.call("debug.iofail", ["stop": .bool(false), "destroy": .bool(false)])
        #expect(
            eventually(5) {
                guard let io = (try? d.status())?["io"] else { return false }
                return io["running"].bool == true && (io["format_generation"].number ?? 0) > gen && io["error"].isNull
            })
    }
}

@Suite("durable run IDs")
struct DurableRunIDTests {
    @Test func lateQuizCannotReuseAnIDReservedByThePreviousDaemon() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let params: [String: JSONValue] = ["at_hz": .number(1000)]
        let oldID = try #require(try d.call("tone.audition", params)["run_id"].string)
        // The CLI has received its quiz ID but has not appended the trial yet.
        try d.restart()
        try d.arm()
        let newID = try #require(try d.call("tone.audition", params)["run_id"].string)
        #expect(oldID == "run-1" && newID == "run-2")
        try ListenerStore(url: d.paths.listenerURL).update {
            $0.trials.append(
                Trial(
                    runId: oldID, date: "2026-01-01T00:00:00Z", headphone: nil, profile: nil, signal: .sine,
                    pulse: false, ops: 0, fault: .none, fromHz: 1000, toHz: 1000, detected: false,
                    stopHz: nil, reactionMs: nil, mode: .quiz))
        }
        try d.restart()
        try d.arm()
        #expect(try d.call("tone.audition", params)["run_id"].string == "run-3")
    }

    @Test func aFailedReservationDoesNotReturnAnIDOrStartATone() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let counter = d.dir.appendingPathComponent("run-counter")
        try FileManager.default.createDirectory(at: counter, withIntermediateDirectories: false)
        let params: [String: JSONValue] = ["at_hz": .number(1000)]
        #expect(d.error("tone.audition", params) == "write_failed")
        #expect(try d.call("tone.status")["run_id"].isNull)
        try FileManager.default.removeItem(at: counter)
        #expect(try d.call("tone.audition", params)["run_id"].string == "run-1")
    }
}

@Suite("config writes after stall")
struct ConfigWritesAfterStallTests {
    @Test func unrelatedWritesPreserveExplicitDefaultPaths() throws {
        let d = try Daemon()
        let profiles = d.dir.appendingPathComponent("profiles").path
        let cache = d.dir.appendingPathComponent("autoeq-cache").path
        var c = Config()
        c.profiles.dir = profiles; c.autoeq.cacheDir = cache
        try JSONEncoder().encode(c).write(to: d.paths.configURL, options: .atomic)
        try d.restart()
        try d.call("config", ["key": .string("profiles.dir"), "value": .string(d.dir.path)])
        #expect(try d.paths.loadConfig().autoeq.cacheDir == cache)
        try d.call("config", ["key": .string("log.level"), "value": .string("debug")])
        #expect(try d.paths.loadConfig().autoeq.cacheDir == cache)
    }

    @Test func failedStateWriteLeavesStalledAndSameStateDoesNotRequireAWrite() throws {
        let d = try Daemon(env: Daemon.fastWatchdog)
        try d.setUpPresetA()
        var c = try d.paths.loadConfig()
        c.profiles.dir = d.dir.appendingPathComponent("profiles").path  // legacy explicit default
        try JSONEncoder().encode(c).write(to: d.paths.configURL, options: .atomic)
        try d.restart()
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        try d.call("debug.stall")
        #expect(eventually { (try? d.status())?["io"]["stalled"].bool == true })
        try Data("{".utf8).write(to: d.paths.configURL, options: .atomic)
        #expect(eventually { (try? d.status())?["config_error"].string != nil })
        #expect(d.error("config", ["key": .string("state"), "value": .string("off")]) == "config_invalid")
        #expect(try d.status()["io"]["stalled"].bool == true)
        #expect(try d.status()["desired_state"].string == "a")
        try d.call("config", ["key": .string("state"), "value": .string("a")])
        let s = try d.status()
        #expect(s["io"]["stalled"].bool == false && s["io"]["running"].bool == true)
        #expect(s["effective_state"].string == "a")
        #expect(try Data(contentsOf: d.paths.configURL) == Data("{".utf8))
    }
}

@Suite("IPC capacity")
struct IPCCapacityTests {
    @Test func idleClientsDoNotBlockPing() throws {
        let d = try Daemon()
        var clients: [Int32] = []
        defer { for fd in clients { close(fd) } }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, byte) in d.paths.socketURL.path.utf8.enumerated() { buf[i] = byte }
        }
        for _ in 0..<128 {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            try #require(fd >= 0)
            clients.append(fd)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            try #require(rc == 0)
        }
        #expect(try d.client.call("ping", timeout: 2)["pong"].bool == true)
    }

    @Test func secondWaitIsRejectedWithoutReplacingTheFirstRun() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        try d.fastSweeps(0.01)
        let p: [String: JSONValue] = ["from_hz": .number(1000), "to_hz": .number(2000)]
        let w = BackgroundWait(d, "tone.sweep", p)
        #expect(eventually { (try? d.call("tone.status"))?["status"].string == "running" })
        let id = try d.call("tone.status")["run_id"]
        defer { _ = try? d.call("tone.stop") }
        // Short timeout guards the red case: the old server starts another waiting run.
        do {
            _ = try d.client.call("tone.sweep", p.merging(["wait": .bool(true)]) { $1 }, timeout: 2)
            Issue.record("second --wait was accepted")
        } catch let e as EarqError {
            #expect(e.code == "ipc_busy")
        }
        #expect(try d.call("tone.status")["run_id"] == id)
        #expect(try d.call("tone.stop")["run_id"] == id)
        #expect(try w.result()["status"].string == "stopped")
    }
}

@Suite("tone options on the real IPC wire")
struct ToneWireOptionTests {
    @Test func sweepConsumesAllForwardedOptions() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        try d.fastSweeps(20)
        let args = [
            "tone", "sweep", "--from", "1000", "--to", "1020", "--on", "b", "--signal", "warble",
            "--level", "-31", "--channel", "left", "--hold-silence", "--pulse", "--loops", "3",
        ]
        #expect(d.cli(args, exit: 1)["error"].string == "no_slot")  // --on b reaches the daemon
        try d.profile("b")
        try d.call("slots", ["b": .string("b")])
        let r = d.cli(args)
        #expect(r["from_hz"].number == 1000 && r["to_hz"].number == 1020)
        #expect(r["signal"].string == "warble" && r["channel"].string == "left")
        #expect(r["level_dbfs"].number == -31 && r["hold_silence"].bool == true && r["pulse"].bool == true)
        #expect(r["loops"].number == 3)
        #expect(abs((r["duration_s"].number ?? 0) - (2 + 3 * log2(1.02) / 20)) < 1e-9)
        #expect(d.cli(args + ["--wait"])["status"].string == "completed")
        #expect(try d.call("tone.status")["hold_silence"].bool == true)
        try d.call("tone.stop")
    }

    @Test func auditionConsumesAllForwardedOptions() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let args = [
            "tone", "audition", "--at", "1200", "--on", "b", "--signal", "sine", "--level", "-32", "--channel",
            "alt-lr", "--hold-silence", "--pulse", "--width", "0.25", "--burst", "0.6", "--order", "abab",
            "--band", #"{"type":"peak","fc_hz":1250,"gain_db":5,"q":2}"#,
            "--vs", #"{"type":"peak","fc_hz":1150,"gain_db":-3,"q":3}"#,
        ]
        #expect(d.cli(args, exit: 1)["error"].string == "no_slot")  // --on b reaches the daemon
        try d.profile("b")
        try d.call("slots", ["b": .string("b")])
        try d.call("debug.render", ["manual": .bool(true)])
        let r = d.cli(args)
        #expect(r["at_hz"].number == 1200 && r["signal"].string == "sine" && r["channel"].string == "alt-lr")
        #expect(r["width_octaves"].number == 0.25 && r["level_dbfs"].number == -32 && r["hold_silence"].bool == true)
        #expect(r["has_band"].bool == true && r["has_vs"].bool == true && r["order"].string == "abab")
        #expect(abs((r["duration_s"].number ?? 0) - 6.9) < 1e-9)  // 8 × 0.6-second bursts and 7 × 0.3-second gaps
        // Audition doesn't echo --pulse. During the first burst at 48 kHz, 0–250 ms is
        // audible; 250–500 ms must be silent before the next pulse.
        #expect((try d.call("debug.render", ["frames": .number(14_400)])["peak"].number ?? 0) > 0.01)
        #expect(try d.call("debug.render", ["frames": .number(4_800)])["peak"].number == 0)
        try d.call("tone.stop")
        try d.call("debug.render", ["manual": .bool(false)])
        let w = d.cli(["tone", "audition", "--at", "1200", "--burst", "0.5", "--wait"])
        #expect(w["status"].string == "completed")
    }
}

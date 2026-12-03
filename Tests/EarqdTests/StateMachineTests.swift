import Foundation
import Testing

@testable import EarqCore

@Suite("earqd state machine")
struct StateMachineTests {
    @Test func desiredVersusEffective() throws {
        let d = try Daemon()
        try d.profile("p1")
        try d.call("slots", ["a": .string("p1")])
        try d.call("use", ["state": .string("a")])
        try d.call("config", ["key": .string("output.device"), "value": .string("absent-dac")])
        var s = try d.status()
        #expect(s["desired_state"].string == "a" && s["effective_state"].string == "detached")
        #expect(s["state_reason"].string?.contains("not connected") == true)
        #expect(s["output"]["present"].bool == false)

        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        s = try d.status()
        #expect(s["effective_state"].string == "a" && s["state_reason"].isNull)
        #expect(s["status_line"].string == "running")

        // slot profile vanishes: last good chain is kept, status flags it
        try FileManager.default.removeItem(at: d.store.dir.appendingPathComponent("p1.json"))
        #expect(eventually { (try? d.status())?["slots"]["a"]["error"].string != nil })
        s = try d.status()
        #expect(s["effective_state"].string == "a" && s["slots"]["a"]["loaded"].bool == true)
        #expect(s["status_line"].string?.hasPrefix("profile error") == true)
    }

    @Test func idleGatingFollowsRunningOutputAndTones() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        #expect(try d.status()["io"]["running"].bool == false)  // Music idle: no IOProc, Mac may sleep
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        #expect(try d.status()["io"]["running"].bool == true)
        #expect(try d.status()["input"]["running_output"].bool == true)
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(false)])
        #expect(eventually { (try? d.status())?["io"]["running"].bool == false })

        // Music quits: tap waits for the source; a tone still runs IO
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "present": .bool(false)])
        #expect(try d.status()["input"]["tap"].string == "waiting_for_source")
        try d.arm()
        try d.call("tone.audition", ["at_hz": .number(1000)])
        #expect(try d.status()["io"]["running"].bool == true)
        try d.call("tone.stop")
        #expect(eventually { (try? d.status())?["io"]["running"].bool == false })
        // Music relaunches: tap re-attaches
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "present": .bool(true)])
        #expect(try d.status()["input"]["tap"].string == "attached")
    }

    @Test func idleGatingPollsWhenRunningOutputNotificationIsMissed() throws {
        let d = try Daemon(env: ["EARQD_TCC_ZERO_MS": "300"])
        try d.setUpPresetA()
        #expect(try d.status()["io"]["running"].bool == false)

        // Core Audio can accept kAudioProcessPropertyIsRunningOutput listeners and never fire them.
        try d.call(
            "debug.app",
            ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true), "notify": .bool(false)])
        #expect(eventually { (try? d.status())?["io"]["running"].bool == true })
        #expect(try d.status()["input"]["running_output"].bool == true)
        #expect(eventually { (try? d.status())?["tcc"].string == "granted" })

        try d.call(
            "debug.app",
            ["bundle_id": .string("com.apple.Music"), "running_output": .bool(false), "notify": .bool(false)])
        #expect(eventually { (try? d.status())?["io"]["running"].bool == false })
        #expect(try d.status()["input"]["running_output"].bool == false)
        // Stopping promptly avoids feeding zeros while sourceRunningOutput is stale (false TCC denied).
        usleep(400_000)
        #expect(try d.status()["tcc"].string == "granted")
    }

    @Test func downwardTrainingSweepIsAcceptedAndGraded() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let r = try d.call(
            "tone.sweep",
            [
                "from_hz": .number(4000), "to_hz": .number(1000), "signal": .string("sine"),
                "octaves_per_second": .number(4),
                "inject": .object([
                    "type": .string("peak"), "fc_hz": .number(2000), "gain_db": .number(9), "q": .number(4),
                ]),
                "trial": .object(["kind": .string("peak")]),
                "wait": .bool(true),
            ])
        #expect(r["status"].string == "completed")
        #expect(r["training"].bool == true)
        let listener = try ListenerStore(url: EarqPaths(supportDir: d.dir).listenerURL).load()
        let last = try #require(listener.trials.last)
        #expect(last.isDownward && last.fromHz == 4000 && last.toHz == 1000 && last.outcome == .miss)
    }

    @Test func routeChangeAbortsToneAndDisarms() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(0.1)
        try d.arm()
        let r = try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)])
        #expect(r["status"].string == "running")
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-speakers")])
        let t = try d.call("tone.status")
        #expect(t["status"].string == "armed_required" && t["armed"].bool == false)
        #expect(t["run"]["outcome"].string == "aborted: route_change")
        #expect(t["route"].string == "sim-speakers")
        #expect(d.error("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)]) == "not_armed")
    }

    @Test func hotUnplugAbortsWithoutResume() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(0.1)
        try d.arm()
        try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)])
        try d.call("debug.device", ["uid": .string("sim-dac"), "present": .bool(false)])
        var s = try d.status()
        #expect(s["effective_state"].string == "detached")
        #expect(s["input"]["tap"].string == "detached")  // tap released so Music is not silenced
        #expect(s["io"]["running"].bool == false)
        #expect(s["tone"]["run"]["outcome"].string == "aborted: route_change")
        try d.call("debug.device", ["uid": .string("sim-dac"), "present": .bool(true)])
        s = try d.status()
        #expect(s["effective_state"].string == "a")  // reattached
        #expect(s["tone"]["status"].string == "armed_required")  // never resumed, must re-arm
        #expect(s["tone"]["run"]["outcome"].string == "aborted: route_change")
    }

    @Test func sleepWakeAbortsToneAndDisarms() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(0.1)
        try d.arm()
        try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "hold_silence": .bool(true)])
        var s = try d.call("debug.sleep")
        #expect(s["sleeping"].bool == true && s["effective_state"].string == "detached")
        #expect(s["tone"]["run"]["outcome"].string == "aborted: sleep")
        #expect(s["tone"]["hold_silence"].bool == false)
        #expect(s["output"]["aggregate"].string == "absent")  // torn down for sleep
        s = try d.call("debug.wake")
        #expect(s["effective_state"].string == "a" && s["output"]["aggregate"].string == "ready")
        #expect(s["tone"]["armed"].bool == false && s["tone"]["status"].string == "armed_required")
    }

    @Test func watchdogDetachesOnStallAndUseRetries() throws {
        let d = try Daemon(env: Daemon.fastWatchdog)
        try d.setUpPresetA()
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        #expect(try d.status()["io"]["running"].bool == true)
        try #require(eventually { (try? d.status())?["tcc"].string == "granted" })  // first callback rendered
        try d.call("debug.stall")
        #expect(eventually { (try? d.status())?["io"]["stalled"].bool == true })
        let s = try d.status()
        #expect(s["desired_state"].string == "a" && s["effective_state"].string == "detached")
        #expect(s["state_reason"].string?.contains("watchdog") == true)
        #expect(s["input"]["tap"].string == "detached")
        let u = try d.call("use", ["state": .string("a")])
        #expect(u["effective_state"].string == "a")
        #expect(try d.status()["io"]["stalled"].bool == false)
        #expect(try d.status()["io"]["running"].bool == true)
    }

    @Test func tccZeroInputHeuristic() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        #expect(eventually { (try? d.status())?["tcc"].string == "granted" })
        try d.call("debug.tcc", ["denied": .bool(true)])
        #expect(eventually { (try? d.status())?["tcc"].string == "denied" })
        #expect(try d.status()["status_line"].string?.contains("permission") == true)
    }

    @Test func formatChangeRecomputesAtNewRateAndAbortsTone() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(0.1)
        try d.arm()
        let gen = try #require(try d.status()["io"]["format_generation"].number)
        try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)])
        let s = try d.call("debug.device", ["uid": .string("sim-dac"), "rate": .number(96000)])
        #expect(s["io"]["sample_rate"].number == 96000)
        #expect(try #require(s["io"]["format_generation"].number) > gen)
        #expect(s["tone"]["run"]["outcome"].string == "aborted: format_change")
        #expect(s["slots"]["a"]["loaded"].bool == true)  // chain rebuilt at the new rate
        #expect(s["effective_state"].string == "a")
        // band near the old Nyquist is now playable
        #expect(
            try d.call("tone.sweep", ["from_hz": .number(20000), "to_hz": .number(30000)])["status"].string == "running"
        )
    }

    @Test func restartForgetsArming() throws {
        let cfg = #"{"state":"a","slots":{"a":"p1"},"output":{"device":"sim-dac"}}"#
        let d1 = try Daemon(config: cfg)
        try d1.profile("p1")
        try d1.call("profile.reload", ["name": .string("p1")])
        try d1.arm()
        #expect(try d1.call("tone.status")["armed"].bool == true)
        d1.proc.terminate(); d1.proc.waitUntilExit()
        // a fresh daemon on the same support dir comes back in A, but disarmed
        let p = Process()
        p.executableURL = try Bin.earqd()
        p.arguments = ["--headless", "--simulate"]
        p.environment = ProcessInfo.processInfo.environment.merging(["EARQ_SUPPORT_DIR": d1.dir.path]) { $1 }
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { p.terminate(); p.waitUntilExit() }
        #expect(eventually(10) { (try? d1.call("ping")) != nil })
        let s = try d1.status()
        #expect(s["desired_state"].string == "a" && s["effective_state"].string == "a")
        #expect(s["tone"]["armed"].bool == false)
    }
}

import Foundation
import earq_dsp
import Testing

@testable import EarqCore

// Regression tests for the second review round (daemon side).

@Suite("IPC integer validation")
struct IPCIntegerTests {
    @Test func nonIntegralOrHugeLoopsAreUsageErrorsAndTheDaemonSurvives() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let base: [String: JSONValue] = ["from_hz": .number(1000), "to_hz": .number(2000)]
        for bad: JSONValue in [.number(1.9), .number(1e30), .string("1e30"), .number(-1), .number(9)] {
            #expect(d.error("tone.sweep", base.merging(["loops": bad]) { $1 }) == "usage", "\(bad)")
        }
        #expect(try d.call("ping")["pong"].bool == true)
        #expect(try d.call("tone.status")["status"].string == "idle")  // nothing started
        let ok = try d.call("tone.sweep", base.merging(["loops": .number(2)]) { $1 })
        #expect(ok["loops"].number == 2)
        try d.call("tone.stop")
    }

    @Test func hugeArmingGenerationIsRejectedNotATrap() throws {
        let d = try Daemon()
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        #expect(d.error("debug.arm", ["route": .string("sim-dac"), "generation": .number(1e30)]) == "usage")
        #expect(d.error("debug.arm", ["route": .string("sim-dac"), "generation": .number(1.5)]) == "usage")
        #expect(try d.call("ping")["pong"].bool == true)
    }
}

@Suite("route instance arming")
struct RouteInstanceTests {
    @Test func rebuildingTheAggregateForTheSameUIDDisarmsAndAbortsTheTone() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(0.1)
        try d.arm()
        let shown = try d.call("tone.status")
        try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "hold_silence": .bool(true)])
        let s = try d.call("debug.rebuild")
        #expect(s["output"]["aggregate"].string == "ready" && s["tone"]["route"].string == "sim-dac")
        #expect(s["tone"]["armed"].bool == false)
        #expect(s["tone"]["run"]["outcome"].string == "aborted: route_change")
        #expect(s["tone"]["hold_silence"].bool == false)
        #expect(d.error("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)]) == "not_armed")
        // a confirmation shown for the old aggregate no longer arms
        #expect(
            d.error("debug.arm", ["route": shown["route"], "generation": shown["route_generation"]]) == "route_changed")
    }
}

@Suite("training trial validation")
struct TrainingTrialValidationTests {
    @Test func broadbandTrainingSweepsAreRejected() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let base: [String: JSONValue] = ["from_hz": .number(1000), "to_hz": .number(2000)]
        let none = base.merging(["signal": .string("pink"), "trial": .object(["kind": .string("none")])]) { $1 }
        #expect(d.error("tone.sweep", none) == "usage")
        let peak = base.merging([
            "signal": .string("pink"), "trial": .object(["kind": .string("peak")]),
            "inject": .object(["fc_hz": .number(1400), "gain_db": .number(9), "q": .number(2)]),
        ]) { $1 }
        #expect(d.error("tone.sweep", peak) == "usage")
        // the configured default signal is used when none is given: still rejected when broadband
        try d.call("config", ["key": .string("sweep.signal"), "value": .string("pink")])
        #expect(d.error("tone.sweep", base.merging(["trial": .object(["kind": .string("none")])]) { $1 }) == "usage")
        #expect(try d.call("tone.status")["status"].string == "idle")
        // a plain (non-training) broadband sweep is still fine
        #expect(try d.call("tone.sweep", base)["signal"].string == "pink")
        try d.call("tone.stop")
    }
}

@Suite("run ids")
struct RunIDTests {
    @Test func runIDsContinueAfterPersistedTrialsAcrossRestarts() throws {
        let d = try Daemon()
        let old = Trial(
            runId: "run-7", date: "2026-01-01T00:00:00Z", headphone: nil, profile: nil, signal: .sine, pulse: false,
            ops: 0, fault: .none, fromHz: 1000, toHz: 2000, detected: false, stopHz: nil, reactionMs: nil,
            mode: .quiz)
        try ListenerStore(url: d.paths.listenerURL).update {
            $0.trials.append(old)
            $0.trials.append(
                Trial(
                    runId: "legacy-id", date: old.date, headphone: nil, profile: nil, signal: .sine, pulse: false,
                    ops: 0, fault: .none, fromHz: 1000, toHz: 2000, detected: false, stopHz: nil, reactionMs: nil))
        }
        try d.restart()
        try d.setUpPresetA()
        try d.arm()
        let r = try d.call("tone.audition", ["at_hz": .number(1000), "burst_seconds": .number(0.5)])
        #expect(r["run_id"].string == "run-8")
        try d.call("tone.stop")
    }
}

@Suite("config default paths")
struct ConfigDefaultPathTests {
    @Test func readsReportEffectivePathsAndSettingTheDefaultStoresNil() throws {
        let d = try Daemon()
        let profiles = d.dir.appendingPathComponent("profiles").path
        let cache = d.dir.appendingPathComponent("autoeq-cache").path
        #expect(try d.call("config", ["key": .string("profiles.dir")])["value"].string == profiles)
        #expect(try d.call("config", ["key": .string("autoeq.cache_dir")])["value"].string == cache)
        let all = try d.call("config")
        #expect(all["profiles"]["dir"].string == profiles && all["autoeq"]["cache_dir"].string == cache)
        #expect(try d.status()["config"]["profiles"]["dir"].string == profiles)

        let other = d.dir.appendingPathComponent("elsewhere").path
        #expect(
            try d.call("config", ["key": .string("profiles.dir"), "value": .string(other)])["value"].string == other)
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().profiles.dir == other)
        // writing the effective default back (or null) stores "automatic", so it follows the support dir
        let r = try d.call("config", ["key": .string("profiles.dir"), "value": .string(profiles)])
        #expect(r["value"].string == profiles)
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().profiles.dir == nil)
        try d.call("config", ["key": .string("autoeq.cache_dir"), "value": .string(other)])
        try d.call("config", ["key": .string("autoeq.cache_dir"), "value": .null])
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().autoeq.cacheDir == nil)
        #expect(try d.call("config", ["key": .string("autoeq.cache_dir")])["value"].string == cache)
        try d.call("config", ["key": .string("autoeq.cache_dir"), "value": .string(cache)])
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().autoeq.cacheDir == nil)
    }
}

@Suite("config state after stall")
struct ConfigStateAfterStallTests {
    @Test func configStateRetriesAfterAWatchdogDetachLikeUse() throws {
        let d = try Daemon(env: Daemon.fastWatchdog)
        try d.setUpPresetA()
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        try #require(eventually { (try? d.status())?["tcc"].string == "granted" })  // first callback rendered
        try d.call("debug.stall")
        #expect(eventually { (try? d.status())?["io"]["stalled"].bool == true })
        let r = try d.call("config", ["key": .string("state"), "value": .string("a")])
        #expect(r["saved"].bool == true)
        let s = try d.status()
        #expect(s["io"]["stalled"].bool == false)
        #expect(s["input"]["tap"].string == "attached")
        #expect(s["io"]["running"].bool == true)
        #expect(s["effective_state"].string == "a")
    }
}

@Suite("clipping status")
struct ClippingStatusTests {
    @Test func toneCeilingIsNotMusicClipping() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        // a flat -20 dBFS sine peaks at 0.14, so the post-DSP tone ceiling limits every cycle
        let r = try d.client.call(
            "tone.sweep",
            [
                "from_hz": .number(1000), "to_hz": .number(1000), "signal": .string("sine"),
                "level_dbfs": .number(-20), "on": .string("off"), "wait": .bool(true),
            ],
            timeout: 30)
        #expect(r["status"].string == "completed")
        let s = try d.status()
        #expect(s["clipping"]["clipped"].bool == false)
        #expect(s["status_line"].string == "running")
    }

    @Test func musicClippingIsReportedAndDecays() throws {
        let d = try Daemon()
        let json = #"{"preamp_db": 46, "bands": []}"#  // the simulated 0.01 sine reaches 2.0
        _ = try d.store.apply(name: "hot", json: Data(json.utf8))
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        try d.call("slots", ["a": .string("hot")])
        try d.call("use", ["state": .string("a")])
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        #expect(eventually { (try? d.status())?["clipping"]["clipped"].bool == true })
        #expect(try d.status()["status_line"].string == "running (clipping detected)")
        #expect(try #require(try d.status()["clipping"]["peak_dbfs"].number) > 5)
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(false)])
        #expect(eventually(8) { (try? d.status())?["clipping"]["clipped"].bool == false })
        #expect(try d.status()["status_line"].string == "running")
    }

    @Test func rateChangeClearsClipping() throws {
        let d = try Daemon()
        let json = #"{"preamp_db": 46, "bands": []}"#
        _ = try d.store.apply(name: "hot", json: Data(json.utf8))
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        try d.call("slots", ["a": .string("hot")])
        try d.call("use", ["state": .string("a")])
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        #expect(eventually { (try? d.status())?["clipping"]["clipped"].bool == true })
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(false)])
        let s = try d.call("debug.device", ["uid": .string("sim-dac"), "rate": .number(96000)])
        #expect(s["clipping"]["clipped"].bool == false)
    }
}

@Suite("tone ceiling and arming")
struct CeilingAndArmingTests {
    @Test func configuredLevelAboveTheCeilingStillClampsSweepAndAudition() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        try d.call("config", ["key": .string("sweep.level_dbfs"), "value": .number(0)])
        let s = try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)])
        #expect(s["level_dbfs"].number == -20)
        #expect(try d.call("tone.status")["run"]["level_dbfs"].number == -20)
        let a = try d.call("tone.audition", ["at_hz": .number(1000), "burst_seconds": .number(0.5)])
        #expect(a["level_dbfs"].number == -20)
        let explicit = try d.call(
            "tone.audition", ["at_hz": .number(1000), "level_dbfs": .number(-5), "burst_seconds": .number(0.5)])
        #expect(explicit["level_dbfs"].number == -20)
        try d.call("tone.stop")
    }

    @Test func disarmingMidToneAbortsItAndReleasesHold() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(0.1)
        try d.arm()
        try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "hold_silence": .bool(true)])
        let t = try d.call("debug.arm", ["armed": .bool(false)])
        #expect(t["armed"].bool == false && t["status"].string == "armed_required")
        #expect(t["run"]["outcome"].string == "aborted: disarmed")
        #expect(t["hold_silence"].bool == false)
        #expect(d.error("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)]) == "not_armed")
    }

    @Test func unarmedTrainingIsRejectedWithExitOne() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.profile("ar5000/main")
        let env = CLIEnv(paths: d.paths, appSearchPaths: [])
        for args in [
            ["train", "trial", "ar5000/main", "--kind", "peak"], ["train", "quiz", "ar5000/main", "--kind", "dip"],
        ] {
            let r = runCLI(args, env: env)
            #expect(r.exit == 1, "\(args)")
            let o = try JSONDecoder().decode(JSONValue.self, from: Data(r.stdout.utf8))
            #expect(o["error"].string == "not_armed", "\(args)")
        }
        #expect(try d.call("tone.status")["run"].isNull)  // nothing ever played
    }

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["EARQD_TEST_REAL_HAL"] == "1"
                && ProcessInfo.processInfo.environment["CI"] == nil,
            "requires EARQD_TEST_REAL_HAL=1 outside CI (registers Core Audio listeners)")
    )
    func debugArmingNeedsSimulate() throws {
        // Core Audio backend, but detached with no output.device: no aggregate, tap or IO is created.
        var tmpl = Array("/tmp/eqd-XXXXXX".utf8CString)
        let dir = URL(fileURLWithPath: String(cString: try #require(mkdtemp(&tmpl))))
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = Process()
        p.executableURL = try Bin.earqd()
        p.arguments = ["--headless"]
        p.environment = ProcessInfo.processInfo.environment.merging(["EARQ_SUPPORT_DIR": dir.path]) { $1 }
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        defer { p.terminate(); p.waitUntilExit() }
        let c = IPCClient(socketPath: dir.appendingPathComponent("earqd.sock").path, timeout: 5)
        #expect(eventually(10) { (try? c.call("ping", timeout: 1)) != nil })
        #expect(try c.call("status")["mode"]["simulated"].bool == false)
        for m in ["debug.arm", "debug.device", "debug.rebuild"] {
            do {
                _ = try c.call(m, ["armed": .bool(true)])
                Issue.record("\(m) succeeded without --simulate")
            } catch let e as EarqError { #expect(e.code == "unknown_method", "\(m)") }
        }
        #expect(try c.call("tone.status")["armed"].bool == false)
    }
}

@Suite("auto headroom")
struct AutoHeadroomTests {
    func peakDb(_ bands: [(Double, Double, Double)], rate: Double) -> Double {
        var d = earq_chain_desc()
        d.band_count = UInt32(bands.count)
        withUnsafeMutableBytes(of: &d.bands) { raw in
            let b = raw.bindMemory(to: earq_band.self)
            for (i, x) in bands.enumerated() {
                b[i] = earq_band(
                    type: EARQ_BAND_PEAK, channel: EARQ_CH_BOTH, fc_hz: x.0, gain_db: x.1, q: x.2, enabled: true)
            }
        }
        return earq_curve_peak_db(&d, EARQ_CH_BOTH, rate)
    }

    @Test func autoPreampFollowsTheEngineRate() throws {
        let d = try Daemon()
        let bands: [(Double, Double, Double)] = [(16000, 12, 2), (23000, 12, 2)]
        let json =
            #"{"preamp_db": 0, "bands": [{"type":"peak","fc_hz":16000,"gain_db":12,"q":2},"#
            + #"{"type":"peak","fc_hz":23000,"gain_db":12,"q":2}]}"#
        _ = try d.store.apply(name: "air", json: Data(json.utf8))
        try d.call("config", ["key": .string("headroom.mode"), "value": .string("auto")])
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        try d.call("slots", ["a": .string("air")])
        try d.call("use", ["state": .string("a")])
        let at48 = try #require(try d.status()["slots"]["a"]["preamp_db"].number)
        #expect(abs(at48 - (-peakDb(bands, rate: 48000) - 1)) < 1e-6)
        let s = try d.call("debug.device", ["uid": .string("sim-dac"), "rate": .number(96000)])
        let at96 = try #require(s["slots"]["a"]["preamp_db"].number)
        #expect(abs(at96 - (-peakDb(bands, rate: 96000) - 1)) < 1e-6)
        #expect(abs(at96 - at48) > 1)  // bilinear warping really does change the overlap
        // profile mode reports the profile's own preamp
        try d.call("config", ["key": .string("headroom.mode"), "value": .string("profile")])
        #expect(try d.status()["slots"]["a"]["preamp_db"].number == 0)
    }
}

@Suite("output progress watchdog")
struct OutputProgressTests {
    @Test func callbacksWithoutRenderedOutputAbortTheToneAndRevalidate() throws {
        let d = try Daemon(env: Daemon.fastWatchdog)
        try d.setUpPresetA()
        try d.fastSweeps(0.1)  // 10 s sweep
        try d.arm()
        try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000)])
        let gen = try #require(try d.status()["io"]["format_generation"].number)
        try d.call("debug.badbuffers", ["on": .bool(true)])
        #expect(eventually(5) { (try? d.call("tone.status"))?["run"]["outcome"].string == "aborted: io_no_progress" })
        #expect(try #require(try d.status()["io"]["format_generation"].number) > gen)  // revalidated
        try d.call("debug.badbuffers", ["on": .bool(false)])
        #expect(try d.status()["io"]["stalled"].bool == false)  // not a heartbeat stall
    }
}

@Suite("IO start and stop failures")
struct IOFailureTests {
    func playing(_ d: Daemon) throws {
        try d.setUpPresetA()
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
    }

    @Test func transientStartFailureIsRetriedAutomatically() throws {
        let d = try Daemon()
        try d.call("debug.iofail", ["start_held": .bool(true)])
        try playing(d)
        let s = try d.status()
        #expect(s["io"]["running"].bool == false)
        #expect(s["io"]["error"].string?.contains("AudioDeviceStart") == true)
        #expect(s["io"]["format_error"].isNull)  // a start failure is not a format problem
        try d.call("debug.iofail", ["start_held": .bool(false)])
        #expect(eventually(12) { (try? d.status())?["io"]["running"].bool == true })  // backoff retry, no use
        #expect(try d.status()["io"]["error"].isNull)
        #expect(try d.status()["effective_state"].string == "a")
    }

    @Test func explicitUseRetriesTheStartAtOnce() throws {
        let d = try Daemon()
        try d.call("debug.iofail", ["start": .number(1000)])
        try playing(d)
        usleep(1_500_000)  // a few failed attempts: the backoff is now longer than a second
        #expect(try d.status()["io"]["running"].bool == false)
        #expect(try d.status()["effective_state"].string == "detached")
        try d.call("debug.iofail", ["start": .number(0)])
        try d.call("use", ["state": .string("a")])
        #expect(try d.status()["io"]["running"].bool == true)
    }

    @Test func failedStopKeepsTheLayoutAndEngineUntilItSucceeds() throws {
        let d = try Daemon()
        try playing(d)
        #expect(try d.status()["io"]["running"].bool == true)
        let gen = try #require(try d.status()["io"]["format_generation"].number)
        try d.call("debug.iofail", ["stop": .bool(true)])
        let s = try d.call("debug.device", ["uid": .string("sim-dac"), "rate": .number(96000)])
        #expect(s["io"]["sample_rate"].number == 48000)  // engine not reset under a live IOProc
        #expect(s["io"]["format_generation"].number == gen)  // layout not rewritten
        #expect(s["io"]["error"].string?.contains("AudioDeviceStop") == true)
        #expect(s["effective_state"].string == "detached")
        try d.call("debug.iofail", ["stop": .bool(false)])
        #expect(eventually(5) { (try? d.status())?["io"]["sample_rate"].number == 96000 })
        #expect(eventually(5) { (try? d.status())?["io"]["running"].bool == true })
        let after = try d.status()
        #expect(after["io"]["error"].isNull && after["effective_state"].string == "a")
    }
}

@Suite("config headphone")
struct ConfigHeadphoneTests {
    @Test func configHeadphoneSwitchesSlotsLikeTheHeadphoneCommand() throws {
        let d = try Daemon()
        try d.profile("arya/main")
        try d.profile("arya/warm")
        try d.profile("hd600/main")
        try d.call("headphone", ["name": .string("arya")])
        try d.call("slots", ["a": .string("main"), "b": .string("warm")])
        let r = try d.call("config", ["key": .string("headphone"), "value": .string("hd600")])
        #expect(r["value"].string == "hd600" && r["saved"].bool == true)
        var c = try EarqPaths(supportDir: d.dir).loadConfig()
        #expect(c.slots.a == "hd600/main" && c.slots.b == nil)
        #expect(c.headphones["arya"]?.a == "arya/main" && c.headphones["arya"]?.b == "arya/warm")
        try d.call("config", ["key": .string("headphone"), "value": .string("arya")])
        c = try EarqPaths(supportDir: d.dir).loadConfig()
        #expect(c.slots.a == "arya/main" && c.slots.b == "arya/warm")
        try d.call("config", ["key": .string("headphone"), "value": .null])
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().headphone == nil)
        #expect(d.error("config", ["key": .string("headphone"), "value": .string("../x")]) == "invalid_name")
    }
}

@Suite("daemon paths")
struct DaemonPathTests {
    @Test func slotBAndClearingTheActiveSlot() throws {
        let d = try Daemon()
        try d.profile("p1")
        try d.profile("p2", gain: -6)
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        try d.call("slots", ["a": .string("p1"), "b": .string("p2")])
        #expect(try d.call("use", ["state": .string("b")])["effective_state"].string == "b")
        #expect(try d.status()["slots"]["b"]["loaded"].bool == true)
        try d.call("slots", ["b": .null])  // clear the slot that is playing
        let s = try d.status()
        #expect(s["desired_state"].string == "b" && s["effective_state"].string == "off")
        #expect(s["state_reason"].string == "slot b is empty")
        #expect(d.error("use", ["state": .string("b")]) == "no_slot")
    }

    @Test func toneBaseSelectsASlotOrFlat() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let base: [String: JSONValue] = ["at_hz": .number(1000), "burst_seconds": .number(0.5)]
        #expect(d.error("tone.audition", base.merging(["on": .string("b")]) { $1 }) == "no_slot")
        #expect(d.error("tone.audition", base.merging(["on": .string("z")]) { $1 }) == "usage")
        for on in ["a", "off"] {
            #expect(try d.call("tone.audition", base.merging(["on": .string(on)]) { $1 })["status"].string == "running")
        }
        try d.profile("p2")
        try d.call("slots", ["b": .string("p2")])
        #expect(try d.call("tone.audition", base.merging(["on": .string("b")]) { $1 })["status"].string == "running")
        try d.call("tone.stop")
    }

    @Test func downwardSweepStopIsCorrectedTowardsTheStart() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(0.25)
        try d.call("config", ["key": .string("sweep.reaction_ms"), "value": .number(400)])
        try d.arm()
        try d.call("tone.sweep", ["from_hz": .number(4000), "to_hz": .number(1000), "signal": .string("sine")])
        #expect(eventually { (try? d.call("tone.status"))?["current_hz"].number ?? 4000 < 3600 })
        let stop = try d.call("tone.stop")["stopped_at"]
        let raw = try #require(stop["raw_hz"].number), adj = try #require(stop["adjusted_hz"].number)
        #expect(raw < 4000 && adj > raw && adj <= 4000)
        #expect(abs(adj - min(4000, raw * pow(2, 0.25 * 0.4))) < 1e-6)  // heard ~0.1 oct earlier (higher)
    }

    func trials(_ d: Daemon) throws -> [Trial] { try ListenerStore(url: d.paths.listenerURL).load().trials }

    @Test func trainingSweepsThatRunOutAreRecordedAsMissOrCorrectRejection() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(1)
        try d.arm()
        let sweep: [String: JSONValue] = [
            "from_hz": .number(1000), "to_hz": .number(2000), "signal": .string("sine"), "wait": .bool(true),
        ]
        let none = try d.client.call(
            "tone.sweep", sweep.merging(["trial": .object(["kind": .string("none")])]) { $1 }, timeout: 30)
        #expect(none["status"].string == "completed")
        let peak = try d.client.call(
            "tone.sweep",
            sweep.merging([
                "trial": .object(["kind": .string("peak")]),
                "inject": .object(["fc_hz": .number(1400), "gain_db": .number(9), "q": .number(2)]),
            ]) { $1 }, timeout: 30)
        #expect(peak["status"].string == "completed")
        let t = try trials(d)
        #expect(t.map(\.runId) == [none["run_id"].string, peak["run_id"].string].compactMap { $0 })
        #expect(t.map(\.outcome) == [.correctRejection, .miss])
        #expect(t.allSatisfy { !$0.detected && $0.stopHz == nil })
    }

    @Test func abortedTrainingSweepsAreNotRecorded() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(0.1)
        try d.arm()
        try d.call(
            "tone.sweep",
            [
                "from_hz": .number(1000), "to_hz": .number(2000), "signal": .string("sine"),
                "trial": .object(["kind": .string("none")]),
            ])
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-speakers")])
        #expect(try d.call("tone.status")["run"]["outcome"].string == "aborted: route_change")
        #expect(try trials(d).isEmpty)
    }
}

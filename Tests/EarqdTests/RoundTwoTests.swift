import Foundation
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
            $0.trials.append(Trial(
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
        let d = try Daemon()
        try d.setUpPresetA()
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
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
        try d.store.apply(name: "hot", json: Data(json.utf8))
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
        try d.store.apply(name: "hot", json: Data(json.utf8))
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

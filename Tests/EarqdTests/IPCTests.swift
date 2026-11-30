import Darwin
import Foundation
import Testing

@testable import EarqCore

@Suite("earqd IPC round-trips")
struct IPCTests {
    @Test func statusReportsDesiredEffectiveAndDoctorContract() throws {
        let d = try Daemon()
        let s = try d.status()
        #expect(s["desired_state"].string == "detached")
        #expect(s["effective_state"].string == "detached")
        #expect(["enabled", "requiresApproval", "notRegistered", "notFound"].contains(s["smappservice"].string ?? ""))
        #expect(["granted", "denied", "unknown"].contains(s["tcc"].string ?? ""))
        #expect(s["mode"]["simulated"].bool == true && s["mode"]["headless"].bool == true)
        #expect(s["config"]["input"]["source"].string == "com.apple.Music")
        #expect(s["tone"]["status"].string == "armed_required")
        #expect(s["io"]["running"].bool == false)
        // first start writes the default config atomically
        #expect(FileManager.default.fileExists(atPath: d.paths.configURL.path))
    }

    @Test func devicesListsOutputsAndApps() throws {
        let d = try Daemon()
        let v = try d.call("devices")
        let outs = v["outputs"].array
        #expect(
            outs.contains { $0["uid"].string == "sim-dac" && $0["rate"].number == 48000 && $0["name"].string != nil })
        #expect(v["apps"].array.contains { $0["bundle_id"].string == "com.apple.Music" })
    }

    @Test func configGetSetPersistsAtomically() throws {
        let d = try Daemon()
        let all = try d.call("config")
        #expect(all["switch"]["crossfade_ms"].number == 10)
        #expect(try d.call("config", ["key": .string("sweep.level_dbfs")])["value"].number == -45)

        let r = try d.call("config", ["key": .string("switch.crossfade_ms"), "value": .number(25)])
        #expect(r["saved"].bool == true && r["value"].number == 25)
        let disk = try EarqPaths(supportDir: d.dir).loadConfig()
        #expect(disk.switch.crossfadeMs == 25)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: d.dir.path).filter { $0.contains(".tmp-") }
        #expect(leftovers.isEmpty)

        // config.get / config.set aliases
        try d.call("config.set", ["key": .string("log.level"), "value": .string("debug")])
        #expect(try d.call("config.get", ["key": .string("log.level")])["value"].string == "debug")

        // CLI passes JSON-decoded values: a numeric-looking device UID is coerced back to a string
        try d.call("config", ["key": .string("output.device"), "value": .number(123)])
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().output.device == "123")
        try d.call("config", ["key": .string("output.device"), "value": .null])
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().output.device == nil)

        #expect(d.error("config", ["key": .string("nope.key"), "value": .number(1)]) == "unknown_key")
        #expect(d.error("config", ["key": .string("sweep.signal"), "value": .string("square")]) == "invalid_value")
        #expect(d.error("config", ["key": .string("sweep.stop_hotkey"), "value": .string("ctrl+")]) == "invalid_value")
        #expect(
            d.error("config", ["key": .string("switch.crossfade_ms"), "value": .string("fast")]) == "invalid_value")
        #expect(d.error("config", ["key": .string("input.source"), "value": .null]) == "invalid_value")
        // rejected writes leave disk untouched
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().sweep.signal == .pinkThird)
    }

    @Test func useAndSlots() throws {
        let d = try Daemon()
        #expect(d.error("use", ["state": .string("a")]) == "no_slot")
        #expect(d.error("use", ["state": .string("z")]) == "usage")
        #expect(d.error("slots", ["a": .string("missing")]) == "profile_not_found")
        let rev = try d.profile("arya")
        let r = try d.call("slots", ["a": .string("arya")])
        #expect(r["slots"]["a"].string == "arya")
        #expect(r["loaded"]["a"]["rev"].string == rev && r["loaded"]["a"]["loaded"].bool == true)

        // desired a, but no output device: effective stays detached and says why
        let u = try d.call("use", ["state": .string("a")])
        #expect(u["desired_state"].string == "a" && u["effective_state"].string == "detached")
        #expect(u["state_reason"].string?.contains("output.device") == true)

        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        let s = try d.status()
        #expect(s["effective_state"].string == "a")
        #expect(s["input"]["tap"].string == "attached")
        #expect(s["slots"]["a"]["name"].string == "arya")

        #expect(try d.call("use", ["state": .string("off")])["effective_state"].string == "off")
        #expect(try d.call("use", ["state": .string("detached")])["effective_state"].string == "detached")
        #expect(try d.status()["input"]["tap"].string == "detached")
        #expect(try EarqPaths(supportDir: d.dir).loadConfig().state == .detached)

        // clearing a slot
        try d.call("slots", ["a": .string("")])
        #expect(try d.status()["slots"]["a"]["name"].isNull)
    }

    @Test func profileReloadReportsActive() throws {
        let d = try Daemon()
        try d.setUpPresetA("p1")
        let rev2 = try d.profile("p1", gain: -6)
        let r = try d.call("profile.reload", ["name": .string("p1"), "rev": .string(rev2)])
        #expect(r["active"].bool == true)
        #expect(r["rev"].string == rev2)

        try d.profile("other")
        let o = try d.call("profile.reload", ["name": .string("other"), "rev": .string("x")])
        #expect(o["active"].bool == false && o["reason"].string?.contains("not assigned") == true)

        // assigned to B but A is playing: saved, not active
        try d.call("slots", ["b": .string("other")])
        let b = try d.call("profile.reload", ["name": .string("other")])
        #expect(b["active"].bool == false && b["slots"].array == [.string("b")])

        // stale rev
        let stale = try d.call("profile.reload", ["name": .string("p1"), "rev": .string("deadbeef")])
        #expect(stale["active"].bool == false)
    }

    @Test func toneRequiresLocalArming() throws {
        let d = try Daemon()
        let sweep: [String: JSONValue] = ["from_hz": .number(1000), "to_hz": .number(2000)]
        #expect(d.error("tone.sweep", sweep) == "no_output")
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        #expect(d.error("tone.sweep", sweep) == "not_armed")
        #expect(d.error("tone.audition", ["at_hz": .number(3000)]) == "not_armed")
        #expect(try d.call("tone.status")["status"].string == "armed_required")
        // arming is local-only: there is no agent-facing arm method
        #expect(d.error("tone.arm") == "unknown_method")
        try d.arm()
        #expect(try d.call("tone.status")["status"].string == "idle")
        #expect(try d.call("tone.status")["armed"].bool == true)
    }

    @Test func armedSweepMarkStopStatus() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.fastSweeps(0.1)  // 1 kHz → 2 kHz in 10 s: still running when the stop arrives
        try d.arm()
        let r = try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "level_dbfs": .number(-5)])
        #expect(r["status"].string == "running")
        #expect(r["level_dbfs"].number == -20)  // post-DSP ceiling is not agent-overridable
        let run = try #require(r["run_id"].string)
        #expect(try d.status()["io"]["running"].bool == true)

        #expect(eventually { (try? d.call("tone.status"))?["current_hz"].number ?? 0 > 1000 })
        let st = try d.call("tone.status")
        #expect(st["status"].string == "running" && st["run_id"].string == run)

        let stop = try d.call("tone.stop")
        #expect(stop["stopped"].bool == true && stop["run_id"].string == run)
        let raw = try #require(stop["stopped_at"]["raw_hz"].number),
            adj = try #require(stop["stopped_at"]["adjusted_hz"].number)
        #expect(raw >= 1000 && raw <= 2000)
        #expect(adj <= raw && adj >= 1000)  // reaction-delay correction on an upward sweep
        #expect(stop["stopped_at"]["kind"].string == "stop" && stop["stopped_at"]["run_id"].string == run)
        let after = try d.call("tone.status")
        #expect(after["status"].string == "idle")
        #expect(after["run"]["outcome"].string == "stopped")
        #expect(after["stops"].array.count == 1)
        #expect(d.error("tone.mark", ["kind": .string("peak")]) == "unknown_method")
        // stopping when nothing plays records no stop point
        #expect(try d.call("tone.stop")["stopped_at"] == .null)
    }

    @Test func stopHotkeyDefaultsToCommandQuoteAndReportsItsState() throws {
        let d = try Daemon()
        let st = try d.call("tone.status")
        #expect(st["stop_hotkey"].string == "cmd+'")
        #expect(st["hotkey"].string?.hasPrefix("unavailable: headless") == true)  // no menubar in tests
        for ok in ["cmd+;", "cmd+\\", "cmd+/", "cmd+shift+period", "f13", "space"] {
            #expect(d.error("config", ["key": .string("sweep.stop_hotkey"), "value": .string(ok)]) == nil, "\(ok)")
        }
        #expect(
            d.error("config", ["key": .string("sweep.stop_hotkey"), "value": .string("cmd+nope")]) == "invalid_value")
    }

    @Test func signalVariantsAndPulseAreAccepted() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        for sig in ["pink-sixth", "warble", "pink-oct", "sine", "pink-third"] {
            let s = try d.call(
                "tone.sweep",
                ["from_hz": .number(1000), "to_hz": .number(1200), "signal": .string(sig), "pulse": .bool(true)])
            #expect(s["status"].string == "running" && s["signal"].string == sig)
            let a = try d.call("tone.audition", ["at_hz": .number(3000), "signal": .string(sig), "pulse": .bool(true)])
            #expect(a["status"].string == "running")
        }
        #expect(d.error("tone.audition", ["at_hz": .number(3000), "signal": .string("pink")]) == "usage")
        let l = try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "loops": .number(3)])
        #expect(l["loops"].number == 3)
        #expect(
            d.error("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "loops": .number(9)]) == "usage")
        #expect(
            d.error("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "signal": .string("chirp")])
                == "usage")
        try d.call("tone.stop")
    }

    @Test func blindTrainingTrialIsGradedRecordedAndApplied() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.profile("ar5000/main", gain: 0)  // flat: training windows avoid enabled corrections
        try d.arm()
        try d.call("debug.render", ["manual": .bool(true)])
        let rate = try #require(try d.status()["io"]["sample_rate"].number)
        let w = d.cli(["train", "windows", "ar5000/main"])
        #expect(w["windows"].array.count == 2)

        // hit: fault at 1.1 kHz in window 0 (the first 4 s never hold the fault), stop ~0.6 s after passing it
        let t = d.cli([
            "train", "trial", "ar5000/main", "--kind", "peak", "--gain", "9", "--speed", "0.12", "--fc", "1100",
        ])
        let id = try #require(t["run_id"].string)
        #expect(t["status"].string == "running" && t["fc_hz"] == .null)  // position stays hidden
        let from = try #require(t["sweep"]["from_hz"].number)
        let wantHz = 1100 * pow(2, 0.12 * 0.6)
        let frames = (rate * log2(wantHz / from) / 0.12).rounded() + 1
        try d.call("debug.render", ["frames": .number(frames)])
        let stop = try d.call("tone.stop")
        #expect(stop["stopped"].bool == true)
        let raw = try #require(stop["stopped_at"]["raw_hz"].number)
        #expect(abs(raw - wantHz) < 0.01)
        let res = d.cli(["train", "result", id])
        #expect(res["result"].string == "hit" && res["fc_hz"].number == 1100)
        let rt = try #require(res["reaction_ms"].number)  // measured from the audible onset (~0.17 oct early)
        let onset = 1100 / pow(2, Trial.spreadOctaves(signal: .pinkThird, q: 4))
        #expect(abs(rt - 1000 * log2(wantHz / onset) / 0.12) < 0.1)
        #expect(d.cli(["train", "answer", id, "peak"])["named_correctly"].bool == true)

        // catch trial: stopping without a fault is a false alarm
        let c = d.cli(["train", "trial", "ar5000/main", "--kind", "none", "--speed", "0.12"])
        let cid = try #require(c["run_id"].string)
        try d.call("debug.render", ["frames": .number(rate)])
        try d.call("tone.stop")
        #expect(d.cli(["train", "result", cid])["result"].string == "false_alarm")

        let show = d.cli(["listener"])
        #expect(show["trials"].number == 2 && show["false_alarm_rate"].number == 1)
        let nx = d.cli(["train", "next"])
        #expect(nx["mode"].string == "quiz" && nx["command"].string?.hasPrefix("earq train quiz") == true)

        // forced-choice quiz: recorded once it has played, graded by the answer
        let qz = d.cli(["train", "quiz", "ar5000/main", "--kind", "dip", "--gain", "12", "--burst", "0.5"])
        let qid = try #require(qz["run_id"].string)
        #expect(qz["mode"].string == "quiz")
        #expect(d.cli(["train", "result", qid], exit: 1)["error"].string == "trial_not_found")  // still playing
        try d.call("debug.render", ["frames": .number(rate * 1.4 + 512)])  // 0.5 s, 0.4 s gap, 0.5 s
        #expect(eventually { (try? d.call("tone.status"))?["run"]["outcome"].string == "completed" })
        #expect(d.cli(["train", "result", qid])["result"].string == "awaiting_answer")
        let qa = d.cli(["train", "answer", qid, "dip"])
        #expect(qa["result"].string == "correct" && qa["mode"].string == "quiz")
        #expect(d.cli(["listener"])["quiz"]["answered"].number == 1)
        // the note names the configured stop key, not a stale one
        #expect(t["note"].string?.contains("⌘'") == true)
        // not enough data yet: apply changes nothing
        #expect(d.cli(["listener", "apply"])["applied"] == .object([:]))
        // a training sweep never echoes its fault, and refuses mismatched specs
        #expect(
            d.error(
                "tone.sweep",
                [
                    "from_hz": .number(1000), "to_hz": .number(2000),
                    "trial": .object(["kind": .string("peak")]),
                ]) == "usage")
        #expect(
            d.error(
                "tone.sweep",
                [
                    "from_hz": .number(1000), "to_hz": .number(2000),
                    "inject": .object(["fc_hz": .number(5000), "gain_db": .number(9)]),
                ]) == "usage")
    }

    @Test func auditionRunsAndAutoStops() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        // locate burst with --wait: 0.5 s, then silence
        let w = try d.client.call(
            "tone.audition",
            ["at_hz": .number(3000), "signal": .string("sine"), "burst_seconds": .number(0.5), "wait": .bool(true)],
            timeout: 30)
        #expect(w["status"].string == "completed")
        // OFF-vs-ON with a candidate band; marks are sweep-only
        let a = try d.call(
            "tone.audition",
            [
                "band": .object(["fc_hz": .number(5600), "gain_db": .number(-3), "q": .number(4)]),
                "vs": .object(["gain_db": .number(-6)]), "order": .string("abab"),
            ])
        #expect(a["status"].string == "running" && a["has_vs"].bool == true)
        #expect(a["duration_s"].number == 4 * 2.5 + 3 * 0.4)
        #expect(eventually { (try? d.call("tone.status"))?["current_hz"].number != nil })
        // a new tone replaces the running one cleanly
        let b = try d.call("tone.audition", ["at_hz": .number(2000), "channel": .string("alt-lr")])
        #expect(b["run_id"] != a["run_id"])
        #expect(try d.call("tone.stop")["stopped_at"] == .null)  // stop points are sweep-only
        // invalid requests
        #expect(d.error("tone.audition", ["vs": .object(["gain_db": .number(-6)])]) == "usage")
        #expect(d.error("tone.audition", ["at_hz": .number(3000), "order": .string("aab")]) == "usage")
        // Nyquist
        #expect(d.error("tone.sweep", ["from_hz": .number(8000), "to_hz": .number(23000)]) == "invalid_tone")
        try d.fastSweeps(0.02)
        // ~500 s > 300 s cap
        #expect(d.error("tone.sweep", ["from_hz": .number(20), "to_hz": .number(20000)]) == "invalid_tone")
    }

    @Test func holdSilenceKeepsIOUntilStop() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let r = try d.client.call(
            "tone.audition",
            ["at_hz": .number(1000), "hold_silence": .bool(true), "burst_seconds": .number(0.5), "wait": .bool(true)],
            timeout: 30)
        #expect(r["status"].string == "completed")
        let s = try d.status()
        #expect(s["tone"]["hold_silence"].bool == true && s["io"]["running"].bool == true)
        let stop = try d.call("tone.stop")
        #expect(stop["released_hold"].bool == true)
        #expect(eventually { (try? d.status())?["io"]["running"].bool == false })
    }

    @Test func malformedRequestsGetStructuredErrors() throws {
        let d = try Daemon()
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(d.paths.socketURL.path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            for (i, b) in bytes.enumerated() { p[i] = b }; p[bytes.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(rc == 0)
        // two requests on one connection: garbage, then a valid ping
        let msg = "not json\n" + #"{"id":"7","method":"ping","params":{}}"# + "\n"
        _ = msg.withCString { write(fd, $0, strlen($0)) }
        var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
        while data.filter({ $0 == 0x0A }).count < 2 {
            let n = read(fd, &buf, buf.count); if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
        }
        let lines = data.split(separator: 0x0A).map { try? JSONDecoder().decode(IPCResponse.self, from: Data($0)) }
        #expect(lines.count == 2)
        #expect(lines.first??.error?.code == "bad_request")
        #expect(lines.first??.id == nil)  // no id to echo: omitted, not ""
        #expect(lines.last??.ok == true && lines.last??.id == "7")
        #expect(d.error("frobnicate") == "unknown_method")
    }

    @Test func secondInstanceRefusesLiveSocket() throws {
        let d = try Daemon()
        let p = Process()
        p.executableURL = try Bin.earqd()
        p.arguments = ["--headless", "--simulate"]
        p.environment = ProcessInfo.processInfo.environment.merging(["EARQ_SUPPORT_DIR": d.dir.path]) { $1 }
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 3)
        #expect((try? d.call("ping")) != nil)
    }

    @Test func cliTalksToDaemon() throws {
        let d = try Daemon()
        try d.profile("arya")
        #expect(d.cli(["config", "output.device", "sim-dac"])["saved"].bool == true)
        #expect(d.cli(["slots", "--a", "arya"])["slots"]["a"].string == "arya")
        #expect(d.cli(["use", "a"])["effective_state"].string == "a")
        #expect(d.cli(["status"])["effective_state"].string == "a")
        #expect(d.cli(["tone", "sweep", "--from", "1k", "--to", "2k"], exit: 1)["error"].string == "not_armed")
        let apply = d.cli(["profile", "apply", "arya", #"{"bands":[{"type":"peak","fc_hz":200,"gain_db":-2,"q":1}]}"#])
        #expect(apply["saved"].bool == true && apply["active"].bool == true)
        let doc = d.cli(["doctor"])
        let checks = Dictionary(
            uniqueKeysWithValues: doc["checks"].array.compactMap { c in
                c["check"].string.map { ($0, c["status"].string ?? "") }
            })
        #expect(checks["daemon"] == "ok")
        #expect(checks["output_device"] == "ok")
        #expect(checks["input_source"] == "ok")
        #expect(checks["smappservice"] != nil && checks["tcc"] != nil)
        #expect(d.cli(["use", "detach"])["desired_state"].string == "detached")
    }

    @Test func headphonesRememberPerHeadphoneABSlots() throws {
        let d = try Daemon()
        try d.profile("arya/main")
        try d.profile("arya/warm")
        try d.profile("ar5000/main")
        try d.profile("ar5000/autoeq")

        #expect(d.cli(["config", "output.device", "sim-dac"])["saved"].bool == true)

        // Select arya and assign A=main, B=warm
        let h1 = d.cli(["headphone", "arya"])
        #expect(h1["headphone"].string == "arya")
        #expect(d.cli(["slots", "--a", "main", "--b", "warm"])["slots"]["a"].string == "arya/main")
        #expect(d.cli(["use", "a"])["effective_state"].string == "a")

        // Switch to ar5000 -> auto-selects ar5000 profiles without clobbering arya
        let h2 = d.cli(["headphone", "ar5000"])
        #expect(h2["headphone"].string == "ar5000")
        #expect(d.cli(["slots", "--a", "main", "--b", "autoeq"])["slots"]["b"].string == "ar5000/autoeq")

        // Switch back to arya -> restores arya/main and arya/warm!
        let h3 = d.cli(["headphone", "arya"])
        #expect(h3["slots"]["a"].string == "arya/main")
        #expect(h3["slots"]["b"].string == "arya/warm")
        #expect(d.cli(["status"])["headphone"].string == "arya")
    }
}

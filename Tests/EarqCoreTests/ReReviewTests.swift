import Foundation
import Testing

@testable import EarqCore

// Regression tests for the second-round review findings (CLI and domain logic).

private func listenerURL(_ dir: URL) -> URL { EarqPaths(supportDir: dir).listenerURL }

/// Splits a recommended `earq ...` command into CLI arguments (no quoting in these commands).
private func argv(_ command: String) -> [String] {
    let words = command.split(separator: " ").map(String.init)
    #expect(words.first == "earq")
    return Array(words.dropFirst())
}

// MARK: N1. catch trials are placed exactly like fault trials

@Test(arguments: [false, true]) func catchAndFaultSweepsMatch(hits: Bool) throws {
    let phaseQ = hits ? 4.0 : 2.0
    let history = quizDone() + (0..<4).map { hunt(.pinkOct, q: hits && $0 == 3 ? 4 : 2, hit: hits, id: $0) }
    let rec = Recorder()
    try rec.setUp([:])
    let listener = ListenerStore(url: listenerURL(rec.dir))
    try listener.update { $0.trials = history }
    let next = cli(["train", "next"], rec.dir)
    #expect(next.obj["kind"] as? String == "none" && next.obj["q"] as? Double == phaseQ, "\(next.raw)")
    let catchArgs = argv(try #require(next.obj["command"] as? String))
    #expect(catchArgs.contains("--q"), "catch command must forward --q: \(catchArgs)")
    let c = cli(catchArgs, rec.dir)
    try #require(c.exit == 0, "\(c.raw)")
    var catchSweep = try #require(rec.last("tone.sweep"))
    let duration = try #require(c.obj["duration_s"] as? Double)
    #expect(catchSweep["inject"] == nil)
    catchSweep["trial"] = nil

    // The fault trial recommended in the same phase and direction. Changing its position must not
    // change any playback parameter other than the injected band.
    let sameDirHistory = quizDone() + (0..<6).map { hunt(.pinkOct, q: hits && $0 == 5 ? 4 : 2, hit: hits, id: $0) }
    try listener.update { $0.trials = sameDirHistory }
    let sameDir = cli(["train", "next"], rec.dir)
    #expect(sameDir.obj["kind"] as? String != "none" && sameDir.obj["q"] as? Double == phaseQ, "\(sameDir.raw)")
    #expect(sameDir.obj["direction"] as? String == next.obj["direction"] as? String)
    let faultArgs = argv(try #require(sameDir.obj["command"] as? String))
    for extra in (0..<6).map({ ["--seed", "\($0)"] }) + [["--fc", "1"], ["--fc", "20k"]] {
        let f = cli(faultArgs + extra, rec.dir)
        try #require(f.exit == 0, "\(f.raw)")
        var faultSweep = try #require(rec.last("tone.sweep"))
        #expect(faultSweep.removeValue(forKey: "inject") != nil)
        faultSweep["trial"] = nil
        #expect(faultSweep == catchSweep, "phase Q \(phaseQ) \(extra)")
        #expect(f.obj["sweep"] as? [String: Double] == c.obj["sweep"] as? [String: Double])
        #expect(f.obj["duration_s"] as? Double == duration)
    }
}

@Test func downwardTrainingGradingPlacementAndAlternation() throws {
    let fault = Fault.band(fcHz: 2000, gainDb: 9, q: 4)
    // Downward sweep 4000 -> 1000 Hz at 0.25 oct/s (sine: onset = fc * 2^spread)
    let sineOnset = 2000.0 * pow(2, Trial.spreadOctaves(signal: .sine, q: 4))
    #expect(Trial.grade(fault: fault, fromHz: 4000, toHz: 1000, ops: 0.25, stopHz: 3600).outcome == .tooEarly)
    #expect(Trial.grade(fault: fault, fromHz: 4000, toHz: 1000, ops: 0.25, stopHz: 2200).outcome == .tooEarly)
    let hit = Trial.grade(fault: fault, fromHz: 4000, toHz: 1000, ops: 0.25, stopHz: 1700)
    #expect(hit.outcome == .hit && hit.detected)
    #expect(abs((hit.reactionMs ?? 0) - log2(sineOnset / 1700.0) / 0.25 * 1000) < 1e-6)
    #expect(Trial.grade(fault: fault, fromHz: 4000, toHz: 1000, ops: 0.25, stopHz: 1050).outcome == .tooLate)
    #expect(Trial.grade(fault: fault, fromHz: 4000, toHz: 1000, ops: 0.25, stopHz: nil).outcome == .miss)
    #expect(Trial.grade(fault: .none, fromHz: 4000, toHz: 1000, ops: 0.25, stopHz: 2000).outcome == .falseAlarm)

    // Trial.onsetHz uses the upper edge on a downward sweep and regraded() preserves downward grading.
    let trial = Trial(
        runId: "run-1", date: "2026-01-01T00:00:00Z", headphone: nil, profile: nil, signal: .pinkThird, pulse: false,
        ops: 0.25, fault: fault, fromHz: 4000, toHz: 1000, detected: false, stopHz: 1700, reactionMs: nil)
    #expect(trial.isDownward)
    #expect((trial.onsetHz ?? 0) > 2000)
    #expect(trial.regraded().outcome == .hit)

    // Placement flips lead (4 s) to the high end and tail (3 s) to the low end.
    let p = try #require(
        TrainingTiming.placement(fromHz: 800, toHz: 4000, signal: .sine, q: 4, ops: 0.12, downward: true))
    #expect(p.fromHz > p.toHz)
    let spread = Trial.spreadOctaves(signal: .sine, q: 4)
    #expect(log2(p.fromHz / (p.fcRange.upperBound * pow(2, spread))) / 0.12 >= TrainingTiming.leadSeconds - 1e-9)
    #expect(log2((p.fcRange.lowerBound / pow(2, spread)) / p.toHz) / 0.12 >= TrainingTiming.tailSeconds - 1e-9)

    // ListenerStats.summarize measures downward localization error in the sweep's direction of travel.
    let downHits = (0..<3).map { i in
        Trial(
            runId: "down-\(i)", date: "2026-01-01T00:00:00Z", headphone: nil, profile: nil, signal: .sine, pulse: false,
            ops: 0.25, fault: fault, fromHz: 4000, toHz: 1000, detected: true, stopHz: sineOnset / pow(2, 0.25 * 1.0),
            reactionMs: 1000)
    }
    let summary = ListenerStats.summarize(ListenerProfile(trials: downHits))
    let sineStim = try #require(summary.stimuli.first)
    #expect((sineStim.meanErrorOct ?? 1) < 1e-6)

    // ListenerStats.next alternates up and down hunt sweeps.
    let stimuli: [(signal: Signal, pulse: Bool)] = [(.pinkThird, false)]
    let n0 = ListenerStats.next(ListenerProfile(trials: quizDone()), stimuli: stimuli, ops: 0.12)
    let n1 = ListenerStats.next(
        ListenerProfile(trials: quizDone() + [hunt(.pinkThird, q: 2, hit: true, id: 0)]), stimuli: stimuli, ops: 0.12)
    #expect(n0.mode == .hunt && n0.direction == .up)
    #expect(n1.mode == .hunt && n1.direction == .down)
}

@Test func catchTrialPlacementMatchesAFaultTrialWithTheSameParameters() throws {
    let rec = Recorder()
    try rec.setUp([:])
    for extra in [[], ["--q", "2"], ["--q", "1", "--signal", "sine"], ["--speed", "0.06", "--window", "1"]] {
        try #require(cli(["train", "trial", "--kind", "none"] + extra, rec.dir).exit == 0)
        var none = try #require(rec.last("tone.sweep"))
        try #require(cli(["train", "trial", "--kind", "peak", "--seed", "3"] + extra, rec.dir).exit == 0)
        var peak = try #require(rec.last("tone.sweep"))
        for k in ["inject", "trial"] { none[k] = nil; peak[k] = nil }
        #expect(none == peak, "\(extra)")
    }
}

// MARK: N2. train next emits the profile's store name

@Test func trainNextUsesTheStoreNameOfACopiedProfile() throws {
    let rec = Recorder()
    try rec.setUp(["headphone": "h"])
    let profiles = rec.dir.appendingPathComponent("profiles/h")
    try FileManager.default.copyItem(
        at: profiles.appendingPathComponent("main.json"), to: profiles.appendingPathComponent("copy.json"))
    for name in ["h/copy", "copy"] {
        let n = cli(["train", "next", name], rec.dir)
        #expect(n.obj["profile"] as? String == "h/copy", "\(n.raw)")
        let cmd = try #require(n.obj["command"] as? String)
        #expect(cmd.hasPrefix("earq train quiz h/copy "), "\(cmd)")
    }
    // the file body still says "h/main"; delete that file and the recommended command still works
    try FileManager.default.removeItem(at: profiles.appendingPathComponent("main.json"))
    let cmd = try #require(cli(["train", "next", "copy"], rec.dir).obj["command"] as? String)
    let r = cli(argv(cmd), rec.dir)
    #expect(r.exit == 0, "\(r.raw)")
    #expect(cli(["train", "windows", "copy"], rec.dir).obj["profile"] as? String == "h/copy")
}

// MARK: N3. lead/tail padding never sweeps through corrections or the excluded regions

private func sweepRange(_ rec: Recorder) -> (Double, Double)? {
    guard let p = rec.last("tone.sweep"), let f = num(p["from_hz"]), let t = num(p["to_hz"]) else { return nil }
    return (f, t)
}

@Test func paddingAvoidsAKnownCorrectionOutsideTheWindow() throws {
    let rec = Recorder()
    try rec.setUp([:])
    // review repro: a -9 dB Q 40 correction at 3350 Hz, window 1, pink-oct at Q 2
    let edge = #"{"bands":[{"type":"peak","fc_hz":3350,"gain_db":-9,"q":40}]}"#
    _ = try ProfileStore(dir: rec.dir.appendingPathComponent("profiles")).apply(name: "edge", json: Data(edge.utf8))
    let ws = AutoEq.trainingWindows(try ProfileStore(dir: rec.dir.appendingPathComponent("profiles")).load("edge"))
    #expect(ws.count == 2 && ws[1].fromHz > 3350)
    let before = rec.calls.value.count
    let r = cli(["train", "trial", "edge", "--window", "1", "--signal", "pink-oct", "--q", "2", "--fc", "1"], rec.dir)
    #expect(r.exit == 2 && r.obj["error"] as? String == "usage" && rec.calls.value.count == before, "\(r.raw)")
    // without --window, a placement that fits is chosen instead of failing
    let auto = cli(["train", "trial", "edge", "--signal", "pink-oct", "--q", "2", "--seed", "1"], rec.dir)
    #expect(auto.exit == 0, "\(auto.raw)")
    let (from, to) = try #require(sweepRange(rec))
    #expect(to < 3350 / pow(2, 0.25) || from > 3350 * pow(2, 0.25), "swept \(from)-\(to)")
}

@Test func acceptedSweepsStayOutOfTheExcludedRegions() throws {
    let rec = Recorder()
    try rec.setUp([:])
    var accepted = 0
    for signal in ["pink-oct", "pink-third", "sine"] {
        for q in ["0.5", "2", "4", "20"] {
            for speed in ["0.06", "0.12", "0.3"] {
                for window in [nil, "0", "1"] {
                    let args =
                        ["train", "trial", "--signal", signal, "--q", q, "--speed", speed, "--seed", "2"]
                        + (window.map { ["--window", $0] } ?? [])
                    let r = cli(args, rec.dir)
                    guard r.exit == 0 else {
                        #expect(r.exit == 2 && r.obj["error"] as? String == "usage", "\(args): \(r.raw)")
                        continue
                    }
                    accepted += 1
                    let (from, to) = try #require(sweepRange(rec))
                    let ratio = try #require(Signal(rawValue: signal)).edgeRatio
                    let lo = from / ratio, hi = to * ratio
                    #expect(hi <= 2500 * (1 + 1e-12) || lo >= 3500 * (1 - 1e-12), "\(args): \(lo)-\(hi)")
                    #expect(lo >= 20 && hi <= 20_000, "\(args): \(lo)-\(hi)")
                    let s = try #require(r.obj["sweep"] as? [String: Double])
                    #expect(s["from_hz"] == from && s["to_hz"] == to)
                }
            }
        }
    }
    #expect(accepted > 50)
}

// MARK: N4. flatness is scored per ear

@Test func oppositePerEarCorrectionsDoNotCancel() throws {
    // review repro: left -9 dB retained band and a right +9 dB hint at 820 Hz, Q 20
    let p = Profile(
        name: "h/main", bands: [Band(id: "b1", type: .peak, fcHz: 820, gainDb: -9, q: 20, channel: .left)],
        hints: [Band(id: "b2", type: .peak, fcHz: 820, gainDb: 9, q: 20, channel: .right)])
    let ws = AutoEq.trainingWindows(p)
    #expect(!ws.isEmpty)
    for w in ws {
        #expect(!(w.fromHz < 820 && w.toHz > 820), "window \(w.fromHz)-\(w.toHz) covers 820 Hz")
    }
    // a one-ear correction alone counts for that ear; a both-ears correction counts for each
    for ch in [BandChannel.left, .right, .both] {
        let one = Profile(
            name: "h/main", bands: [Band(id: "b1", type: .peak, fcHz: 820, gainDb: -9, q: 20, channel: ch)])
        let w1 = AutoEq.trainingWindows(one)
        #expect(w1.map(\.centerHz) == ws.map(\.centerHz), "\(ch)")
        #expect(w1.allSatisfy { $0.maxDeviationDb <= 1.5 })
    }
    // the score is the worse ear's deviation, not the sum's
    let mild = Profile(
        name: "h/main", bands: [Band(id: "b1", type: .peak, fcHz: 1300, gainDb: -1.2, q: 2, channel: .left)],
        hints: [Band(id: "b2", type: .peak, fcHz: 1300, gainDb: 1.2, q: 2, channel: .right)])
    let near = try #require(AutoEq.trainingWindows(mild).first { $0.fromHz < 1300 && $0.toHz > 1300 })
    #expect(near.maxDeviationDb > 0.1)
}

// MARK: N3 (tests/docs). train next commands block until the trial ends

@Test func trainNextCommandsWaitAndTrainingCommandsForwardWait() throws {
    let rec = Recorder()
    try rec.setUp([:])
    // quiz phase
    let q = try #require(cli(["train", "next"], rec.dir).obj["command"] as? String)
    #expect(q.hasPrefix("earq train quiz ") && q.hasSuffix(" --wait"), "\(q)")
    #expect(cli(argv(q), rec.dir).exit == 0)
    #expect(rec.last("tone.audition")?["wait"] == .bool(true))
    // hunt phase
    try ListenerStore(url: listenerURL(rec.dir)).update { $0.trials = quizDone() }
    let h = try #require(cli(["train", "next"], rec.dir).obj["command"] as? String)
    #expect(h.hasPrefix("earq train trial ") && h.hasSuffix(" --wait"), "\(h)")
    #expect(cli(argv(h), rec.dir).exit == 0)
    #expect(rec.last("tone.sweep")?["wait"] == .bool(true))
    for path in [["train", "trial"], ["train", "quiz"]] {
        #expect(Commands.spec(path)?.flagNames.contains("wait") == true)
    }
}

// MARK: help residual

@Test func helpWithAnUnknownOptionIsAUsageErrorEvenWithHelp() {
    let dir = tmpDir()
    for args in [["help", "--bogus", "--help"], ["help", "--bogus", "-h"], ["help", "--bogus"]] {
        let r = cli(args, dir)
        #expect(r.exit == 2 && r.obj["error"] as? String == "usage", "\(args): \(r.raw)")
    }
    #expect(cli(["help", "--help"], dir).obj["command"] as? String == "help")
    #expect(cli(["tone", "sweep", "--help"], dir).obj["command"] as? String == "tone sweep")
}

// MARK: F7. every tone option reaches the daemon

@Test func toneSweepForwardsEveryOption() throws {
    let rec = Recorder()
    try rec.setUp([:])
    let r = cli(
        [
            "tone", "sweep", "--from", "1k", "--to", "4.5k", "--on", "a", "--signal", "warble", "--channel", "right",
            "--level", "-50", "--loops", "3", "--pulse", "--hold-silence", "--wait",
        ], rec.dir)
    #expect(r.exit == 0, "\(r.raw)")
    #expect(
        rec.last("tone.sweep")
            == [
                "from_hz": .number(1000), "to_hz": .number(4500), "on": .string("a"), "signal": .string("warble"),
                "channel": .string("right"), "level_dbfs": .number(-50), "loops": .number(3), "pulse": .bool(true),
                "hold_silence": .bool(true), "wait": .bool(true),
            ])
}

@Test func toneAuditionForwardsEveryOption() throws {
    let rec = Recorder()
    try rec.setUp([:])
    let band = #"{"type":"peak","fc_hz":5000,"gain_db":-3,"q":4}"#
    let vs = #"{"type":"peak","fc_hz":5000,"gain_db":-5,"q":7}"#
    let r = cli(
        [
            "tone", "audition", "--at", "5k", "--band", band, "--vs", vs, "--order", "abab", "--on", "b",
            "--signal", "pink-third", "--channel", "alt-lr", "--width", "0.25", "--burst", "4", "--level", "-48",
            "--pulse", "--hold-silence", "--wait",
        ], rec.dir)
    #expect(r.exit == 0, "\(r.raw)")
    func obj(_ s: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(s.utf8)) }
    #expect(
        rec.last("tone.audition")
            == [
                "at_hz": .number(5000), "band": try obj(band), "vs": try obj(vs), "order": .string("abab"),
                "on": .string("b"), "signal": .string("pink-third"), "channel": .string("alt-lr"),
                "width_octaves": .number(0.25), "burst_seconds": .number(4), "level_dbfs": .number(-48),
                "pulse": .bool(true), "hold_silence": .bool(true), "wait": .bool(true),
            ])
}

@Test func listenerApplySendsEveryRecommendation() throws {
    let rec = Recorder()
    try rec.setUp([:])
    // three precise sine hits at 0.06 oct/s, stopped 0.7 s after the onset
    let trials = (0..<3).map { i -> Trial in
        let onset = 2000 / pow(2, Trial.spreadOctaves(signal: .sine, q: 8))
        return Trial(
            runId: "s\(i)", date: "", headphone: nil, profile: nil, signal: .sine, pulse: true, ops: 0.06,
            fault: .band(fcHz: 2000, gainDb: 9, q: 8), fromHz: 1000, toHz: 4000, detected: true,
            stopHz: onset * pow(2, 0.06 * 0.7), reactionMs: nil)
    }
    try ListenerStore(url: listenerURL(rec.dir)).update { $0.trials = trials }
    let r = cli(["listener", "apply"], rec.dir)
    #expect(r.exit == 0, "\(r.raw)")
    let sent = Dictionary(
        rec.calls.value.filter { $0.method == "config" }.compactMap { c -> (String, JSONValue)? in
            guard case .string(let k)? = c.params["key"], let v = c.params["value"] else { return nil }
            return (k, v)
        }, uniquingKeysWith: { $1 })
    #expect(
        sent == [
            "sweep.reaction_ms": .number(700), "sweep.signal": .string("sine"), "sweep.pulse": .bool(true),
            "sweep.octaves_per_second": .number(0.06),
        ])
    #expect((r.obj["applied"] as? [String: Any])?.count == 4)
}

@Test func headphoneNoneClearsWithNull() throws {
    let rec = Recorder()
    try rec.setUp([:])
    #expect(cli(["headphone", "none"], rec.dir).exit == 0)
    #expect(rec.last("headphone") == ["name": .null])
    #expect(cli(["headphone", "hd600"], rec.dir).exit == 0)
    #expect(rec.last("headphone") == ["name": .string("hd600")])
}

@Test func menubarTitleNamesTheHeadphone() {
    // short name = the part after the last "-"; A is the default and is not shown
    #expect(MenubarTitle.text(state: .a, headphone: "aune-ar5000", toneRunning: false) == "ar5000")
    #expect(MenubarTitle.text(state: .b, headphone: "hifiman-arya-organic", toneRunning: false) == "organic · B")
    #expect(MenubarTitle.text(state: .off, headphone: "hd600", toneRunning: true) == "hd600 · Off ♪")
    #expect(MenubarTitle.text(state: .detached, headphone: "hd600", toneRunning: false) == "hd600 · –")
    #expect(MenubarTitle.text(state: .a, headphone: nil, toneRunning: false) == "")
    #expect(MenubarTitle.text(state: .b, headphone: nil, toneRunning: false) == "B")
    #expect(
        MenubarTitle.text(state: .a, headphone: "x-averyveryverylongmodelname", toneRunning: false)
            == "averyveryverylo…")
}

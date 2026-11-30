import Foundation
import Testing

@testable import EarqCore

// Regression tests for the 2026-11 review findings (CLI and domain logic).

/// A support dir with a flat `h/main` profile in slot A, so training commands get past profile lookup.
private func trainingSupport(_ cfg: [String: Any] = [:]) throws -> URL {
    let dir = tmpDir()
    var c = cfg
    c["slots"] = ["a": "h/main"]
    try JSONSerialization.data(withJSONObject: c).write(to: dir.appendingPathComponent("config.json"))
    _ = try ProfileStore(dir: dir.appendingPathComponent("profiles")).apply(
        name: "h/main", json: Data(#"{"bands":[]}"#.utf8))
    return dir
}

// MARK: 1. integer options are checked before conversion

@Test func integerOptionsAreCheckedNotTrapped() throws {
    let dir = try trainingSupport()
    for args in [
        ["profile", "hints", "h/main", "--max", "1e30"],
        ["profile", "hints", "h/main", "--max", "-1e30"],
        ["profile", "hints", "h/main", "--max", "2.5"],
        ["profile", "hints", "h/main", "--max", "0"],
        ["train", "trial", "--window", "1e30"],
        ["train", "trial", "--window", "-1e30"],
        ["train", "trial", "--window", "0.5"],
        ["train", "trial", "--seed", "1e30"],
        ["train", "trial", "--seed", "1.5"],
        ["tone", "sweep", "--from", "1k", "--to", "2k", "--loops", "1e30"],
        ["tone", "sweep", "--from", "1k", "--to", "2k", "--loops", "1.9"],
        ["tone", "sweep", "--from", "1k", "--to", "2k", "--loops", "9"],
    ] {
        let r = cli(args, dir)
        #expect(r.exit == 2 && r.obj["error"] as? String == "usage", "\(args): \(r.raw)")
    }
    // valid integers still parse (and reach the daemon, which is not running here)
    #expect(cli(["profile", "hints", "h/main", "--max", "2"], dir).exit == 0)
    #expect(
        cli(["train", "trial", "--window", "1", "--seed", "7", "--speed", "0.06"], dir).obj["error"] as? String
            == "daemon_not_running")
    #expect(
        cli(["tone", "sweep", "--from", "1k", "--to", "2k", "--loops", "8"], dir).obj["error"] as? String
            == "daemon_not_running")
}

@Test func argsIntRejectsNonIntegers() throws {
    let a = try Args(
        ["--n", "3", "--big", "1e300", "--frac", "1.5", "--nan", "nan"], opts: ["n", "big", "frac", "nan"])
    #expect(try a.int("n", range: 1...8) == 3)
    #expect(try a.int("missing", range: 1...8) == nil)
    for k in ["big", "frac", "nan"] {
        #expect(throws: EarqError.self) { try a.int(k, range: Int.min...Int.max) }
    }
    #expect(throws: EarqError.self) { try a.int("n", range: 4...8) }
}

// MARK: 2. hunt progression (stimulus rotation, catch trials, Q, peak/dip mixing)

private let huntStimuli: [(signal: Signal, pulse: Bool)] =
    [(.pinkOct, false), (.pinkThird, false), (.warble, false), (.pinkThird, true)]

/// Six correct quiz rounds at 8/8/5 dB for both kinds: the quiz phase is done.
func quizDone() -> [Trial] {
    [8.0, 8.0, 5.0].enumerated().flatMap { i, g in
        [FaultKind.peak, .dip].map { k in
            Trial(
                runId: "q\(i)\(k)", date: "", headphone: nil, profile: nil, signal: .pinkOct, pulse: false, ops: 0,
                fault: .band(fcHz: 1260, gainDb: k == .dip ? -g : g, q: 2), fromHz: 1260, toHz: 1260,
                detected: false, stopHz: nil, reactionMs: nil, answer: k, mode: .quiz)
        }
    }
}

/// A blind sweep from 1 kHz with a fault at 2 kHz, stopped 0.7 s after its audible onset (hit) or never.
func hunt(
    _ signal: Signal, pulse: Bool = false, kind: FaultKind = .peak, gain: Double = 12, q: Double = 2,
    hit: Bool, id: Int
) -> Trial {
    let fault: Fault = kind == .none ? .none : .band(fcHz: 2000, gainDb: kind == .dip ? -gain : gain, q: q)
    let onset = 2000 / pow(2, Trial.spreadOctaves(signal: signal, q: q))
    return Trial(
        runId: "h\(id)", date: "", headphone: nil, profile: nil, signal: signal, pulse: pulse, ops: 0.12,
        fault: fault, fromHz: 1000, toHz: 4000, detected: hit,
        stopHz: hit && kind != .none ? onset * pow(2, 0.084) : nil,
        reactionMs: nil)
}

@Test func stimulusKeyIsSharedByTrialsAndTheCurriculum() {
    #expect(Trial.stimulusKey(signal: .pinkOct, pulse: false, ops: 0.12) == "pink-oct@0.12")
    #expect(Trial.stimulusKey(signal: .pinkThird, pulse: true, ops: 0.06) == "pink-third+pulse@0.06")
    #expect(hunt(.pinkOct, hit: true, id: 0).stimulus == "pink-oct@0.12")
}

@Test func huntRotatesStimuliCatchesTightensQAndMixesKinds() {
    var p = ListenerProfile(trials: quizDone())
    var id = 0
    func add(_ t: Trial) { p.trials.append(t); id += 1 }
    func next() -> ListenerStats.Next { ListenerStats.next(p, stimuli: huntStimuli, ops: 0.12) }

    // first hunt: wide Q 2 peak in pink-oct
    var n = next()
    #expect(n.mode == .hunt && n.kind == .peak && n.q == 2 && n.signal == .pinkOct && !n.pulse)
    // one hit is not a threshold yet: still Q 2, still peaks only
    add(hunt(.pinkOct, hit: true, id: id))
    n = next()
    #expect(n.q == 2 && n.kind == .peak && n.signal == .pinkOct)
    add(hunt(.pinkOct, hit: true, id: id))
    add(hunt(.pinkOct, hit: true, id: id))
    // three pink-oct trials: rotate to the next stimulus; the 12 dB peak threshold now tightens Q to 4
    n = next()
    #expect(n.signal == .pinkThird && !n.pulse && n.q == 4)
    #expect(ListenerStats.summarize(p).thresholdDb[.peak] == 12)
    // the 5th hunt trial (index 4) is a catch trial
    add(hunt(.pinkThird, q: 4, hit: true, id: id))
    n = next()
    #expect(n.kind == .none && n.gainDb == 0 && n.signal == .pinkThird)
    add(hunt(.pinkThird, kind: .none, hit: false, id: id))
    n = next()
    #expect(n.kind != .none && n.signal == .pinkThird)
    add(hunt(.pinkThird, q: 4, hit: true, id: id))
    add(hunt(.pinkThird, q: 4, hit: false, id: id))
    #expect(next().signal == .warble)
    for _ in 0..<3 { add(hunt(.warble, q: 4, hit: false, id: id)) }
    n = next()
    #expect(n.signal == .pinkThird && n.pulse)
    for _ in 0..<3 { add(hunt(.pinkThird, pulse: true, q: 4, hit: true, id: id)) }
    // every stimulus has 3 trials: fall back to the best one (pink-third+pulse, 3 of 3)
    #expect(ListenerStats.summarize(p).best?.key == "pink-third+pulse@0.12")
    n = next()
    #expect(n.signal == .pinkThird && n.pulse)

    // with a peak threshold, the kind mixes peaks and dips over the following trials
    var kinds = Set<FaultKind>()
    for _ in 0..<12 {
        let k = next().kind
        kinds.insert(k)
        add(hunt(.pinkThird, kind: k, q: 4, hit: true, id: id))
    }
    #expect(kinds.isSuperset(of: [.peak, .dip, .none]))
}

@Test func huntStaysOnPeaksUntilAThresholdOrSixPeaks() {
    var p = ListenerProfile(trials: quizDone())
    for i in 0..<3 { p.trials.append(hunt(.pinkOct, hit: false, id: i)) }  // three misses at 12 dB: no threshold
    var kinds: [FaultKind] = []
    for i in 3..<7 {  // trial index 4 is the catch trial; peaks stay below six
        let n = ListenerStats.next(p, stimuli: huntStimuli, ops: 0.12)
        kinds.append(n.kind)
        #expect(n.q == 2)
        p.trials.append(hunt(n.signal, pulse: n.pulse, kind: n.kind, hit: false, id: i))
    }
    #expect(kinds == [.peak, .none, .peak, .peak])
}

// MARK: 3. blind trials always use a signal with a frequency

/// A mock daemon that records every request and answers tone requests with a run id.
final class Recorder {
    let calls = Locked<[IPCRequest]>([])
    lazy var mock = MockDaemon { [calls] req in
        calls.mutate { $0.append(req) }
        var result: [String: JSONValue] = ["run_id": .string("run-1"), "status": .string("running")]
        if let from = num(req.params["from_hz"]), let to = num(req.params["to_hz"]),
            let ops = num(req.params["octaves_per_second"])
        {
            result["duration_s"] = .number(abs(log2(to / from)) / ops)
        }
        return .success(id: req.id, .object(result))
    }
    var dir: URL { mock.dir }
    func last(_ method: String) -> [String: JSONValue]? { calls.value.last { $0.method == method }?.params }
    func setUp(_ cfg: [String: Any]) throws {
        var c = cfg
        c["slots"] = ["a": "h/main"]
        try JSONSerialization.data(withJSONObject: c).write(to: dir.appendingPathComponent("config.json"))
        _ = try ProfileStore(dir: dir.appendingPathComponent("profiles")).apply(
            name: "h/main", json: Data(#"{"bands":[]}"#.utf8))
    }
}

@Test func trainTrialNeverDefaultsToBroadbandPink() throws {
    let rec = Recorder()
    try rec.setUp(["sweep": ["signal": "pink"]])
    let r = cli(["train", "trial", "--kind", "none"], rec.dir)
    #expect(r.exit == 0, "\(r.raw)")
    #expect(rec.last("tone.sweep")?["signal"] == .string("pink-third"))
    #expect(r.obj["signal"] as? String == "pink-third")
    // a frequency-bearing configured signal is still the default
    try rec.setUp(["sweep": ["signal": "warble"]])
    _ = cli(["train", "trial", "--kind", "none"], rec.dir)
    #expect(rec.last("tone.sweep")?["signal"] == .string("warble"))
}

// MARK: 4. fault placement uses the grader's audible onset

func num(_ v: JSONValue?) -> Double? { if case .number(let d)? = v { return d } else { return nil } }

@Test func faultPlacementKeepsTheModelledOnsetAfterTheLead() throws {
    let rec = Recorder()
    try rec.setUp([:])
    let cases: [[String]] =
        [
            ["--signal", "pink-oct", "--q", "2", "--fc", "1"],  // review repro: clamped to the lowest position
            ["--signal", "pink-oct", "--q", "2", "--fc", "20k"],  // and the highest
            ["--signal", "sine", "--q", "1", "--fc", "1", "--speed", "0.04"],
            ["--signal", "pink-third", "--q", "4", "--fc", "1", "--speed", "0.06"],
            ["--signal", "sine", "--q", "20", "--fc", "1"],
            ["--signal", "pink-oct", "--q", "2", "--speed", "0.15", "--fc", "1"],
        ] + (0..<20).map { ["--signal", "pink-oct", "--q", "2", "--seed", "\($0)"] }
    for extra in cases {
        // Wide signals may need a lower window to keep the entire signal out of ear gain.
        let selections = extra.contains("pink-oct") ? [[]] : [["--window", "0"], ["--window", "1"]]
        for selection in selections {
            let r = cli(["train", "trial"] + selection + extra, rec.dir)
            guard r.exit == 0 else {
                Issue.record("\(extra): \(r.raw)")
                continue
            }
            let p = try #require(rec.last("tone.sweep"))
            let from = try #require(num(p["from_hz"])), to = try #require(num(p["to_hz"]))
            let ops = try #require(num(p["octaves_per_second"]))
            guard case .object(let inj)? = p["inject"], let fc = num(inj["fc_hz"]), let q = num(inj["q"]) else {
                Issue.record("no inject"); continue
            }
            let signal = try #require(Signal(rawValue: r.obj["signal"] as! String))
            let spread = Trial.spreadOctaves(signal: signal, q: q)
            let onset = fc / pow(2, spread), end = fc * pow(2, spread)
            // the modelled onset comes at least `lead` seconds into the sweep, the end leaves `tail` seconds
            #expect(log2(onset / from) / ops >= TrainingTiming.leadSeconds - 1e-9, "\(extra): onset too early")
            #expect(log2(to / end) / ops >= TrainingTiming.tailSeconds - 1e-9, "\(extra): no time to react")
            // the audible fault stays inside the flat training window
            let w = try #require(r.obj["window"] as? [String: Double])
            #expect(onset >= w["from_hz"]! * (1 - 1e-12) && end <= w["to_hz"]! * (1 + 1e-12), "\(extra)")
            // and an immediate reaction to the onset grades as a hit, not too_early
            let g = Trial.grade(
                fault: .band(fcHz: fc, gainDb: 9, q: q), fromHz: from, ops: ops,
                stopHz: onset * pow(2, ops * 0.3), signal: signal)
            #expect(g.outcome == .hit, "\(extra): \(g.outcome)")
        }
    }
}

@Test func faultPositionStaysRandomAtDefaults() throws {
    let rec = Recorder()
    try rec.setUp([:])
    var fcs = Set<Double>()
    for seed in 0..<10 {
        #expect(cli(["train", "trial", "--seed", "\(seed)"], rec.dir).exit == 0)
        if case .object(let inj)? = rec.last("tone.sweep")?["inject"], let fc = num(inj["fc_hz"]) { fcs.insert(fc) }
    }
    #expect(fcs.count == 10)
    let lo = fcs.min()!, hi = fcs.max()!
    #expect(log2(hi / lo) > 0.15)  // spread over a real range, not pinned to one spot
}

// MARK: 5. training windows see the retained measured corrections (training plays EQ off)

@Test func trainingWindowsAvoidEnabledCorrectionsKeptInTheProfile() throws {
    let flat = AutoEq.trainingWindows(Profile(name: "h/main")).map(\.centerHz)
    // review repro: full import with an enabled -6 dB Q 6 correction at 1.4 kHz, no hints
    let full = Profile(name: "h/main", bands: [Band(id: "b1", type: .peak, fcHz: 1400, gainDb: -6, q: 6)])
    let ws = AutoEq.trainingWindows(full)
    #expect(!ws.isEmpty)
    for w in ws {
        #expect(!(w.fromHz < 1400 && w.toHz > 1400), "window \(w.fromHz)-\(w.toHz) covers the 1.4 kHz feature")
    }
    // the same correction as a hint (an --up-to import) is avoided the same way
    let hinted = AutoEq.trainingWindows(Profile(name: "h/main", hints: full.bands)).map(\.centerHz)
    #expect(hinted == ws.map(\.centerHz))
    // a narrow correction nearby but outside the fault zone still shows up in the deviation score
    let near = Profile(name: "h/main", bands: [Band(id: "b1", type: .peak, fcHz: 2300, gainDb: -1.5, q: 2)])
    let scored = AutoEq.trainingWindows(near)
    #expect(scored.contains { $0.fromHz < 2300 && $0.toHz > 1000 && $0.maxDeviationDb > 0 })
    // disabled filters are not features of the headphone's correction
    var off = full
    off.bands[0].enabled = false
    #expect(AutoEq.trainingWindows(off).map(\.centerHz) == flat)
    #expect(AutoEq.trainingWindows(Profile(name: "h/main", hints: off.bands)).map(\.centerHz) == flat)
}

// MARK: 9. disabled AutoEq filters are not hints

@Test func disabledFiltersAreNotHints() throws {
    let txt = """
        Preamp: -6 dB
        Filter 1: ON LSC Fc 105 Hz Gain 5.0 dB Q 0.70
        Filter 2: OFF PK Fc 4400 Hz Gain -9 dB Q 8
        Filter 3: ON PK Fc 2000 Hz Gain -4 dB Q 4
        """
    let r = AutoEq.makeProfile(name: "x", parsed: try AutoEq.parse(txt), source: "t", upTo: 1000)
    let (hs, skipped) = AutoEq.hints(r.profile)
    #expect(hs.map(\.band.fcHz) == [2000])
    #expect(skipped.map(\.fcHz) == [4400])
    #expect(hs.allSatisfy { $0.audition.enabled })
}

// MARK: 6. the store accepts exactly what the DSP can load

private func band(fc: Double = 1000, gain: Double = 1, q: Double = 1, type: String = "peak") -> String {
    #"{"bands":[{"type":"\#(type)","fc_hz":\#(fc),"gain_db":\#(gain),"q":\#(q)}]}"#
}

@Test func storeRejectsWhatTheDSPCannotLoad() throws {
    let st = ProfileStore(dir: tmpDir())
    for bad in [
        band(q: 75), band(q: 50.5), band(q: 0.005), band(fc: 1e-10), band(gain: 61),
        #"{"tilt":{"db":100000}}"#, #"{"tilt":{"db":-121}}"#, #"{"preamp_db":200}"#,
    ] {
        do {
            _ = try st.apply(name: "p", json: Data(bad.utf8)); Issue.record("accepted \(bad)")
        } catch let e as EarqError { #expect(e.code == "invalid_profile", "\(bad): \(e)") }
    }
    for ok in [band(q: 50), band(q: 0.01), band(fc: 0.00049), #"{"tilt":{"db":120}}"#, #"{"preamp_db":-120}"#] {
        let p = try st.apply(name: "p", json: Data(ok.utf8)).profile
        #expect(ProfileStore.dspAccepts(p), "\(ok)")
        let c = ProfileStore.curve(p, at: [1000])
        #expect(c.peakBoostDb.isFinite && c.steadyStatePreampDb.isFinite && c.points[0].left.isFinite)
    }
    #expect(try st.list().count == 1)  // only the valid ones were written
}

@Test func storeLimitsMatchTheDSPValidator() throws {
    // walk each limit across its edge: normalize and earq_chain_validate must agree
    var cases: [Profile] = []
    for q in [0.0099, 0.01, 50, 50.01] {
        cases.append(Profile(name: "p", bands: [Band(id: "b1", type: .peak, fcHz: 1000, gainDb: 1, q: q)]))
    }
    for t in [119.9, 120, 120.1] { cases.append(Profile(name: "p", tilt: Tilt(db: t))) }
    for pre in [119.9, 120, 120.1] { cases.append(Profile(name: "p", preampDb: -pre)) }
    for fc in [0.00047, 0.00049, 23999.0] {
        cases.append(Profile(name: "p", bands: [Band(id: "b1", type: .lowshelf, fcHz: fc, gainDb: 1, q: 1)]))
    }
    for p in cases {
        let stored = (try? ProfileStore.normalize(p)) != nil
        #expect(stored == ProfileStore.dspAccepts(p), "\(p)")
    }
}

@Test func cliNeverPrintsEmptyObjectForUnencodableOutput() throws {
    let r = renderResult(JSONValue.object(["x": .number(.nan)]))
    #expect(r.exit == 1)
    let o = try #require(try JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
    #expect(o["error"] as? String == "internal")
    // the review repro now fails validation instead of printing {}
    let dir = tmpDir()
    let a = cli(["profile", "apply", "p", #"{"tilt":{"db":100000}}"#], dir)
    #expect(a.exit == 1 && a.obj["error"] as? String == "invalid_profile", "\(a.raw)")
}

// MARK: 7. the reaction-time recommendation is always a valid config value

@Test func slowReactionRecommendationStaysWithinTheConfigRange() throws {
    // review repro: precise sine trials at 0.02 oct/s, stopped 10.5 s after the audible onset (still hits)
    let trials = (0..<3).map { i -> Trial in
        let onset = 2000 / pow(2, Trial.spreadOctaves(signal: .sine, q: 2))
        return Trial(
            runId: "s\(i)", date: "", headphone: nil, profile: nil, signal: .sine, pulse: false, ops: 0.02,
            fault: .band(fcHz: 2000, gainDb: 9, q: 2), fromHz: 1000, toHz: 4000, detected: true,
            stopHz: onset * pow(2, 0.02 * 10.5), reactionMs: nil)
    }
    let s = ListenerStats.summarize(ListenerProfile(trials: trials))
    #expect(s.reactionMs.map { abs($0 - 10500) < 1e-6 } == true)  // the raw statistic is kept
    #expect(ListenerStats.recommendedReactionMs(s) == 10000)
    // a daemon that enforces the config range, like earqd does
    let mock = MockDaemon { req in
        if case .string("sweep.reaction_ms")? = req.params["key"], case .number(let v)? = req.params["value"],
            !Config.Sweep.reactionMsRange.contains(v)
        {
            return .failure(id: req.id, code: "config_invalid", message: "sweep.reaction_ms: must be 0…10000")
        }
        return .success(id: req.id, .object([:]))
    }
    try ListenerStore(url: EarqPaths(supportDir: mock.dir).listenerURL).update { $0.trials = trials }
    let show = cli(["listener", "show"], mock.dir)
    #expect(show.exit == 0 && (show.obj["recommendations"] as? [String: Any])?["reaction_ms"] as? Double == 10000)
    #expect((show.obj["reaction_ms"] as? Double).map { abs($0 - 10500) < 1e-6 } == true)
    let apply = cli(["listener", "apply"], mock.dir)
    #expect(apply.exit == 0, "\(apply.raw)")
    #expect((apply.obj["applied"] as? [String: Any])?["sweep.reaction_ms"] as? Double == 10000)
    _ = mock
}

// MARK: 8. train next honours its profile argument

@Test func trainNextResolvesAndForwardsItsProfile() throws {
    let dir = try trainingSupport(["headphone": "h"])
    let missing = cli(["train", "next", "does-not-exist"], dir)
    #expect(missing.exit == 1 && missing.obj["error"] as? String == "profile_not_found", "\(missing.raw)")
    let named = cli(["train", "next", "h/main"], dir)
    #expect(named.exit == 0 && named.obj["profile"] as? String == "h/main")
    #expect((named.obj["command"] as? String)?.hasPrefix("earq train quiz h/main --kind ") == true, "\(named.raw)")
    // short names resolve against the active headphone
    #expect(cli(["train", "next", "main"], dir).obj["profile"] as? String == "h/main")
    // without one, the recommended command uses slot A, as before
    let bare = cli(["train", "next"], dir)
    #expect(bare.exit == 0 && bare.obj["profile"] is NSNull)
    #expect((bare.obj["command"] as? String)?.hasPrefix("earq train quiz --kind ") == true)
}

// MARK: 10. lossy export drops what the format cannot hold, as help says

@Test func lossyExportDropsPerEarBands() throws {
    let p = Profile(
        name: "p", preampDb: -3, tilt: Tilt(db: 1),
        bands: [
            Band(id: "b1", type: .peak, fcHz: 1000, gainDb: -3, q: 4, channel: .left),
            Band(id: "b2", type: .peak, fcHz: 2000, gainDb: -2, q: 2),
            Band(id: "b3", type: .highshelf, fcHz: 8000, gainDb: 1, q: 0.7, channel: .right),
        ])
    let ex = try AutoEq.export(p, allowLossy: true)
    #expect(ex.text == "Preamp: -3 dB\nFilter 1: ON PK Fc 2000 Hz Gain -2 dB Q 2\n", "\(ex.text)")
    #expect(ex.lossy.contains { $0.contains("b1,b3") })
    // through the CLI: both flags, JSON and raw
    let dir = tmpDir()
    _ = try ProfileStore(dir: dir.appendingPathComponent("profiles")).create(p, overwrite: false)
    let refused = cli(["profile", "export", "p"], dir)
    #expect(refused.exit == 1 && refused.obj["error"] as? String == "lossy_export")
    for flag in ["--allow-lossy", "--flatten"] {
        let r = cli(["profile", "export", "p", flag], dir)
        #expect(r.exit == 0 && r.obj["text"] as? String == ex.text && (r.obj["lossy"] as? [String])?.count == 2)
        let raw = cli(["profile", "export", "p", flag, "--raw"], dir, json: false)
        #expect(raw.exit == 0 && raw.raw == ex.text)
    }
}

// MARK: 11. doctor reports a config the daemon rejects

@Test func doctorReportsTheDaemonsConfigError() throws {
    func configCheck(_ status: JSONValue) throws -> (status: String?, detail: String?, ok: Bool?) {
        let mock = MockDaemon { req in .success(id: req.id, req.method == "status" ? status : .object([:])) }
        try Data(#"{"sweep":{"stop_hotkey":"ctrl+nope"}}"#.utf8).write(
            to: mock.dir.appendingPathComponent("config.json"))
        let r = runCLI(["doctor"], env: CLIEnv(paths: EarqPaths(supportDir: mock.dir), appSearchPaths: []))
        _ = mock
        let o = try #require(try JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
        let c = (o["checks"] as? [[String: Any]])?.first { $0["check"] as? String == "config" }
        return (c?["status"] as? String, c?["detail"] as? String, o["ok"] as? Bool)
    }
    let bad = try configCheck(.object(["config_error": .string("sweep.stop_hotkey: unparseable hotkey")]))
    #expect(bad.status == "error" && bad.detail?.contains("unparseable hotkey") == true && bad.ok == false)
    let good = try configCheck(.object(["config_error": .null]))
    #expect(good.status == "ok")
}

// MARK: 14. CLI paths that had no test

@Test func headphoneFallsBackToConfigWhenTheDaemonIsDown() throws {
    let dir = tmpDir()
    try Data(#"{"headphone":"arya","slots":{"a":"arya/main"},"headphones":{"hd600":{"a":"hd600/main"}}}"#.utf8)
        .write(to: dir.appendingPathComponent("config.json"))
    let st = ProfileStore(dir: dir.appendingPathComponent("profiles"))
    _ = try st.apply(name: "arya/main", json: Data(#"{"bands":[]}"#.utf8))
    _ = try st.apply(name: "hd600/main", json: Data(#"{"bands":[]}"#.utf8))
    let r = cli(["headphone"], dir)
    #expect(r.exit == 0 && r.obj["headphone"] as? String == "arya")
    #expect(r.obj["available"] as? [String] == ["arya", "hd600"])
    #expect((r.obj["slots"] as? [String: Any])?["a"] as? String == "arya/main")
    #expect(((r.obj["headphones"] as? [String: Any])?["hd600"] as? [String: Any])?["a"] as? String == "hd600/main")
    // selecting one needs the daemon
    #expect(cli(["headphone", "hd600"], dir).obj["error"] as? String == "daemon_not_running")
}

@Test func versionReportsTheRunningDaemon() throws {
    let mock = MockDaemon { req in
        req.method == "ping"
            ? .success(id: req.id, .object(["version": .string("9.9.9")]))
            : .failure(
                id: req.id, code: "x", message: "x")
    }
    let r = cli(["version"], mock.dir)
    #expect(r.exit == 0 && r.obj["daemon"] as? String == "9.9.9" && r.obj["cli"] as? String == EarqVersion.current)
    #expect(cli(["version", "--bogus"], mock.dir).exit == 2)
    _ = mock
}

@Test func profileApplyReadsAFileAndStoresUnderAHeadphone() throws {
    let dir = tmpDir()
    let file = dir.appendingPathComponent("body.json")
    try Data(#"{"preamp_db":-2,"bands":[{"type":"peak","fc_hz":3000,"gain_db":-3,"q":4}]}"#.utf8).write(to: file)
    let r = cli(["profile", "apply", "main", file.path, "--headphone", "arya"], dir)
    #expect(r.exit == 0 && r.obj["name"] as? String == "arya/main" && r.obj["saved"] as? Bool == true)
    let p = try ProfileStore(dir: dir.appendingPathComponent("profiles")).load("arya/main")
    #expect(p.preampDb == -2 && p.bands.map(\.fcHz) == [3000])
    // a full name ignores --headphone; a missing file path is not JSON
    #expect(cli(["profile", "apply", "x/y", file.path, "--headphone", "arya"], dir).obj["name"] as? String == "x/y")
    let missing = cli(["profile", "apply", "z", dir.appendingPathComponent("nope.json").path], dir)
    #expect(missing.exit == 1 && missing.obj["error"] as? String == "invalid_json")
}

// MARK: 15. old listener.json files keep loading

@Test func legacyTrialsWithMismatchedSignsAreNormalized() throws {
    func decode(_ kind: String, _ gain: Double) throws -> Trial {
        try JSONDecoder().decode(
            Trial.self,
            from: Data(
                #"{"run_id":"r","date":"d","signal":"pink-third","pulse":false,"ops":0.12,"kind":"\#(kind)","gain_db":\#(gain),"q":4,"fc_hz":1500,"from_hz":1000,"to_hz":2400,"detected":false}"#
                    .utf8))
    }
    #expect(try decode("dip", 12).fault == .band(fcHz: 1500, gainDb: -12, q: 4))
    #expect(try decode("peak", -9).fault == .band(fcHz: 1500, gainDb: 9, q: 4))
    #expect(try decode("dip", 12).kind == .dip && decode("peak", -9).kind == .peak)
}

@Test func fullListenerProfileWithEveryHistoricalOutcomeLoads() throws {
    func row(_ id: Int, _ kind: String, _ outcome: String?, mode: String? = "hunt", stop: Double? = nil) -> String {
        var o =
            #""run_id":"run-\#(id)","date":"2026-11-30T00:00:00Z","headphone":"h","profile":"h/main","signal":"pink-oct","pulse":false,"ops":0.12,"kind":"\#(kind)","gain_db":\#(kind == "none" ? 0 : 9),"q":\#(kind == "none" ? 0 : 2),"from_hz":831,"to_hz":1909,"detected":\#(stop != nil)"#
        if kind != "none" { o += #","fc_hz":1143"# }
        if let s = stop { o += #","stop_hz":\#(s)"# }
        if let m = mode { o += #","mode":"\#(m)""# }
        if let out = outcome { o += #","outcome":"\#(out)""# }
        return "{\(o)}"
    }
    let rows = [
        row(1, "peak", "hit", stop: 1083), row(2, "peak", "miss"), row(3, "peak", "too_early", stop: 900),
        row(4, "peak", "too_late", stop: 1900), row(5, "none", "false_alarm", stop: 1500),
        row(6, "none", "correct_rejection"), row(7, "dip", nil, mode: nil),  // early 0.3.0: no mode, no outcome
        row(8, "dip", nil, mode: "quiz"),
    ]
    let json = #"{"version":1,"trials":[\#(rows.joined(separator: ","))]}"#
    let dir = tmpDir()
    let url = EarqPaths(supportDir: dir).listenerURL
    try Data(json.utf8).write(to: url)
    let p = try ListenerStore(url: url).load()
    #expect(p.version == 1 && p.trials.count == 8)
    #expect(
        p.trials.map(\.outcome) == [.hit, .miss, .tooEarly, .tooLate, .falseAlarm, .correctRejection, nil, nil])
    #expect(p.trials[6].mode == .hunt && p.trials[7].mode == .quiz)
    // the CLI reads it too, and an encode/decode round trip is lossless
    #expect(cli(["listener", "show"], dir).obj["trials"] as? Double == 7)
    #expect(try JSONDecoder().decode(ListenerProfile.self, from: JSONEncoder().encode(p)) == p)
}

@Test func corruptListenerFileIsAStructuredError() throws {
    for body in [
        "{not json", #"{"version":1,"trials":[{"run_id":"x"}]}"#,
        #"{"version":1,"trials":[{"run_id":"r","date":"d","signal":"chirp","pulse":false,"ops":0,"kind":"peak","gain_db":1,"q":1,"fc_hz":1,"from_hz":1,"to_hz":1,"detected":false}]}"#,
    ] {
        let dir = tmpDir()
        let url = EarqPaths(supportDir: dir).listenerURL
        try Data(body.utf8).write(to: url)
        do { _ = try ListenerStore(url: url).load(); Issue.record("loaded \(body)") } catch let e as EarqError {
            #expect(e.code == "listener_invalid")
        }
        for args in [["listener", "show"], ["train", "next"], ["train", "result", "run-1"]] {
            let r = cli(args, dir)
            #expect(r.exit == 1 && r.obj["error"] as? String == "listener_invalid", "\(args)")
        }
        // and it is never overwritten by an update
        #expect(throws: EarqError.self) { try ListenerStore(url: url).update { $0.trials = [] } }
        #expect(try String(contentsOf: url, encoding: .utf8) == body)
    }
}

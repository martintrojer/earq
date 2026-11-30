import Foundation
import Testing

@testable import EarqCore

func fixture(_ n: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/\(n).txt")
    return try String(contentsOf: url, encoding: .utf8)
}
func tmpDir() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("earq-\(UUID().uuidString.prefix(8))")
    try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
/// Runs the CLI in-process. Unless `json` is false (raw-output commands), stdout must be one JSON object,
/// and errors must carry `error` + `message` with exit 1 (2 for usage).
func cli(
    _ args: [String], _ dir: URL, stdin: String = "", json: Bool = true,
    sourceLocation: SourceLocation = #_sourceLocation
) -> (obj: [String: Any], raw: String, exit: Int32) {
    let r = runCLI(args, env: CLIEnv(paths: EarqPaths(supportDir: dir), readStdin: { Data(stdin.utf8) }))
    let parsed = (try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8))) as? [String: Any]
    if json {
        if let o = parsed {
            if let code = o["error"] as? String {
                #expect(
                    r.exit == (code == "usage" ? 2 : 1) && o["message"] is String,
                    "\(args): error \(code) exited \(r.exit)", sourceLocation: sourceLocation)
            } else {
                #expect(r.exit == 0, "\(args): success exited \(r.exit)", sourceLocation: sourceLocation)
            }
        } else {
            Issue.record("\(args): stdout is not a JSON object: \(r.stdout)", sourceLocation: sourceLocation)
        }
    }
    return (parsed ?? [:], r.stdout, r.exit)
}

// MARK: config regression

@Test func scaffold_config_null_regression() throws {
    for bad in [
        #"{"sweep":{"level_dbfs":null}}"#, #"{"switch":{"crossfade_ms":null}}"#,
        #"{"input":{"source":null}}"#, #"{"headroom":{"mode":null}}"#, #"{"log":{"level":null}}"#,
        #"{"sweep":{"signal":"chirp"}}"#, #"{"log":{"level":"loud"}}"#,
        #"{"state":null}"#, #"{"state":"sideways"}"#, #"{"launch_at_login":null}"#, #"{"sweep":{"signal":null}}"#,
        #"{"sweep":{"pulse":null}}"#, #"{"sweep":{"stop_hotkey":null}}"#, #"{"autoeq":{"source":null}}"#,
        #"{"autoeq":{"measurers":null}}"#,
    ] {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(Config.self, from: Data(bad.utf8)) }
    }
    // nullable keys still accept null
    let c = try JSONDecoder().decode(
        Config.self, from: Data(#"{"slots":{"a":null},"output":{"device":null},"autoeq":{"form_factor":null}}"#.utf8))
    #expect(c.slots.a == nil && c.autoeq.formFactor == nil)
}

// MARK: parsing

@Test func parsesFixtures() throws {
    let a = try AutoEq.parse(try fixture("arya-organic-kr0mka"))
    #expect(a.preamp == -4.9 && a.filters.count == 10)
    let b = try AutoEq.parse(try fixture("aune-ar5000-kr0mka"))
    #expect(b.preamp == -3.9 && b.filters.count == 10)
    let bands = AutoEq.bands(from: a)
    #expect(bands.map(\.id) == (1...10).map { "b\($0)" })
    #expect(bands[0].type == .lowshelf && bands[0].fcHz == 105 && bands[0].q == 0.7)
    #expect(bands[5].type == .highshelf && bands[5].gainDb == -7.7)
    #expect(bands[1].type == .peak)
}

@Test func rejectsUnsupportedDirectivesWithLineNumbers() throws {
    let text =
        "Preamp: -3 dB\nFilter 1: ON PK Fc 100 Hz Gain 1 dB Q 1\nChannel: L\nFilter 2: ON LSC 12dB Fc 100 Hz Gain 1 dB\nInclude: x.txt\nFilter 3: ON BP Fc 1000 Hz Gain 0 dB Q 1\n"
    do { _ = try AutoEq.parse(text); Issue.record("should throw") } catch let e as EarqError {
        #expect(e.code == "unsupported_directive")
        guard case .array(let lines)? = e.details["lines"] else { Issue.record("no lines"); return }
        let nums = lines.compactMap { v -> Int? in
            if case .object(let o) = v, case .number(let n)? = o["line"] { return Int(n) } else { return nil }
        }
        #expect(nums == [3, 4, 5, 6])
    }
    #expect(throws: EarqError.self) { try AutoEq.parse("Filter 1: ON PK Fc 100 Hz Gain 1 dB") }  // PK needs Q
}

@Test func offFiltersAndBlankLines() throws {
    let p = try AutoEq.parse("\nPreamp: -1.5 dB\r\nFilter 1: OFF PK Fc 100 Hz Gain 1 dB Q 1\r\n")
    #expect(p.filters[0].on == false)
    #expect(AutoEq.bands(from: p)[0].enabled == false)
}

// MARK: LS / HS

@Test func shelfSlopeConversion() throws {
    // S=0.9, +6 dB: A = 10^(6/40)
    let A = pow(10, 6.0 / 40)
    let expected = 1 / ((A + 1 / A) * (1 / 0.9 - 1) + 2).squareRoot()
    #expect(abs(AutoEq.qForSlope(gainDb: 6) - expected) < 1e-12)
    #expect(abs(AutoEq.qForSlope(gainDb: 0) - 1 / (2 + 2 * (1 / 0.9 - 1)).squareRoot()) < 1e-12)
    // S = 1 gives the classic Butterworth Q = 1/sqrt(2) regardless of gain
    #expect(abs(AutoEq.qForSlope(gainDb: 9, s: 1) - 0.5.squareRoot()) < 1e-12)
    let p = try AutoEq.parse("Filter 1: ON LS Fc 100 Hz Gain 6 dB\nFilter 2: ON HS Fc 8000 Hz Gain -6 dB")
    let b = AutoEq.bands(from: p)
    #expect(b[0].type == .lowshelf && b[1].type == .highshelf)
    #expect(abs(b[0].q - AutoEq.qForSlope(gainDb: 6)) < 1e-12)
    #expect(b[0].fcHz > 100 && b[1].fcHz < 8000)
    #expect(abs(b[0].fcHz - 100 * pow(10, 6.0 / 80 / 0.9)) < 1e-9)
}

// MARK: math

@Test func rbjResponseMatchesDesignGain() {
    let pk = Band(id: "b1", type: .peak, fcHz: 1000, gainDb: 6, q: 2)
    #expect(abs(EQMath.bandDb(pk, at: 1000) - 6) < 1e-9)
    #expect(abs(EQMath.bandDb(pk, at: 20)) < 0.1)
    let ls = Band(id: "b2", type: .lowshelf, fcHz: 200, gainDb: 6, q: 0.7)
    #expect(abs(EQMath.bandDb(ls, at: 20) - 6) < 0.1)
    #expect(abs(EQMath.bandDb(ls, at: 200) - 3) < 0.01)  // midpoint
    let hs = Band(id: "b3", type: .highshelf, fcHz: 5000, gainDb: -4, q: 0.7)
    #expect(abs(EQMath.bandDb(hs, at: 20000) + 4) < 0.5)
}

@Test func steadyStatePreampAndWarning() throws {
    var p = Profile(name: "t", preampDb: 0, bands: [Band(id: "b1", type: .peak, fcHz: 1000, gainDb: 6, q: 1)])
    let c = ProfileStore.curve(p, at: [1000])
    #expect(abs(c.peakBoostDb - 6) < 0.05)
    #expect(abs(c.steadyStatePreampDb + 7) < 0.05)
    #expect(c.warning != nil)
    p.preampDb = -7
    #expect(ProfileStore.curve(p, at: [1000]).warning == nil)
    // per-ear: only left boosts, still counted
    p.bands[0].channel = .left
    let c2 = ProfileStore.curve(p, at: [1000])
    #expect(c2.points[0].right == 0 && c2.points[0].left > 5.9)
    // cut-only profile never asks for positive preamp
    let cut = Profile(name: "c", bands: [Band(id: "b1", type: .peak, fcHz: 1000, gainDb: -6, q: 1)])
    let cp = ProfileStore.curve(cut, at: []).steadyStatePreampDb
    #expect(cp <= 0 && cp > -1.01)  // -max|H| - 1 dB with max ≈ 0 far from the cut
    // tilt contributes
    let tilt = Profile(name: "t2", tilt: Tilt(db: 4))
    #expect(ProfileStore.curve(tilt, at: []).peakBoostDb > 1.5)
}

// MARK: up-to

@Test func upTo1000Report() throws {
    let parsed = try AutoEq.parse(try fixture("arya-organic-kr0mka"))
    let r = AutoEq.makeProfile(name: "a", parsed: parsed, source: "s", upTo: 1000)
    #expect(r.profile.bands.allSatisfy { $0.fcHz <= 1000 })
    #expect(r.profile.bands.map(\.id) == ["b1", "b4", "b7", "b8"])  // stable ids survive filtering
    #expect(r.profile.preampDb != -4.9)
    let expect = EQMath.steadyStatePreamp(bands: r.profile.bands)
    #expect(r.profile.preampDb == expect)
    guard case .object(let o)? = r.upTo else { Issue.record("no report"); return }
    guard case .object(let above)? = o["retained_response_above"],
        case .object(let below)? = o["dropped_correction_below"]
    else { Issue.record("range reports missing or null: \(o)"); return }
    #expect(above["from_hz"] == .number(1000) && above["to_hz"] == .number(24000))
    #expect(below["from_hz"] == .number(20) && below["to_hz"] == .number(1000))
    guard case .array(let dropped)? = o["dropped_bands"] else { Issue.record("no dropped_bands"); return }
    #expect(dropped == ["b2", "b3", "b5", "b6", "b9", "b10"].map { .string($0) })
    // full import keeps the file preamp
    #expect(AutoEq.makeProfile(name: "a", parsed: parsed, source: "s").profile.preampDb == -4.9)
}

// MARK: export

@Test func lossyExportGuard() throws {
    var p = AutoEq.makeProfile(name: "a", parsed: try AutoEq.parse(try fixture("aune-ar5000-kr0mka")), source: "s")
        .profile
    let ex = try AutoEq.export(p, allowLossy: false)
    #expect(ex.text.hasPrefix("Preamp: -3.9 dB\nFilter 1: ON "))
    // round trip
    #expect(try AutoEq.parse(ex.text).filters.count == 10)
    p.tilt = Tilt(db: 1)
    p.bands[0].channel = .left
    do { _ = try AutoEq.export(p, allowLossy: false); Issue.record("should refuse") } catch let e as EarqError {
        #expect(e.code == "lossy_export")
    }
    let ok = try AutoEq.export(p, allowLossy: true)
    #expect(ok.lossy.count == 2)
}

// MARK: store

@Test func applyStableIdsRevLockAtomic() throws {
    let dir = tmpDir(); let st = ProfileStore(dir: dir.appendingPathComponent("profiles"))
    let j =
        #"{"preamp_db":-2,"bands":[{"type":"peak","fc_hz":3000,"gain_db":-3,"q":4},{"id":"b5","type":"peak","fc_hz":100,"gain_db":2,"q":1}]}"#
    let r = try st.apply(name: "p", json: Data(j.utf8))
    #expect(r.profile.bands.map(\.id) == ["b1", "b5"])
    #expect(r.profile.bands[0].channel == .both && r.profile.bands[0].enabled)
    #expect(r.profile.rev.count == 12 && r.previousRev == nil)
    // no temp files left behind
    #expect(
        try FileManager.default.contentsOfDirectory(atPath: st.dir.path).filter { !$0.hasPrefix(".") } == ["p.json"])
    // same content -> same rev, unchanged
    let r2 = try st.apply(name: "p", json: Data(j.utf8), ifRev: r.profile.rev)
    #expect(r2.profile.rev == r.profile.rev && !r2.changed)
    // editing fc doesn't renumber
    let j2 =
        #"{"preamp_db":-2,"bands":[{"id":"b1","type":"peak","fc_hz":3100,"gain_db":-3,"q":4},{"id":"b5","type":"peak","fc_hz":100,"gain_db":2,"q":1}]}"#
    let r3 = try st.apply(name: "p", json: Data(j2.utf8), ifRev: r.profile.rev)
    #expect(r3.profile.rev != r.profile.rev && r3.profile.bands.map(\.id) == ["b1", "b5"])
    // stale rev
    do {
        _ = try st.apply(name: "p", json: Data(j.utf8), ifRev: r.profile.rev); Issue.record("should conflict")
    } catch let e as EarqError {
        #expect(e.code == "rev_mismatch" && e.details["current_rev"] == .string(r3.profile.rev))
    }
    // lock
    let locked = #"{"locked":true,"bands":[]}"#
    _ = try st.apply(name: "p", json: Data(locked.utf8))
    do { _ = try st.apply(name: "p", json: Data(j.utf8)); Issue.record("should be locked") } catch let e as EarqError {
        #expect(e.code == "locked")
    }
    _ = try st.apply(name: "p", json: Data(j.utf8), unlock: true)
    #expect(try st.load("p").locked == false)
    #expect(try st.list().map(\.name) == ["p"])
}

@Test func applyValidation() throws {
    let st = ProfileStore(dir: tmpDir())
    for bad in [
        #"{"bands":[{"type":"peak","fc_hz":-1,"gain_db":1,"q":1}]}"#,
        #"{"bands":[{"type":"peak","fc_hz":30000,"gain_db":1,"q":1}]}"#,
        #"{"bands":[{"type":"peak","fc_hz":100,"gain_db":1,"q":0}]}"#,
        #"{"bands":[{"type":"wobble","fc_hz":100,"gain_db":1,"q":1}]}"#,
        #"{"bands":[{"id":"x","type":"peak","fc_hz":100,"gain_db":1,"q":1},{"id":"x","type":"peak","fc_hz":100,"gain_db":1,"q":1}]}"#,
        #"{"name":"other"}"#, "[]", "nope",
    ] {
        #expect(throws: EarqError.self) { try st.apply(name: "v", json: Data(bad.utf8)) }
    }
    #expect(throws: EarqError.self) { try st.apply(name: "../evil", json: Data("{}".utf8)) }
    #expect(throws: EarqError.self) { try st.apply(name: "new", json: Data("{}".utf8), ifRev: "abc") }
    #expect(try st.list().isEmpty)
}

@Test func importOverwriteAndLockGuards() throws {
    let st = ProfileStore(dir: tmpDir())
    let p = AutoEq.makeProfile(name: "x", parsed: try AutoEq.parse(try fixture("arya-organic-kr0mka")), source: "s")
        .profile
    _ = try st.create(p, overwrite: false)
    #expect(throws: EarqError.self) { try st.create(p, overwrite: false) }
    _ = try st.create(p, overwrite: true)
    var l = try st.load("x"); l.locked = true
    _ = try st.apply(name: "x", json: JSONEncoder().encode(l), unlock: true)
    do { _ = try st.create(p, overwrite: true); Issue.record("locked") } catch let e as EarqError {
        #expect(e.code == "locked")
    }
}

// MARK: AutoEq index (local clone)

func makeClone() throws -> URL {
    let d = tmpDir()
    let md = """
        # Index
        - [HIFIMAN Arya Organic](./kr0mka/over-ear/HIFIMAN%20Arya%20Organic) by kr0mka on over-ear
        - [HIFIMAN Arya Organic](./oratory1990/over-ear/HIFIMAN%20Arya%20Organic) by oratory1990 on over-ear
        - [AUNE AR5000](./kr0mka/over-ear/AUNE%20AR5000) by kr0mka on over-ear
        - [Moondrop Aria](./crinacle/in-ear/Moondrop%20Aria) by crinacle
        """
    try md.write(to: d.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
    for (path, f) in [
        ("kr0mka/over-ear/HIFIMAN Arya Organic", "arya-organic-kr0mka"),
        ("kr0mka/over-ear/AUNE AR5000", "aune-ar5000-kr0mka"),
    ] {
        let dir = d.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try fixture(f).write(
            to: dir.appendingPathComponent("\(path.split(separator: "/").last!) ParametricEQ.txt"), atomically: true,
            encoding: .utf8)
    }
    return d
}

@Test func indexSearchAndResolve() throws {
    let src = AutoEq.Source(base: try makeClone().path)
    let idx = try AutoEq.loadIndex(src)
    #expect(idx.count == 4 && idx[0].measurer == "kr0mka" && idx[0].formFactor == "over-ear")
    #expect(AutoEq.search("arya organic", in: idx).count == 2)
    #expect(AutoEq.search("arya", in: idx, measurers: ["oratory1990"])[0].measurer == "oratory1990")
    #expect(AutoEq.search("a", in: idx, formFactor: "in-ear").map(\.name) == ["Moondrop Aria"])
    do {
        _ = try AutoEq.resolve("HIFIMAN Arya Organic", measurer: nil, entries: idx, measurers: [], formFactor: nil)
        Issue.record("ambiguous")
    } catch let e as EarqError { #expect(e.code == "ambiguous" && e.details["choices"] != nil) }
    let e = try AutoEq.resolve("HIFIMAN Arya Organic", measurer: "kr0mka", entries: idx, measurers: [], formFactor: nil)
    #expect(try AutoEq.parse(try AutoEq.fetchParametric(e, from: src)).preamp == -4.9)
    #expect(throws: EarqError.self) {
        try AutoEq.resolve("zzz", measurer: nil, entries: idx, measurers: [], formFactor: nil)
    }
}

// MARK: CLI end to end (offline)

@Test func cliOfflineFlow() throws {
    let dir = tmpDir()
    let clone = try makeClone()
    try JSONSerialization.data(withJSONObject: ["autoeq": ["source": clone.path]]).write(
        to: dir.appendingPathComponent("config.json"))

    var r = cli(["profile", "list"], dir)
    #expect(r.exit == 0 && (r.obj["profiles"] as? [Any])?.isEmpty == true)

    r = cli(["autoeq", "search", "arya"], dir)
    #expect(r.exit == 0 && r.obj["count"] as? Int == 2)

    r = cli(["autoeq", "import", "HIFIMAN Arya Organic", "--name", "arya"], dir)
    #expect(r.exit == 1 && r.obj["error"] as? String == "ambiguous")

    r = cli(
        ["autoeq", "import", "HIFIMAN Arya Organic", "--measurer", "kr0mka", "--name", "arya", "--up-to", "1k"], dir)
    #expect(r.exit == 0 && r.obj["bands"] as? Int == 4 && r.obj["up_to"] != nil)
    #expect((r.obj["source"] as? String)?.contains("kr0mka") == true)

    r = cli(["autoeq", "import", "HIFIMAN Arya Organic", "--measurer", "kr0mka", "--name", "arya"], dir)
    #expect(r.obj["error"] as? String == "profile_exists")

    r = cli(["autoeq", "import", "AUNE AR5000", "--name", "ar", "--measurer", "kr0mka"], dir)
    #expect(r.exit == 0 && r.obj["preamp_db"] as? Double == -3.9)

    r = cli(["profile", "show", "arya"], dir)
    let fcs = (r.obj["bands"] as? [[String: Any]])?.compactMap { $0["fc_hz"] as? Double }
    #expect(fcs == fcs?.sorted() && r.obj["rev"] != nil)
    let rev = r.obj["rev"] as! String

    r = cli(["profile", "curve", "arya", "--at", "60,1k,16k"], dir)
    #expect((r.obj["points"] as? [Any])?.count == 3 && r.obj["steady_state_preamp_db"] != nil)

    r = cli(["profile", "export", "ar"], dir)
    #expect(
        r.obj["format"] as? String == "autoeq-parametric-eq" && (r.obj["text"] as? String)?.hasPrefix("Preamp") == true)
    r = cli(["profile", "export", "ar", "--raw"], dir, json: false)
    #expect(r.raw.hasPrefix("Preamp: -3.9 dB"))

    // apply via stdin, stale rev, saved-but-not-active
    let body = #"{"preamp_db":-4,"bands":[{"type":"peak","fc_hz":5000,"gain_db":-2,"q":4}]}"#
    r = cli(["profile", "apply", "arya", "--if-rev", "stale"], dir, stdin: body)
    #expect(r.exit == 1 && r.obj["error"] as? String == "rev_mismatch")
    r = cli(["profile", "apply", "arya", "-", "--if-rev", rev], dir, stdin: body)
    #expect(r.exit == 0 && r.obj["saved"] as? Bool == true && r.obj["active"] as? Bool == false)
    r = cli(["profile", "apply", "arya2", body], dir)
    #expect(r.exit == 0)

    r = cli(["doctor"], dir)
    #expect(r.exit == 0 && (r.obj["checks"] as? [Any])?.isEmpty == false)

    // errors are JSON with non-zero exit
    r = cli(["profile", "show", "nope"], dir)
    #expect(r.exit == 1 && r.obj["error"] as? String == "profile_not_found" && r.obj["message"] != nil)
    r = cli(["bogus"], dir)
    #expect(r.exit == 2 && r.obj["error"] as? String == "usage")
    r = cli([], dir)  // bare `earq` lists commands
    #expect(r.exit == 0 && r.obj["commands"] != nil)
    r = cli(["--help"], dir)
    #expect(r.exit == 0 && (r.obj["commands"] as? [[String: Any]])?.count == Commands.all.count)
}

// MARK: self-describing CLI

@Test func everyCommandRoutesThroughTheSpecTable() throws {
    let dir = tmpDir()
    for spec in Commands.all {
        // an unknown option is rejected by the table-driven parser for every command
        let r = cli(spec.path + ["--definitely-not-an-option"], dir)
        #expect(
            r.exit == 2 && (r.obj["message"] as? String)?.contains("unknown option") == true,
            "\(spec.path.joined(separator: " ")) does not parse through Commands")
        // and --help describes exactly that command
        let h = cli(spec.path + ["--help"], dir)
        #expect(h.exit == 0 && h.obj["command"] as? String == spec.path.joined(separator: " "))
    }
}

@Test func everySpecOptionIsAcceptedByTheParser() throws {
    for spec in Commands.all {
        for o in spec.options {
            let argv = o.kind == .flag ? ["--\(o.name)"] : ["--\(o.name)", "1"]
            do { _ = try Args(argv, opts: spec.optionNames, flags: spec.flagNames, maxPos: spec.maxPositional) } catch {
                Issue.record("\(spec.path) rejects its own option --\(o.name): \(error)")
            }
        }
    }
}

@Test func helpIsExplorableByGroupAndCommand() throws {
    let dir = tmpDir()
    let all = cli(["help"], dir)
    let names = (all.obj["commands"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
    #expect(names.contains("tone sweep") && names.contains("train trial") && names.contains("skill install"))
    let tone = cli(["help", "tone"], dir)
    #expect((tone.obj["commands"] as? [[String: Any]])?.count == 4)
    let sweep = cli(["tone", "sweep", "--help"], dir)
    let opts = (sweep.obj["options"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    #expect(opts.contains("--from") && opts.contains("--loops") && sweep.obj["needs_daemon"] as? Bool == true)
    #expect((sweep.obj["usage"] as? String)?.hasPrefix("earq tone sweep --from <hz> --to <hz>") == true)
    #expect(cli(["help", "nope"], dir).exit == 2)
    // missing required pieces are usage errors that point at --help
    let miss = cli(["tone", "sweep"], dir)
    #expect(miss.exit == 2 && (miss.obj["message"] as? String)?.contains("--help") == true)
    #expect(cli(["use", "sideways"], dir).exit == 2)
}

@Test func skillIsBuiltInAndMatchesTheRepoFile() throws {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("skills/earq-setup/SKILL.md")
    let file = try String(contentsOf: repo, encoding: .utf8)
    #expect(
        SkillText.setup + "\n" == file || SkillText.setup == file,
        "SkillText.swift is stale: run scripts/embed-skill.sh")
    let dir = tmpDir()
    let r = runCLI(["skill"], env: CLIEnv(paths: EarqPaths(supportDir: dir)))
    #expect(r.exit == 0 && r.stdout == SkillText.setup)
    #expect(cli(["skill", "--json"], dir).obj["text"] as? String == SkillText.setup)
    let target = tmpDir()
    let inst = cli(["skill", "install", "--dir", target.path], dir)
    #expect(inst.exit == 0)
    let stub = try String(contentsOf: target.appendingPathComponent("earq-setup/SKILL.md"), encoding: .utf8)
    #expect(stub.contains("name: earq-setup") && stub.contains("Run `earq skill`") && stub.contains("description:"))
    #expect(!stub.contains(EarqVersion.current))  // the stub never needs reinstalling
}

@Test func daemonBoundCommandsFailFast() throws {
    let dir = tmpDir()
    for args in [
        ["status"], ["devices"], ["use", "a"], ["slots", "--a", "x"], ["config"], ["config", "log.level", "debug"],
        ["tone", "stop"], ["tone", "status"],
        ["tone", "sweep", "--from", "800", "--to", "4.5k"], ["tone", "audition", "--at", "3k"],
    ] {
        let r = cli(args, dir)
        #expect(r.exit == 1 && r.obj["error"] as? String == "daemon_not_running", "\(args)")
    }
    // usage errors are caught before touching the socket
    #expect(cli(["use", "sideways"], dir).obj["error"] as? String == "usage")
    #expect(cli(["tone", "sweep", "--from", "800"], dir).obj["error"] as? String == "usage")
    #expect(cli(["tone", "audition", "--at", "3k", "--order", "zz"], dir).obj["error"] as? String == "usage")
    #expect(cli(["tone", "audition", "--vs", "{}"], dir).obj["error"] as? String == "usage")
}

// MARK: IPC against a mock daemon

/// Serves newline-JSON requests on a dedicated OS thread (never starving DispatchQueue.global).
final class MockDaemon {
    let dir: URL
    private let srv: Int32
    init(_ handler: @escaping (IPCRequest) -> IPCResponse) {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("eq\(UUID().uuidString.prefix(6))")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("earqd.sock").path
        let srv = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            for (i, b) in path.utf8.enumerated() { p[i] = b }; p[path.utf8.count] = 0
        }
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(srv, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        listen(srv, 16)
        self.dir = dir
        self.srv = srv
        Thread.detachNewThread {
            while true {
                let c = accept(srv, nil, nil); if c < 0 { return }
                var buf = [UInt8](repeating: 0, count: 8192); var data = Data()
                while !data.contains(10) {
                    let n = read(c, &buf, buf.count); if n <= 0 { break }; data.append(contentsOf: buf[0..<n])
                }
                if let req = try? JSONDecoder().decode(IPCRequest.self, from: data) {
                    var out = (try? JSONEncoder().encode(handler(req))) ?? Data(); out.append(10)
                    _ = out.withUnsafeBytes { write(c, $0.baseAddress, out.count) }
                }
                close(c)
            }
        }
    }
    deinit {
        shutdown(srv, SHUT_RDWR)
        close(srv)
    }
}

@Test func ipcRoundTripAgainstMockDaemon() throws {
    let mock = MockDaemon { req in
        req.method == "use"
            ? .failure(id: req.id, code: "no_slot", message: "slot empty")
            : .success(id: req.id, .object(["method": .string(req.method), "params": .object(req.params)]))
    }
    let dir = mock.dir
    let client = IPCClient(socketPath: dir.appendingPathComponent("earqd.sock").path)
    let res = try client.call("tone.sweep", ["from_hz": .number(800)])
    #expect(res == .object(["method": .string("tone.sweep"), "params": .object(["from_hz": .number(800)])]))
    do { _ = try client.call("use"); Issue.record("expected error") } catch let e as EarqError {
        #expect(e.code == "no_slot" && e.message == "slot empty")
    }
    let r = cli(["tone", "stop"], dir)
    #expect(r.exit == 0 && r.obj["method"] as? String == "tone.stop")
    let r2 = cli(["use", "detach"], dir)
    #expect(r2.exit == 1 && r2.obj["error"] as? String == "no_slot")
    _ = mock
}

// MARK: review findings

@Test func reloadActiveRequiresDaemonEvidence() throws {
    let mock = MockDaemon { req in
        let name = { if case .string(let n)? = req.params["name"] { return n } else { return "" } }()
        switch name {
        case "live": return .success(id: req.id, .object(["active": .bool(true), "slot": .string("a")]))
        case "unslotted":
            return .success(id: req.id, .object(["active": .bool(false), "reason": .string("not in a slot")]))
        default: return .success(id: req.id, .object(["queued": .bool(true)]))  // bare ack
        }
    }
    let dir = mock.dir
    let body = #"{"bands":[]}"#
    #expect(cli(["profile", "apply", "live", body], dir).obj["active"] as? Bool == true)
    var r = cli(["profile", "apply", "unslotted", body], dir)
    #expect(r.obj["saved"] as? Bool == true && r.obj["active"] as? Bool == false)
    r = cli(["profile", "apply", "queued", body], dir)
    #expect(r.obj["saved"] as? Bool == true && r.obj["active"] as? Bool == false)
    _ = mock
}

@Test func handEditedBodyInvalidatesRevToken() throws {
    let st = ProfileStore(dir: tmpDir())
    let r = try st.apply(name: "p", json: Data(#"{"bands":[{"type":"peak","fc_hz":1000,"gain_db":1,"q":1}]}"#.utf8))
    // hand edit: change gain, leave the stored "rev" field alone (independent of the file's formatting)
    let url = st.dir.appendingPathComponent("p.json")
    var obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    var bands = try #require(obj["bands"] as? [[String: Any]])
    bands[0]["gain_db"] = 5
    obj["bands"] = bands
    #expect(obj["rev"] as? String == r.profile.rev)
    try JSONSerialization.data(withJSONObject: obj).write(to: url)
    #expect(try st.load("p").rev != r.profile.rev)
    do {
        _ = try st.apply(name: "p", json: Data("{}".utf8), ifRev: r.profile.rev); Issue.record("stale token accepted")
    } catch let e as EarqError { #expect(e.code == "rev_mismatch") }
}

@Test func concurrentWritersCannotBothUseOneToken() throws {
    let st = ProfileStore(dir: tmpDir())
    let r = try st.apply(name: "p", json: Data(#"{"preamp_db":0}"#.utf8))
    let n = 8
    let results = Locked<[Bool]>([])
    DispatchQueue.concurrentPerform(iterations: n) { i in
        let ok = (try? st.apply(name: "p", json: Data(#"{"preamp_db":-\#(i + 1)}"#.utf8), ifRev: r.profile.rev)) != nil
        results.mutate { $0.append(ok) }
    }
    #expect(results.value.filter { $0 }.count == 1)
}

final class Locked<T>: @unchecked Sendable {
    private var v: T; private let l = NSLock()
    init(_ v: T) { self.v = v }
    var value: T { l.lock(); defer { l.unlock() }; return v }
    func mutate(_ f: (inout T) -> Void) { l.lock(); f(&v); l.unlock() }
}

@Test func importCreatedAfterCheckIsNotOverwritten() throws {
    // `autoeq import` checks for an existing profile before downloading; another writer creates it mid-download
    let dir = tmpDir()
    let st = ProfileStore(dir: dir.appendingPathComponent("profiles"))
    let dl: (String) throws -> String = { _ in
        _ = try st.apply(name: "x", json: Data(#"{"preamp_db":-7,"bands":[]}"#.utf8))
        return "Preamp: -2 dB\nFilter 1: ON PK Fc 100 Hz Gain 1 dB Q 1\n"
    }
    let r = runCLI(
        ["autoeq", "import", "https://example.com/x.txt", "--name", "x"],
        env: CLIEnv(paths: EarqPaths(supportDir: dir), download: dl))
    let o = try #require(try JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
    #expect(r.exit == 1 && o["error"] as? String == "profile_exists")
    #expect(try st.load("x").preampDb == -7)  // the concurrent writer's profile survives
}

@Test func strictOptionParsing() throws {
    let dir = tmpDir()
    _ = cli(["profile", "apply", "p", #"{"locked":true}"#], dir)
    let ok = #"{"bands":[]}"#
    for args in [
        ["profile", "apply", "p", ok, "--unlock=false"],
        ["profile", "apply", "p", ok, "--if-revv", "stale"],
        ["profile", "apply", "p", ok, "--if-rev"],
        ["profile", "apply", "p", ok, "--if-rev", "--unlock"],
        ["profile", "export", "p", "--allow-lossy=false"],
        ["profile", "export", "p", "--raw=0"],
        ["autoeq", "import", "f", "--name", "p", "--overwrite=false"],
        ["autoeq", "import", "f", "--name", "p", "--nme", "q"],
        ["profile", "show", "p", "extra"],
        ["use", "a", "--now"],
        ["tone", "stop", "--wait"],
        ["tone", "sweep", "--from", "1", "--to", "2", "--wiat"],
    ] {
        let r = cli(args, dir)
        #expect(r.exit == 2 && r.obj["error"] as? String == "usage", "\(args)")
    }
    // the locked profile was never touched
    #expect(try ProfileStore(dir: dir.appendingPathComponent("profiles")).load("p").locked)
    #expect(cli(["profile", "apply", "p", ok, "--unlock"], dir).exit == 0)
}

@Test func headroomCoversWholeDomain() throws {
    let hi = Profile(name: "h", preampDb: -2, bands: [Band(id: "b1", type: .peak, fcHz: 23000, gainDb: 6, q: 4)])
    let c = ProfileStore.curve(hi, at: [])
    #expect(abs(c.peakBoostDb - 6) < 0.01)
    #expect(abs(c.steadyStatePreampDb + 7) < 0.01)
    #expect(c.warning != nil)
    // narrow high-Q peak between grid points is still found
    let narrow = Profile(name: "n", bands: [Band(id: "b1", type: .peak, fcHz: 3333.3, gainDb: 9, q: 100)])
    #expect(abs(ProfileStore.curve(narrow, at: []).peakBoostDb - 9) < 0.01)
    // high shelf boost peaks at Nyquist
    let hs = Profile(name: "s", bands: [Band(id: "b1", type: .highshelf, fcHz: 10000, gainDb: 6, q: 0.7)])
    #expect(ProfileStore.curve(hs, at: []).peakBoostDb > 5.9)
}

@Test func upToBoundaryRanges() throws {
    let parsed = try AutoEq.parse(try fixture("arya-organic-kr0mka"))
    guard case .object(let o)? = AutoEq.makeProfile(name: "a", parsed: parsed, source: "s", upTo: 23000).upTo,
        case .object(let above)? = o["retained_response_above"]
    else {
        // at 23 kHz the range above is (23000, 24000]; must lie above the cutoff
        Issue.record("no above range"); return
    }
    #expect(above["from_hz"] == .number(23000) && above["to_hz"] == .number(24000))
    guard case .object(let o2)? = AutoEq.makeProfile(name: "a", parsed: parsed, source: "s", upTo: 30000).upTo else {
        Issue.record("no report at 30 kHz"); return
    }
    #expect(o2["retained_response_above"] == .null)  // nothing above Nyquist
    guard case .object(let below)? = o2["dropped_correction_below"] else {
        Issue.record("no dropped_correction_below at 30 kHz"); return
    }
    #expect(below["to_hz"] == .number(24000))
}

@Test func shelfCornerConversionUsesSlope() {
    let hi = AutoEq.centerHz(corner: 1000, gainDb: 24, low: true)
    let hs = AutoEq.centerHz(corner: 1000, gainDb: 24, low: false)
    #expect(abs(hi - 2154.43) < 0.01 && abs(hs - 464.16) < 0.01)
}

@Test func fixedSlopeShelfRejectsExplicitQ() throws {
    do { _ = try AutoEq.parse("Filter 1: ON LS Fc 100 Hz Gain 3 dB Q 1.5"); Issue.record("accepted") } catch let e
        as EarqError
    { #expect(e.code == "unsupported_directive" && e.message.contains("line 1")) }
    _ = try AutoEq.parse("Filter 1: ON LSC Fc 100 Hz Gain 3 dB Q 1.5")
}

@Test func hugeNumbersAreStructuredErrorsNotTraps() throws {
    for text in [
        "Filter 999999999999999999999: ON PK Fc 1000 Hz Gain 1 dB Q 1",
        "Filter 1: ON PK Fc \(String(repeating: "9", count: 400)) Hz Gain 1 dB Q 1",
        "Preamp: -\(String(repeating: "9", count: 400)) dB",
    ] {
        do { _ = try AutoEq.parse(text); Issue.record("accepted") } catch let e as EarqError {
            #expect(e.code == "unsupported_directive" && e.message.contains("line 1"))
        }
    }
}

@Test func indexRowsWithParentheses() throws {
    let row =
        "- [1MORE Aero (ANC Off)](./HypetheSonics/GRAS RA0045 in-ear/1MORE Aero (ANC Off)) by HypetheSonics on in-ear"
    let e = try #require(AutoEq.parseIndex(row).first)
    #expect(e.name == "1MORE Aero (ANC Off)" && e.measurer == "HypetheSonics" && e.formFactor == "in-ear")
    #expect(e.path == "HypetheSonics/GRAS RA0045 in-ear/1MORE Aero (ANC Off)")
    // through resolve + fetch on a local clone
    let d = tmpDir()
    try row.write(to: d.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
    let folder = d.appendingPathComponent(e.path)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try "Preamp: -1 dB\nFilter 1: ON PK Fc 100 Hz Gain 1 dB Q 1\n"
        .write(
            to: folder.appendingPathComponent("1MORE Aero (ANC Off) ParametricEQ.txt"), atomically: true,
            encoding: .utf8)
    let src = AutoEq.Source(base: d.path)
    let hit = try AutoEq.resolve(
        "1more aero anc off", measurer: nil, entries: try AutoEq.loadIndex(src), measurers: [], formFactor: nil)
    #expect(try AutoEq.parse(try AutoEq.fetchParametric(hit, from: src)).preamp == -1)
}

@Test func downloadsCachedByOriginAndForExplicitUrls() throws {
    let dir = tmpDir()
    let txt = "Preamp: -2 dB\nFilter 1: ON PK Fc 100 Hz Gain 1 dB Q 1\n"
    nonisolated(unsafe) var online = true
    let dl: (String) throws -> String = { url in
        guard online else { throw EarqError("fetch_failed", "offline") }
        return url.hasSuffix("INDEX.md") ? "- [Foo](./m/over-ear/Foo) by m\n" : txt
    }
    func run(_ args: [String]) -> (obj: [String: Any], exit: Int32) {
        let r = runCLI(args, env: CLIEnv(paths: EarqPaths(supportDir: dir), download: dl))
        return ((try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8))) as? [String: Any] ?? [:], r.exit)
    }
    // explicit URL import, then offline re-import
    #expect(run(["autoeq", "import", "https://example.com/a/ParametricEQ.txt", "--name", "u1"]).exit == 0)
    online = false
    let again = run(["autoeq", "import", "https://example.com/a/ParametricEQ.txt", "--name", "u2"])
    #expect(again.exit == 0 && again.obj["preamp_db"] as? Double == -2)
    #expect(run(["autoeq", "import", "https://example.com/other.txt", "--name", "u3"]).exit == 1)

    // origin A cached; origin B (offline fork) must not be served A's index
    online = true
    let cache = dir.appendingPathComponent("autoeq-cache")
    let a = AutoEq.Source(base: "https://a.example/results", cacheDir: cache, download: dl)
    #expect(try AutoEq.loadIndex(a).count == 1)
    online = false
    #expect(try AutoEq.loadIndex(a).count == 1)  // same origin offline: cached
    let b = AutoEq.Source(base: "https://b.example/results", cacheDir: cache, download: dl)
    #expect(throws: EarqError.self) { try AutoEq.loadIndex(b) }
}

@Test func exportPreservesPrecision() throws {
    let p = Profile(
        name: "q", preampDb: -0.0001234, bands: [Band(id: "b1", type: .peak, fcHz: 1000.123456, gainDb: 3, q: 0.0004)])
    let ex = try AutoEq.export(p, allowLossy: false)
    #expect(!ex.text.contains("e-") && !ex.text.contains("E"))
    let back = try AutoEq.parse(ex.text)
    #expect(back.filters[0].q == 0.0004 && back.filters[0].fc == 1000.123456 && back.preamp == -0.0001234)
    let tiny = Profile(name: "t", bands: [Band(id: "b1", type: .peak, fcHz: 1000, gainDb: 1, q: 1e-80)])
    #expect(throws: EarqError.self) { try AutoEq.export(tiny, allowLossy: false) }
}

@Test func doctorReportsRouteAndInstallDiagnostics() throws {
    func doctor(_ cfg: [String: Any], status: JSONValue, devices: JSONValue, apps: [String] = []) throws -> [String:
        String]
    {
        let mock = MockDaemon { req in
            req.method == "status"
                ? .success(id: req.id, status)
                : req.method == "devices"
                    ? .success(id: req.id, devices) : .failure(id: req.id, code: "x", message: "x")
        }
        let dir = mock.dir
        try JSONSerialization.data(withJSONObject: cfg).write(to: dir.appendingPathComponent("config.json"))
        let r = runCLI(["doctor"], env: CLIEnv(paths: EarqPaths(supportDir: dir), appSearchPaths: apps))
        _ = mock
        let o = try #require(try JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
        #expect(r.exit == 0)
        var out: [String: String] = ["ok": "\(o["ok"] as! Bool)"]
        for c in o["checks"] as! [[String: Any]] { out[c["check"] as! String] = c["status"] as? String }
        return out
    }
    let devs: JSONValue = .object([
        "outputs": .array([.object(["uid": .string("DAC-1"), "name": .string("DAC"), "rate": .number(44100)])]),
        "apps": .array([.object(["bundle_id": .string("com.apple.Music")])]),
    ])
    let fake = tmpDir().appendingPathComponent("earqd.app")
    try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)

    let healthy = try doctor(
        ["output": ["device": "DAC-1"]],
        status: .object(["smappservice": .string("enabled"), "tcc": .string("granted")]), devices: devs)
    #expect(
        healthy["output_device"] == "ok" && healthy["smappservice"] == "ok" && healthy["tcc"] == "ok"
            && healthy["input_source"] == "ok")
    #expect(healthy["bundle_signing"] == "error" && healthy["ok"] == "false")  // no app installed in the search path

    let bad = try doctor(
        ["output": ["device": "GONE"]],
        status: .object(["smappservice": .string("requiresApproval"), "tcc": .string("denied")]), devices: devs,
        apps: [fake.path])
    #expect(bad["output_device"] == "error" && bad["tcc"] == "error" && bad["smappservice"] == "warn")
    #expect(bad["bundle_signing"] == "error")  // unsigned bundle fails codesign --verify

    let silent = try doctor([:], status: .object([:]), devices: devs)
    #expect(silent["output_device"] == "warn" && silent["tcc"] == "warn" && silent["smappservice"] == "warn")
}

@Test func perHeadphoneNestedProfilesAndFilter() throws {
    let dir = tmpDir()
    let st = ProfileStore(dir: dir)
    _ = try st.apply(
        name: "arya/main", json: Data(#"{"bands":[{"type":"peak","fc_hz":1000,"gain_db":-2,"q":3}]}"#.utf8))
    _ = try st.apply(name: "arya/warm", json: Data(#"{"tilt":{"db":-2,"exclude_mid":false}}"#.utf8))
    _ = try st.apply(name: "ar5000/main", json: Data(#"{"bands":[]}"#.utf8))

    #expect(st.listHeadphones() == ["ar5000", "arya"])
    #expect(try st.list(headphone: "arya").map(\.name) == ["arya/main", "arya/warm"])
    #expect(try st.list().map(\.name) == ["ar5000/main", "arya/main", "arya/warm"])
    #expect(st.resolve("main", activeHeadphone: "arya") == "arya/main")
    #expect(try st.load("arya/main").bands.count == 1)

    // CLI --headphone flag on autoeq import & profile list
    let sup = tmpDir()
    let fxPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/arya-organic-kr0mka.txt").path
    let imp = cli(["autoeq", "import", fxPath, "--headphone", "arya", "--name", "bass", "--up-to", "1000"], sup)
    #expect(imp.exit == 0 && imp.obj["name"] as? String == "arya/bass")
    let listed = cli(["profile", "list", "--headphone", "arya"], sup)
    #expect(listed.exit == 0 && (listed.obj["headphones"] as? [String]) == ["arya"])
}

@Test func versionWithoutDaemon() throws {
    let r = cli(["version"], tmpDir())
    #expect(r.exit == 0 && r.obj["cli"] as? String == EarqVersion.current && r.obj["daemon"] is NSNull)
    #expect(cli(["--version"], tmpDir()).obj["version"] as? String == EarqVersion.current)
}

@Test func hintsRankNarrowDroppedFiltersAndSkipBroadOnes() throws {
    let txt = """
        Preamp: -6 dB
        Filter 1: ON LSC Fc 105 Hz Gain 5.0 dB Q 0.70
        Filter 2: ON PK Fc 1836 Hz Gain 3.4 dB Q 2.45
        Filter 3: ON PK Fc 2962 Hz Gain -1.8 dB Q 4.74
        Filter 4: ON PK Fc 3583 Hz Gain 2.4 dB Q 6.00
        Filter 5: ON PK Fc 5055 Hz Gain -5.2 dB Q 3.20
        Filter 6: ON PK Fc 8700 Hz Gain 5.3 dB Q 0.47
        Filter 7: ON HSC Fc 10000 Hz Gain -3.0 dB Q 0.70
        """
    let r = AutoEq.makeProfile(name: "x", parsed: try AutoEq.parse(txt), source: "t", upTo: 1000)
    #expect(r.profile.bands.count == 1 && r.profile.hints?.count == 6)
    let (hs, skipped) = AutoEq.hints(r.profile)
    #expect(hs.map(\.band.fcHz) == [1836, 3583, 5055])  // 2962 merged into 3583 (within 1/3 oct, lower score)
    #expect(skipped.map(\.fcHz).sorted() == [8700, 10000])  // broad peak + shelf
    let peak = try #require(hs.first { $0.band.fcHz == 5055 })
    #expect(peak.kind == .peak && peak.audition.gainDb == -3 && peak.audition.q == 3.2)
    #expect(peak.fromHz < 5055 && peak.toHz > 5055 && log2(peak.toHz / peak.fromHz) >= 0.7)
    #expect(hs.first { $0.band.fcHz == 3583 }?.kind == .dip)

    // stored on import, preserved by apply, reported by the CLI
    let sup = tmpDir()
    let fx = sup.appendingPathComponent("f.txt"); try txt.write(to: fx, atomically: true, encoding: .utf8)
    #expect(
        cli(["autoeq", "import", fx.path, "--headphone", "ar5000", "--name", "main", "--up-to", "1000"], sup).exit == 0)
    #expect(cli(["profile", "apply", "ar5000/main", #"{"preamp_db":-6,"bands":[]}"#], sup).exit == 0)
    let out = cli(["profile", "hints", "ar5000/main", "--max", "2"], sup)
    #expect(out.exit == 0 && (out.obj["hints"] as? [[String: Any]])?.count == 2)
    #expect(cli(["profile", "hints", "ar5000/main", "--from", "9k", "--to", "2k"], sup).exit == 2)
}

// MARK: listener profile & training

private func trial(
    _ kind: FaultKind, gain: Double, hit: Bool, signal: Signal = .pinkThird, pulse: Bool = false,
    ops: Double = 0.12, reaction: Double = 700, answer: FaultKind? = nil, id: Int = 0
) -> Trial {
    let fc = 1500.0
    // stop `reaction` ms after the fault becomes audible (its onset), as the grader measures it
    let onset = fc / pow(2, Trial.spreadOctaves(signal: signal, q: 4))
    let stop = hit ? onset * pow(2, ops * reaction / 1000) : nil
    let fault: Fault = kind == .none ? .none : .band(fcHz: fc, gainDb: gain, q: 4)
    return Trial(
        runId: "run-\(id)", date: "2026-11-30T00:00:00Z", headphone: "h", profile: "h/main", signal: signal,
        pulse: pulse, ops: ops, fault: fault, fromHz: 1000, toHz: 2400, detected: hit,
        stopHz: kind == .none ? (hit ? 1800 : nil) : stop, reactionMs: kind == .none || !hit ? nil : reaction,
        answer: answer)
}

@Test func trialGradingUsesTheAudibleOnsetAndReactionWindow() {
    func g(_ fc: Double, _ stop: Double?, signal: Signal = .sine, q: Double = 4, from: Double = 1000) -> TrialOutcome {
        Trial.grade(fault: .band(fcHz: fc, gainDb: 9, q: q), fromHz: from, ops: 0.12, stopHz: stop, signal: signal)
            .outcome
    }
    // narrow fault in a sine: audible ~0.09 oct before fc; stop 0.6 s after fc -> reaction 0.6 + 0.75 s
    let spread = Trial.spreadOctaves(signal: .sine, q: 4)
    #expect(abs(spread - 0.09) < 0.01)
    let h = Trial.grade(
        fault: .band(fcHz: 1500, gainDb: 9, q: 4), fromHz: 1000, ops: 0.12, stopHz: 1500 * pow(2, 0.072))
    #expect(h.outcome == .hit && abs(h.reactionMs! - (600 + spread / 0.12 * 1000)) < 1e-6)
    #expect(g(1500, 1400) == .tooEarly)  // before the audible onset
    #expect(g(1500, 1500 * pow(2, 0.12 * 5)) == .tooLate)
    #expect(g(1500, nil) == .miss)
    #expect(g(1500, 1010) == .tooEarly)  // first 1.5 s: reacting to the start
    #expect(Trial.grade(fault: .none, fromHz: 1000, ops: 0.12, stopHz: 1700).outcome == .falseAlarm)
    #expect(Trial.grade(fault: .none, fromHz: 1000, ops: 0.12, stopHz: nil).outcome == .correctRejection)

    // Dogfood session 2 (window from 831 Hz, wide Q 2 faults in pink-oct): stops shortly before fc were real detections.
    #expect(g(1143, 1083, signal: .pinkOct, q: 2, from: 831) == .hit)  // run-20
    #expect(g(1378, 1268, signal: .pinkOct, q: 2, from: 831) == .hit)  // run-21
    #expect(g(1225, 1143, signal: .pinkOct, q: 2, from: 831) == .hit)  // run-19
    #expect(g(1225, 923, signal: .pinkOct, q: 2, from: 831) == .tooEarly)  // run-18: 1.3 s into the sweep
    // the same 0.08-octave-early stop with a narrow fault in a sine is still too early
    #expect(g(1143, 1083, signal: .sine, q: 8, from: 831) == .tooEarly)
    // wide/broad trials grade generously but do not feed reaction time
    var t = trial(.peak, gain: 12, hit: true, signal: .pinkOct)
    t.fault = .band(fcHz: 1500, gainDb: 12, q: 2)
    #expect(!t.isPrecise && trial(.peak, gain: 9, hit: true).isPrecise)
}

@Test func listenerSummaryLearnsReactionThresholdsAndBestStimulus() {
    var p = ListenerProfile()
    var i = 0
    func add(_ t: Trial) { var t = t; t.runId = "run-\(i)"; i += 1; p.trials.append(t) }
    for g in [9.0, 9.0, 6.0, 6.0, 3.0, 3.0, 3.0] {
        add(trial(.peak, gain: g, hit: g >= 6, reaction: g == 9 ? 600 : 800, answer: .peak))
    }
    for g in [-9.0, -9.0, -6.0, -6.0] {
        add(trial(.dip, gain: g, hit: g <= -9, signal: .warble, reaction: 900, answer: g <= -9 ? .dip : nil))
    }
    add(trial(.none, gain: 0, hit: false)); add(trial(.none, gain: 0, hit: true))
    let s = ListenerStats.summarize(p)
    #expect(abs((s.reactionMs ?? 0) - 800) < 1e-6)  // median of 600,600,800,800,900,900
    #expect(s.thresholdDb[.peak] == 6 && s.thresholdDb[.dip] == 9)
    #expect(s.falseAlarmRate == 0.5 && s.catchTrials == 2)
    #expect(s.identification == 1)
    #expect(s.best?.key == "pink-third@0.12")  // 4/7 beats warble's 2/4
    let pinkThird = s.stimuli.first { $0.key == "pink-third@0.12" }!
    #expect(pinkThird.trials == 7 && pinkThird.hits == 4)
    // after correcting with the listener's own 800 ms, the 800 ms hits localize exactly and the
    // 600 ms ones 0.2 s * 0.12 oct/s early: mean (0.024 + 0.024 + 0 + 0) / 4
    #expect(abs((pinkThird.meanErrorOct ?? 9) - 0.012) < 1e-9)
    let warble = s.stimuli.first { $0.key == "warble@0.12" }!
    #expect(abs((warble.meanErrorOct ?? 9) - 0.012) < 1e-9)  // 900 ms hits: 0.1 s late
    let j = ListenerStats.json(s)
    if case .object(let o) = j, case .object(let r)? = o["recommendations"] {
        #expect(r["reaction_ms"] == .number(800) && r["hunt_peaks_from_db"] == .number(6))
    } else {
        Issue.record("bad json")
    }
}

@Test func bestStimulusBreaksHitRateTiesByLocalizationError() {
    // equal hit rates (2 of 3); warble's hits land on the listener's reaction time, pink-third's do not
    var p = ListenerProfile()
    for (i, r) in [700.0, 700, 700].enumerated() {
        p.trials.append(trial(.peak, gain: 9, hit: i < 2, signal: .warble, reaction: r, id: i))
    }
    for (i, r) in [400.0, 1000, 700].enumerated() {
        p.trials.append(trial(.peak, gain: 9, hit: i < 2, signal: .pinkThird, reaction: r, id: 10 + i))
    }
    let s = ListenerStats.summarize(p, defaultReactionMs: 700)
    #expect(abs((s.reactionMs ?? 0) - 700) < 1e-6)  // median of 700, 700, 400, 1000
    let w = s.stimuli.first { $0.key == "warble@0.12" }!, pt = s.stimuli.first { $0.key == "pink-third@0.12" }!
    #expect(w.hitRate == pt.hitRate && (w.meanErrorOct ?? 9) < 1e-9 && abs((pt.meanErrorOct ?? 0) - 0.036) < 1e-9)
    #expect(s.best?.key == "warble@0.12")
}

private func quiz(_ kind: FaultKind, gain: Double, correct: Bool, id: Int) -> Trial {
    Trial(
        runId: "quiz-\(id)", date: "2026-11-30T00:00:00Z", headphone: "h", profile: "h/main", signal: .pinkOct,
        pulse: false, ops: 0, fault: .band(fcHz: 1260, gainDb: kind == .dip ? -gain : gain, q: 2), fromHz: 1260,
        toHz: 1260, detected: false, stopHz: nil, reactionMs: nil,
        answer: correct ? kind : (kind == .peak ? .dip : .peak),
        mode: .quiz)
}

@Test func trainingStartsWithAQuizLadderThenBlindSweeps() {
    let stim: [(signal: Signal, pulse: Bool)] = [(.pinkOct, false), (.pinkThird, false)]
    var p = ListenerProfile()
    // a novice starts with an obvious, wide, steady forced-choice round
    let first = ListenerStats.next(p, stimuli: stim, ops: 0.12)
    #expect(first.mode == .quiz && abs(first.gainDb) == 12 && first.q == 2 && first.signal == .pinkOct)
    // two right at 12 dB -> 8 dB for that kind; a wrong answer goes back up a rung
    p.trials = [quiz(.peak, gain: 12, correct: true, id: 1), quiz(.peak, gain: 12, correct: true, id: 2)]
    #expect(ListenerStats.rung(p.trials, success: \.correct) == 8)
    p.trials.append(quiz(.peak, gain: 8, correct: false, id: 3))
    #expect(ListenerStats.rung(p.trials, success: \.correct) == 12)
    // kinds look random, not alternating
    let kinds = (0..<8).map { ListenerStats.kind(for: $0) }
    #expect(Set(kinds).count == 2 && kinds != [.peak, .dip, .peak, .dip, .peak, .dip, .peak, .dip])
    // unanswered quiz rounds do not count
    p.trials.append(
        Trial(
            runId: "quiz-x", date: "", headphone: nil, profile: nil, signal: .pinkOct, pulse: false, ops: 0,
            fault: .band(fcHz: 1260, gainDb: -12, q: 2), fromHz: 1260, toHz: 1260, detected: false, stopHz: nil,
            reactionMs: nil, mode: .quiz))
    #expect(ListenerStats.summarize(p).quizTrials == 3)

    // Once both kinds are measured at the bottom of the ladder, move to blind sweeps.
    p.trials = quizDone()
    let s = ListenerStats.summarize(p)
    #expect(s.quizThresholdDb == [.peak: 1, .dip: 1])
    let hunt = ListenerStats.next(p, stimuli: stim, ops: 0.12)
    #expect(hunt.mode == .hunt && hunt.kind == .peak && hunt.gainDb == 12 && hunt.q == 2 && hunt.signal == .pinkOct)
    // quiz rounds never count as hunt trials
    #expect(s.trials == 0 && s.levels.isEmpty)
}

@Test(arguments: [1.0, 5.0]) func quizMeasuresEachKindBeforeGraduating(threshold: Double) throws {
    var p = ListenerProfile()
    for id in 0..<24 {
        let n = ListenerStats.next(p, stimuli: [], ops: 0.12)
        guard n.mode == .quiz else { break }
        let level = abs(n.gainDb)
        p.trials.append(quiz(n.kind, gain: level, correct: level >= threshold, id: id))
    }
    let next = ListenerStats.next(p, stimuli: [], ops: 0.12)
    #expect(next.mode == .hunt)
    #expect(next.quizThresholdDb == [.peak: threshold, .dip: threshold])
    #expect(p.trials.contains { abs($0.gainDb) == (threshold == 1 ? 1 : 3) })
    let dir = tmpDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try ListenerStore(url: EarqPaths(supportDir: dir).listenerURL).update { $0 = p }
    let steps = cli(["train", "next"], dir).obj["quiz_threshold_db"] as? [String: Double]
    let show = cli(["listener", "show"], dir).obj["quiz"] as? [String: Any]
    #expect(steps == ["peak": threshold, "dip": threshold])
    #expect(show?["threshold_db"] as? [String: Double] == steps)
}

@Test func trainingWindowsAvoidMeasuredFaultsAndEarGain() throws {
    var p = Profile(name: "h/main")
    #expect(AutoEq.trainingWindows(p).count == 2)  // flat: one low, one high window
    p.hints = [Band(id: "b5", type: .peak, fcHz: 1300, gainDb: -6, q: 3)]
    let ws = AutoEq.trainingWindows(p)
    #expect(!ws.isEmpty)
    for w in ws {
        #expect(!(w.fromHz < 1300 && w.toHz > 1300))  // never over the measured fault
        #expect(w.toHz <= 2500 || w.fromHz >= 3500)  // never in the ear-gain region
        #expect(w.maxDeviationDb <= 1.5)
    }
}

@Test func realFixturesHaveTrainingWindowsClearOfTheirNarrowFaults() throws {
    for name in ["aune-ar5000-kr0mka", "arya-organic-kr0mka"] {
        let r = AutoEq.makeProfile(name: "h/main", parsed: try AutoEq.parse(try fixture(name)), source: "t", upTo: 1000)
        let ws = AutoEq.trainingWindows(r.profile)
        #expect(!ws.isEmpty, "\(name) should have a training window")
        let faults = (r.profile.hints ?? []).filter { $0.type == .peak && $0.q >= 1 && abs($0.gainDb) >= 2 }
        for w in ws {
            // where an injected fault can land (2 s lead, 3 s tail at 0.12 oct/s)
            let lo = w.fromHz * pow(2, 0.24), hi = w.toHz / pow(2, 0.36)
            for b in faults {
                #expect(
                    !(lo < b.fcHz && hi > b.fcHz),
                    "\(name): window \(w.fromHz)-\(w.toHz) over \(b.fcHz) Hz \(b.gainDb) dB Q \(b.q)")
            }
        }
    }
}

@Test func listenerStoreRoundTripsAndCLIShowsAndResets() throws {
    let dir = tmpDir()
    let store = ListenerStore(url: EarqPaths(supportDir: dir).listenerURL)
    try store.update { $0.trials.append(trial(.peak, gain: 9, hit: true, id: 7)) }
    #expect(try store.load().trials.count == 1)
    let show = cli(["listener"], dir)
    #expect(show.exit == 0 && show.obj["trials"] as? Double == 1)
    #expect(cli(["listener", "reset"], dir).exit == 2)  // needs --yes
    #expect(cli(["listener", "reset", "--yes"], dir).exit == 0)
    #expect(try store.load().trials.isEmpty)
    let r = cli(["train", "result", "run-7"], dir)
    #expect(r.exit == 1 && r.obj["error"] as? String == "trial_not_found")
}

@Test func profilesRepoIgnoresTheLockFile() throws {
    let st = ProfileStore(dir: tmpDir())
    _ = try st.apply(name: "h/main", json: Data(#"{"bands":[]}"#.utf8))
    let ignore = try String(contentsOf: st.dir.appendingPathComponent(".gitignore"), encoding: .utf8)
    #expect(ignore.contains(".lock"))
}

@Test func oldDefaultStopChordMigratesToTheCurrentDefault() throws {
    let c = try JSONDecoder().decode(Config.self, from: Data(#"{"sweep":{"stop_hotkey":"ctrl+opt+cmd+x"}}"#.utf8))
    #expect(c.sweep.stopHotkey == Config.Sweep().stopHotkey)
    let custom = try JSONDecoder().decode(Config.self, from: Data(#"{"sweep":{"stop_hotkey":"cmd+;"}}"#.utf8))
    #expect(custom.sweep.stopHotkey == "cmd+;")
    #expect(hotkeyDisplay("cmd+'") == "⌘'" && hotkeyDisplay("ctrl+opt+space") == "⌃⌥Space")
}

@Test func oldHistoryIsRegradedByCurrentRules() {
    // session 2 run-20 as recorded under the old rules: stopped 0.08 oct before fc, so no reaction time
    let old = Trial(
        runId: "run-20", date: "", headphone: "h", profile: "h/main", signal: .pinkOct, pulse: false, ops: 0.12,
        fault: .band(fcHz: 1143, gainDb: -12, q: 2), fromHz: 831, toHz: 1909, detected: true, stopHz: 1083,
        reactionMs: nil, answer: .dip)
    #expect(!old.hit && old.regraded().hit && old.regraded().outcome == .hit)
    let s = ListenerStats.summarize(ListenerProfile(trials: [old]))
    #expect(s.levels[.dip]?.first?.hits == 1)
}

@Test func typedConfigKeepsTheSameJSONAndMigratesSentinels() throws {
    // directories: null and the old explicit default both mean "under the support dir"
    let legacy = try JSONDecoder().decode(
        Config.self,
        from: Data(
            #"{"profiles":{"dir":"~/Library/Application Support/earq/profiles"},"autoeq":{"cache_dir":"~/Library/Application Support/earq/autoeq-cache"}}"#
                .utf8))
    #expect(legacy.profiles.dir == nil && legacy.autoeq.cacheDir == nil)
    let support = tmpDir()
    #expect(EarqPaths(supportDir: support).profilesDir(legacy) == support.appendingPathComponent("profiles"))
    let custom = try JSONDecoder().decode(Config.self, from: Data(#"{"profiles":{"dir":"/tmp/p"}}"#.utf8))
    #expect(EarqPaths(supportDir: support).profilesDir(custom).path == "/tmp/p")
    // input.source: "system" is its own case, anything else is a bundle ID; both round-trip as strings
    let sys = try JSONDecoder().decode(Config.self, from: Data(#"{"input":{"source":"system"}}"#.utf8))
    #expect(sys.input.source == .system)
    let out = String(decoding: try JSONEncoder().encode(sys.input), as: UTF8.self)
    #expect(out == #"{"source":"system"}"#)
    // enums encode as their old strings
    let sweep = String(decoding: try JSONEncoder().encode(Config.Sweep(signal: .pinkOct)), as: UTF8.self)
    #expect(sweep.contains(#""signal":"pink-oct""#))
    #expect(try JSONDecoder().decode(Config.self, from: Data(#"{"log":{"level":"warning"}}"#.utf8)).log.level == .warn)
}

@Test func listenerJSONKeepsItsLayoutAndOldFilesLoad() throws {
    // an early 0.3.0 record: no mode, string outcome-less, dip stored with a negative gain
    let old =
        #"{"run_id":"run-1","date":"d","signal":"pink-oct","pulse":false,"ops":0.12,"kind":"dip","gain_db":-12,"q":2,"fc_hz":1143,"from_hz":831,"to_hz":1909,"detected":true,"stop_hz":1083,"answer":"dip"}"#
    let t = try JSONDecoder().decode(Trial.self, from: Data(old.utf8))
    #expect(
        t.mode == .hunt && t.fault == .band(fcHz: 1143, gainDb: -12, q: 2) && t.answer == .dip && t.signal == .pinkOct)
    let catchTrial =
        #"{"run_id":"run-2","date":"d","signal":"sine","pulse":false,"ops":0.12,"kind":"none","gain_db":0,"q":0,"from_hz":831,"to_hz":1909,"detected":false}"#
    #expect(try JSONDecoder().decode(Trial.self, from: Data(catchTrial.utf8)).fault == .none)
    // and encodes back to the same flat keys
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
    let again = String(decoding: try e.encode(t), as: UTF8.self)
    for key in [
        #""kind":"dip""#, #""gain_db":-12"#, #""fc_hz":1143"#, #""q":2"#, #""mode":"hunt""#, #""signal":"pink-oct""#,
    ] {
        #expect(again.contains(key), "\(key)")
    }
}

@Test func emptyStringsAreNotSentinels() throws {
    // band ids: omitted ones get the next free b<n>; an explicit "" is rejected, not silently renamed
    let p = try ProfileStore.parseInput(
        Data(
            #"{"bands":[{"id":"b1","type":"peak","fc_hz":100,"gain_db":1,"q":1},{"type":"peak","fc_hz":200,"gain_db":1,"q":1}]}"#
                .utf8),
        name: "x")
    #expect(p.bands.map(\.id) == ["b1", "b2"])
    #expect(throws: EarqError.self) {
        try ProfileStore.parseInput(
            Data(#"{"bands":[{"id":"","type":"peak","fc_hz":100,"gain_db":1,"q":1}]}"#.utf8), name: "x")
    }
    var bad = p; bad.bands[0].id = ""
    #expect(throws: EarqError.self) { try ProfileStore.normalize(bad) }
    // form_factor "" is the same as null: any
    let c = try JSONDecoder().decode(Config.self, from: Data(#"{"autoeq":{"form_factor":""}}"#.utf8))
    #expect(c.autoeq.formFactor == nil)
}

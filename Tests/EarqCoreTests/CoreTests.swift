import Testing
import Foundation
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
func cli(_ args: [String], _ dir: URL, stdin: String = "") -> (obj: [String: Any], raw: String, exit: Int32) {
    let r = runCLI(args, env: CLIEnv(paths: EarqPaths(supportDir: dir), readStdin: { Data(stdin.utf8) }))
    let o = (try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8))) as? [String: Any] ?? [:]
    return (o, r.stdout, r.exit)
}

// MARK: config regression

@Test func scaffold_config_null_regression() throws {
    for bad in [#"{"sweep":{"level_dbfs":null}}"#, #"{"switch":{"crossfade_ms":null}}"#,
                #"{"input":{"source":null}}"#, #"{"headroom":{"mode":null}}"#, #"{"profiles":{"dir":null}}"#,
                #"{"autoeq":{"cache_dir":null}}"#, #"{"log":{"level":null}}"#] {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(Config.self, from: Data(bad.utf8)) }
    }
    // nullable keys still accept null
    let c = try JSONDecoder().decode(Config.self, from: Data(#"{"slots":{"a":null},"output":{"device":null},"autoeq":{"form_factor":null}}"#.utf8))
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
    let text = "Preamp: -3 dB\nFilter 1: ON PK Fc 100 Hz Gain 1 dB Q 1\nChannel: L\nFilter 2: ON LSC 12dB Fc 100 Hz Gain 1 dB\nInclude: x.txt\nFilter 3: ON BP Fc 1000 Hz Gain 0 dB Q 1\n"
    do { _ = try AutoEq.parse(text); Issue.record("should throw") }
    catch let e as EarqError {
        #expect(e.code == "unsupported_directive")
        guard case .array(let lines)? = e.details["lines"] else { Issue.record("no lines"); return }
        let nums = lines.compactMap { v -> Int? in if case .object(let o) = v, case .number(let n)? = o["line"] { return Int(n) } else { return nil } }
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
    #expect(abs(b[0].fcHz - 100 * pow(10, 6.0 / 80)) < 1e-9)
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
    #expect(o["retained_response_above"] != nil && o["dropped_correction_below"] != nil)
    guard case .array(let dropped)? = o["dropped_bands"] else { return }
    #expect(dropped.count == 6)
    // full import keeps the file preamp
    #expect(AutoEq.makeProfile(name: "a", parsed: parsed, source: "s").profile.preampDb == -4.9)
}

// MARK: export

@Test func lossyExportGuard() throws {
    var p = AutoEq.makeProfile(name: "a", parsed: try AutoEq.parse(try fixture("aune-ar5000-kr0mka")), source: "s").profile
    let ex = try AutoEq.export(p, allowLossy: false)
    #expect(ex.text.hasPrefix("Preamp: -3.9 dB\nFilter 1: ON "))
    // round trip
    #expect(try AutoEq.parse(ex.text).filters.count == 10)
    p.tilt = Tilt(db: 1)
    p.bands[0].channel = .left
    do { _ = try AutoEq.export(p, allowLossy: false); Issue.record("should refuse") }
    catch let e as EarqError { #expect(e.code == "lossy_export") }
    let ok = try AutoEq.export(p, allowLossy: true)
    #expect(ok.lossy.count == 2)
}

// MARK: store

@Test func applyStableIdsRevLockAtomic() throws {
    let dir = tmpDir(); let st = ProfileStore(dir: dir.appendingPathComponent("profiles"))
    let j = #"{"preamp_db":-2,"bands":[{"type":"peak","fc_hz":3000,"gain_db":-3,"q":4},{"id":"b5","type":"peak","fc_hz":100,"gain_db":2,"q":1}]}"#
    let r = try st.apply(name: "p", json: Data(j.utf8))
    #expect(r.profile.bands.map(\.id) == ["b1", "b5"])
    #expect(r.profile.bands[0].channel == .both && r.profile.bands[0].enabled)
    #expect(r.profile.rev.count == 12 && r.previousRev == nil)
    // no temp files left behind
    #expect(try FileManager.default.contentsOfDirectory(atPath: st.dir.path) == ["p.json"])
    // same content -> same rev, unchanged
    let r2 = try st.apply(name: "p", json: Data(j.utf8), ifRev: r.profile.rev)
    #expect(r2.profile.rev == r.profile.rev && !r2.changed)
    // editing fc doesn't renumber
    let j2 = #"{"preamp_db":-2,"bands":[{"id":"b1","type":"peak","fc_hz":3100,"gain_db":-3,"q":4},{"id":"b5","type":"peak","fc_hz":100,"gain_db":2,"q":1}]}"#
    let r3 = try st.apply(name: "p", json: Data(j2.utf8), ifRev: r.profile.rev)
    #expect(r3.profile.rev != r.profile.rev && r3.profile.bands.map(\.id) == ["b1", "b5"])
    // stale rev
    do { _ = try st.apply(name: "p", json: Data(j.utf8), ifRev: r.profile.rev); Issue.record("should conflict") }
    catch let e as EarqError { #expect(e.code == "rev_mismatch" && e.details["current_rev"] == .string(r3.profile.rev)) }
    // lock
    let locked = #"{"locked":true,"bands":[]}"#
    _ = try st.apply(name: "p", json: Data(locked.utf8))
    do { _ = try st.apply(name: "p", json: Data(j.utf8)); Issue.record("should be locked") }
    catch let e as EarqError { #expect(e.code == "locked") }
    _ = try st.apply(name: "p", json: Data(j.utf8), unlock: true)
    #expect(try st.load("p").locked == false)
    #expect(try st.list().map(\.name) == ["p"])
}

@Test func applyValidation() throws {
    let st = ProfileStore(dir: tmpDir())
    for bad in [#"{"bands":[{"type":"peak","fc_hz":-1,"gain_db":1,"q":1}]}"#,
                #"{"bands":[{"type":"peak","fc_hz":30000,"gain_db":1,"q":1}]}"#,
                #"{"bands":[{"type":"peak","fc_hz":100,"gain_db":1,"q":0}]}"#,
                #"{"bands":[{"type":"wobble","fc_hz":100,"gain_db":1,"q":1}]}"#,
                #"{"bands":[{"id":"x","type":"peak","fc_hz":100,"gain_db":1,"q":1},{"id":"x","type":"peak","fc_hz":100,"gain_db":1,"q":1}]}"#,
                #"{"name":"other"}"#, "[]", "nope"] {
        #expect(throws: EarqError.self) { try st.apply(name: "v", json: Data(bad.utf8)) }
    }
    #expect(throws: EarqError.self) { try st.apply(name: "../evil", json: Data("{}".utf8)) }
    #expect(throws: EarqError.self) { try st.apply(name: "new", json: Data("{}".utf8), ifRev: "abc") }
    #expect(try st.list().isEmpty)
}

@Test func importOverwriteAndLockGuards() throws {
    let st = ProfileStore(dir: tmpDir())
    let p = AutoEq.makeProfile(name: "x", parsed: try AutoEq.parse(try fixture("arya-organic-kr0mka")), source: "s").profile
    _ = try st.create(p, overwrite: false)
    #expect(throws: EarqError.self) { try st.create(p, overwrite: false) }
    _ = try st.create(p, overwrite: true)
    var l = try st.load("x"); l.locked = true
    _ = try st.apply(name: "x", json: JSONEncoder().encode(l), unlock: true)
    do { _ = try st.create(p, overwrite: true); Issue.record("locked") } catch let e as EarqError { #expect(e.code == "locked") }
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
    for (path, f) in [("kr0mka/over-ear/HIFIMAN Arya Organic", "arya-organic-kr0mka"), ("kr0mka/over-ear/AUNE AR5000", "aune-ar5000-kr0mka")] {
        let dir = d.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try fixture(f).write(to: dir.appendingPathComponent("\(path.split(separator: "/").last!) ParametricEQ.txt"), atomically: true, encoding: .utf8)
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
    do { _ = try AutoEq.resolve("HIFIMAN Arya Organic", measurer: nil, entries: idx, measurers: [], formFactor: nil)
         Issue.record("ambiguous") }
    catch let e as EarqError { #expect(e.code == "ambiguous" && e.details["choices"] != nil) }
    let e = try AutoEq.resolve("HIFIMAN Arya Organic", measurer: "kr0mka", entries: idx, measurers: [], formFactor: nil)
    #expect(try AutoEq.parse(try AutoEq.fetchParametric(e, from: src)).preamp == -4.9)
    #expect(throws: EarqError.self) { try AutoEq.resolve("zzz", measurer: nil, entries: idx, measurers: [], formFactor: nil) }
}

// MARK: CLI end to end (offline)

@Test func cliOfflineFlow() throws {
    let dir = tmpDir()
    let clone = try makeClone()
    try JSONSerialization.data(withJSONObject: ["autoeq": ["source": clone.path]]).write(to: dir.appendingPathComponent("config.json"))

    var r = cli(["profile", "list"], dir)
    #expect(r.exit == 0 && (r.obj["profiles"] as? [Any])?.isEmpty == true)

    r = cli(["autoeq", "search", "arya"], dir)
    #expect(r.exit == 0 && r.obj["count"] as? Int == 2)

    r = cli(["autoeq", "import", "HIFIMAN Arya Organic", "--name", "arya"], dir)
    #expect(r.exit == 1 && r.obj["error"] as? String == "ambiguous")

    r = cli(["autoeq", "import", "HIFIMAN Arya Organic", "--measurer", "kr0mka", "--name", "arya", "--up-to", "1k"], dir)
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
    #expect(r.obj["format"] as? String == "autoeq-parametric-eq" && (r.obj["text"] as? String)?.hasPrefix("Preamp") == true)
    r = cli(["profile", "export", "ar", "--raw"], dir)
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
    r = cli([], dir)
    #expect(r.exit == 2)
    r = cli(["--help"], dir)
    #expect(r.exit == 0 && r.obj["usage"] != nil)
}

@Test func daemonBoundCommandsFailFast() throws {
    let dir = tmpDir()
    for args in [["status"], ["devices"], ["use", "a"], ["slots", "--a", "x"], ["config"], ["config", "log.level", "debug"],
                 ["tone", "stop"], ["tone", "status"], ["tone", "mark", "peak"],
                 ["tone", "sweep", "--from", "800", "--to", "4.5k"], ["tone", "audition", "--at", "3k"]] {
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

@Test func ipcRoundTripAgainstMockDaemon() throws {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("eq\(UUID().uuidString.prefix(6))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let path = dir.appendingPathComponent("earqd.sock").path
    let srv = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { p in for (i, b) in path.utf8.enumerated() { p[i] = b }; p[path.utf8.count] = 0 }
    let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(srv, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    #expect(rc == 0); listen(srv, 4)
    DispatchQueue.global().async {
        while true {
            let c = accept(srv, nil, nil); if c < 0 { return }
            var buf = [UInt8](repeating: 0, count: 8192); var data = Data()
            while !data.contains(10) { let n = read(c, &buf, buf.count); if n <= 0 { break }; data.append(contentsOf: buf[0..<n]) }
            let req = try? JSONDecoder().decode(IPCRequest.self, from: data)
            let resp: IPCResponse = req?.method == "use"
                ? .failure(id: req!.id, code: "no_slot", message: "slot empty")
                : .success(id: req?.id ?? "", .object(["method": .string(req?.method ?? "?"), "params": .object(req?.params ?? [:])]))
            var out = (try? JSONEncoder().encode(resp)) ?? Data(); out.append(10)
            _ = out.withUnsafeBytes { write(c, $0.baseAddress, out.count) }
            close(c)
        }
    }
    defer { close(srv); try? FileManager.default.removeItem(at: dir) }
    let client = IPCClient(socketPath: path)
    let res = try client.call("tone.sweep", ["from_hz": .number(800)])
    #expect(res == .object(["method": .string("tone.sweep"), "params": .object(["from_hz": .number(800)])]))
    do { _ = try client.call("use"); Issue.record("expected error") }
    catch let e as EarqError { #expect(e.code == "no_slot" && e.message == "slot empty") }
    // CLI through the same socket
    let r = cli(["tone", "mark", "dip"], dir)
    #expect(r.exit == 0 && r.obj["method"] as? String == "tone.mark")
    let r2 = cli(["use", "detach"], dir)
    #expect(r2.exit == 1 && r2.obj["error"] as? String == "no_slot")
    let r3 = cli(["profile", "apply", "z", #"{"bands":[]}"#], dir)
    #expect(r3.obj["active"] as? Bool == true)
}

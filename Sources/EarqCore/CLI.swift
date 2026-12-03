import Foundation

/// The earq command dispatcher. `Sources/earq/main.swift` is a thin wrapper so tests can drive it in-process.
public struct CLIResult: Equatable { public var stdout: String; public var exit: Int32 }

public struct CLIEnv {
    public var paths: EarqPaths
    public var readStdin: () -> Data
    public var download: (String) throws -> String
    /// Where `doctor` looks for the earqd app bundle.
    public var appSearchPaths: [String]
    public init(
        paths: EarqPaths = EarqPaths(),
        readStdin: @escaping () -> Data = { FileHandle.standardInput.readDataToEndOfFile() },
        download: @escaping (String) throws -> String = AutoEq.download,
        appSearchPaths: [String]? = nil
    ) {
        self.paths = paths; self.readStdin = readStdin; self.download = download
        self.appSearchPaths =
            appSearchPaths ?? [
                "/Applications/earqd.app",
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/earqd.app").path,
            ]
    }
}

struct Args {
    var pos: [String] = []
    var opts: [String: String] = [:]
    var flags: Set<String> = []

    /// Strict: only `opts` (take a value) and `flags` (take none) are accepted; anything else is a usage error.
    init(_ a: [String], opts allowedOpts: Set<String> = [], flags allowedFlags: Set<String> = [], maxPos: Int = 0)
        throws
    {
        var i = 0
        while i < a.count {
            let t = a[i]
            if t.hasPrefix("--") && t.count > 2 {
                var k = String(t.dropFirst(2)); var v: String?
                if let eq = k.firstIndex(of: "=") { v = String(k[k.index(after: eq)...]); k = String(k[..<eq]) }
                if allowedFlags.contains(k) {
                    guard v == nil else { throw EarqError("usage", "--\(k) does not take a value") }
                    flags.insert(k)
                } else if allowedOpts.contains(k) {
                    if v == nil {
                        guard i + 1 < a.count, !a[i + 1].hasPrefix("--") else {
                            throw EarqError("usage", "--\(k) requires a value")
                        }
                        v = a[i + 1]; i += 1
                    }
                    guard opts[k] == nil else { throw EarqError("usage", "--\(k) given more than once") }
                    opts[k] = v
                } else {
                    throw EarqError("usage", "unknown option --\(k)")
                }
            } else {
                pos.append(t)
            }
            i += 1
        }
        if pos.count > maxPos { throw EarqError("usage", "unexpected argument \(pos[maxPos])") }
    }
    func num(_ k: String) throws -> Double? {
        guard let s = opts[k] else { return nil }
        guard let d = Double(s), d.isFinite else { throw EarqError("usage", "--\(k) must be a number, got \(s)") }
        return d
    }
    /// `--k` as a whole number in `range`, checked before conversion so huge or fractional input
    /// is a usage error rather than a trap.
    func int(_ k: String, range: ClosedRange<Int>) throws -> Int? {
        guard let s = opts[k] else { return nil }
        guard let d = Double(s), d.isFinite, d == d.rounded(), d >= Double(range.lowerBound),
            d <= Double(range.upperBound), abs(d) < 0x1p63
        else {
            throw EarqError(
                "usage", "--\(k) must be a whole number in \(range.lowerBound)…\(range.upperBound), got \(s)")
        }
        return Int(d)
    }
    func hz(_ k: String) throws -> Double? {
        guard let s = opts[k] else { return nil }
        guard let d = ProfileStore.parseHz(s) else { throw EarqError("usage", "--\(k) must be a frequency, got \(s)") }
        return d
    }
    func choice(_ k: String, _ allowed: [String]) throws -> String? {
        guard let s = opts[k] else { return nil }
        guard allowed.contains(s) else {
            throw EarqError("usage", "--\(k) must be one of \(allowed.joined(separator: "|"))")
        }
        return s
    }
    /// `--k` as one of a closed set of values.
    func pick<E: RawRepresentable & CaseIterable & Equatable>(_ k: String, _ allowed: [E] = Array(E.allCases)) throws
        -> E? where E.RawValue == String
    {
        try choice(k, allowed.map(\.rawValue)).flatMap(E.init(rawValue:))
    }
}

public func jsonValue<T: Encodable>(_ v: T) -> JSONValue {
    (try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(v))) ?? .null
}

/// A result printed as JSON; output that cannot be encoded (a non-finite number) is an internal error,
/// never an empty object.
func renderResult(_ v: JSONValue, exit: Int32 = 0) -> CLIResult {
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if let d = try? e.encode(v) { return CLIResult(stdout: String(decoding: d, as: UTF8.self) + "\n", exit: exit) }
    let err: JSONValue = .object([
        "error": .string("internal"), "message": .string("result could not be encoded as JSON (non-finite number)"),
    ])
    return CLIResult(stdout: String(decoding: (try? e.encode(err)) ?? Data(), as: UTF8.self) + "\n", exit: 1)
}

public func runCLI(_ argv: [String], env: CLIEnv = CLIEnv()) -> CLIResult {
    do {
        return renderResult(try dispatch(argv, env))
    } catch let r as RawOutput {
        return CLIResult(stdout: r.text, exit: 0)
    } catch let e as EarqError {
        var o = e.details
        o["error"] = .string(e.code); o["message"] = .string(e.message)
        return renderResult(.object(o), exit: e.code == "usage" ? 2 : 1)
    } catch {
        return renderResult(.object(["error": .string("internal"), "message": .string("\(error)")]), exit: 1)
    }
}

private func dispatch(_ argv: [String], _ env: CLIEnv) throws -> JSONValue {
    guard let cmd = argv.first else { return try Commands.help([]) }
    if cmd == "--version" || cmd == "-V" { return try dispatch(["version"], env) }
    if cmd == "--help" || cmd == "-h" {
        return try Commands.help(Array(argv.dropFirst()).filter { !$0.hasPrefix("-") })
    }
    // `earq <command...> --help` describes that command (or group) instead of running it.
    if argv.contains("--help") || argv.contains("-h") {
        let words = Array(argv.prefix { !$0.hasPrefix("-") })
        if let s = Commands.match(words) {
            // unknown options are still usage errors (required ones are not: this is a help request)
            let rest = argv.dropFirst(s.path.count).filter { $0 != "--help" && $0 != "-h" }
            _ = try Args(Array(rest), opts: s.optionNames, flags: s.flagNames, maxPos: s.maxPositional)
            return Commands.json(s)
        }
        for count in stride(from: words.count, through: 1, by: -1) {
            let path = Array(words.prefix(count))
            if Commands.all.contains(where: { $0.path.starts(with: path) }) { return try Commands.help(path) }
        }
        return try Commands.help(Array(words.prefix(1)))
    }
    if cmd == "help" { return try Commands.help(try Commands.args(["help"], Array(argv.dropFirst())).pos) }
    if cmd == "version" {
        _ = try Commands.args(["version"], Array(argv.dropFirst()))
        let daemon: JSONValue
        if case .object(let o)? = try? IPCClient(socketPath: env.paths.socketURL.path).call("ping", timeout: 2),
            let v = o["version"]
        {
            daemon = v
        } else {
            daemon = .null
        }
        return .object(["version": .string(EarqVersion.current), "cli": .string(EarqVersion.current), "daemon": daemon])
    }
    if cmd == "skill" { return try skillCmd(Array(argv.dropFirst()), env) }
    let rest = Array(argv.dropFirst())
    let client = IPCClient(socketPath: env.paths.socketURL.path)
    switch cmd {
    case "status":
        _ = try Commands.args(["status"], rest)
        return try client.call("status")
    case "devices":
        _ = try Commands.args(["devices"], rest)
        return try client.call("devices")
    case "doctor":
        _ = try Commands.args(["doctor"], rest)
        return try doctor(env, client)
    case "headphone":
        let a = try Commands.args(["headphone"], rest)
        if let h = a.pos.first {
            return try client.call("headphone", ["name": h == "none" ? .null : .string(h)])
        }
        do { return try client.call("headphone") } catch let e as EarqError where e.code == "daemon_not_running" {
            let (st, cfg) = try store(env)
            return .object([
                "headphone": cfg.headphone.map { .string($0) } ?? .null,
                "headphones": jsonValue(cfg.headphones),
                "available": .array(st.listHeadphones().map { .string($0) }),
                "slots": jsonValue(cfg.slots),
            ])
        }
    case "use":
        let a = try Commands.args(["use"], rest)
        return try client.call("use", ["state": .string(a.pos[0] == "detach" ? "detached" : a.pos[0])])
    case "slots":
        let a = try Commands.args(["slots"], rest)
        var p: [String: JSONValue] = [:]
        if let x = a.opts["a"] { p["a"] = .string(x) }
        if let x = a.opts["b"] { p["b"] = .string(x) }
        return try client.call("slots", p)
    case "config":
        let a = try Commands.args(["config"], rest)
        var p: [String: JSONValue] = [:]
        if a.pos.count >= 1 { p["key"] = .string(a.pos[0]) }
        if a.pos.count == 2 {
            p["value"] = (try? JSONDecoder().decode(JSONValue.self, from: Data(a.pos[1].utf8))) ?? .string(a.pos[1])
        }
        return try client.call("config", p)
    case "profile": return try profileCmd(rest, env, client)
    case "autoeq": return try autoeqCmd(rest, env)
    case "tone": return try toneCmd(rest, client)
    case "train": return try trainCmd(rest, env, client)
    case "listener": return try listenerCmd(rest, env, client)
    default: throw EarqError("usage", "unknown command \(cmd); run `earq help`")
    }
}

private func store(_ env: CLIEnv) throws -> (ProfileStore, Config) {
    let c = try env.paths.loadConfig()
    return (ProfileStore(dir: env.paths.profilesDir(c)), c)
}

// MARK: profile

private func profileCmd(_ argv: [String], _ env: CLIEnv, _ client: IPCClient) throws -> JSONValue {
    guard let sub = argv.first else { throw EarqError("usage", "profile needs a subcommand; run `earq help profile`") }
    let a = try Commands.args(["profile", sub], Array(argv.dropFirst()))
    let (st, cfg) = try store(env)
    func name(forWrite: Bool = false) throws -> String {
        guard let raw = a.pos.first else { throw EarqError("usage", "profile \(sub) <name>") }
        if forWrite, let h = a.opts["headphone"], !raw.contains("/") { return "\(h)/\(raw)" }
        return forWrite ? raw : st.resolve(raw, activeHeadphone: cfg.headphone)
    }
    switch sub {
    case "list":
        return .object([
            "profiles": .array(try st.list(headphone: a.opts["headphone"]).map { jsonValue($0) }),
            "headphones": .array(st.listHeadphones().map { .string($0) }),
            "active_headphone": cfg.headphone.map { .string($0) } ?? .null,
            "dir": .string(st.dir.path),
        ])
    case "show":
        var p = try st.load(try name()); p.bands.sort { $0.fcHz < $1.fcHz }
        return jsonValue(p)
    case "apply":
        let n = try name(forWrite: true)
        let input: Data
        if a.pos.count >= 2, a.pos[1] != "-" {
            let s = a.pos[1]
            input =
                s.trimmingCharacters(in: .whitespaces).hasPrefix("{")
                ? Data(s.utf8)
                : (try? Data(contentsOf: URL(fileURLWithPath: s))) ?? Data(s.utf8)
        } else {
            input = env.readStdin()
        }
        let r = try st.apply(name: n, json: input, ifRev: a.opts["if-rev"], unlock: a.flags.contains("unlock"))
        return .object(profileWriteReport(r, name: n, saved: true, client: client))
    case "simplify":
        let n = try name()
        let maxError = try a.num("max-error-db") ?? 0.5, within = try a.num("within-octaves") ?? 0.33
        guard maxError > 0, within > 0 else {
            throw EarqError("usage", "--max-error-db and --within-octaves must be positive")
        }
        let original = try st.load(n)
        guard !original.locked else { throw EarqError("locked", "profile \(n) is locked") }
        if let want = a.opts["if-rev"], want != original.rev {
            throw EarqError(
                "rev_mismatch", "expected rev \(want) but profile is at \(original.rev)",
                details: ["current_rev": .string(original.rev)])
        }
        var p = try ProfileStore.normalize(original)
        let merges = ProfileStore.simplify(&p, maxError: maxError, withinOctaves: within)
        let dryRun = a.flags.contains("dry-run"), save = !dryRun && !merges.isEmpty
        if !merges.isEmpty {
            p.name = n
            p = try ProfileStore.normalize(p)
        }
        var r = ProfileStore.ApplyResult(profile: p, previousRev: original.rev, changed: !merges.isEmpty)
        if save {
            r = try st.apply(name: n, json: JSONEncoder().encode(p), ifRev: original.rev)
        }
        var report = profileWriteReport(r, name: n, saved: save, client: client)
        report["dry_run"] = .bool(dryRun)
        report["merges"] = jsonValue(merges)
        return .object(report)
    case "export":
        let p = try st.load(try name())
        let ex = try AutoEq.export(p, allowLossy: a.flags.contains("allow-lossy") || a.flags.contains("flatten"))
        if a.flags.contains("raw") { throw RawOutput(text: ex.text) }
        return .object([
            "format": .string("autoeq-parametric-eq"), "text": .string(ex.text),
            "lossy": .array(ex.lossy.map { .string($0) }),
        ])
    case "hints":
        let p = try st.load(try name())
        let lo = try a.hz("from") ?? 800, hi = try a.hz("to") ?? 16000
        guard lo < hi else { throw EarqError("usage", "--from must be below --to") }
        let maxN = try a.int("max", range: 1...1000) ?? 4
        let (hs, skipped) = AutoEq.hints(p, minQ: try a.num("min-q") ?? 2, max: maxN, range: lo...hi)
        let ops = cfg.sweep.octavesPerSecond
        return .object([
            "name": .string(p.name),
            "source": p.source.map { .string($0) } ?? .null,
            "hints": .array(
                hs.map { h in
                    .object([
                        "kind": .string(h.kind.rawValue), "fc_hz": .number(h.band.fcHz),
                        "gain_db": .number(h.band.gainDb),
                        "q": .number(h.band.q),
                        "from_hz": .number(h.fromHz), "to_hz": .number(h.toHz),
                        "sweep_seconds": .number(log2(h.toHz / h.fromHz) / ops),
                        "audition_band": jsonValue(h.audition),
                    ])
                }),
            "skipped": .array(
                skipped.map {
                    .object([
                        "type": .string($0.type.rawValue), "fc_hz": .number($0.fcHz),
                        "gain_db": .number($0.gainDb), "q": .number($0.q),
                    ])
                }),
            "fallback": hs.isEmpty ? .string("no narrow measurement hints: use the default chunks") : .null,
            "note": .string("hints come from a different head and rig; they say where to look, not what to fix"),
        ])
    case "curve":
        let p = try st.load(try name())
        var fs: [Double] = [60, 200, 1000, 3000, 8000, 16000]
        if let at = a.opts["at"] {
            fs = try at.split(separator: ",").map {
                guard let f = ProfileStore.parseHz(String($0)) else { throw EarqError("usage", "bad frequency \($0)") }
                return f
            }
        }
        let c = ProfileStore.curve(p, at: fs)
        return .object([
            "name": .string(p.name), "rev": .string(p.rev), "preamp_db": .number(p.preampDb),
            "points": .array(
                c.points.map {
                    .object(["hz": .number($0.hz), "left_db": .number($0.left), "right_db": .number($0.right)])
                }),
            "peak_left_db": .number(c.peakLeft), "peak_right_db": .number(c.peakRight),
            "peak_boost_db": .number(c.peakBoostDb), "steady_state_preamp_db": .number(c.steadyStatePreampDb),
            "reference_rate_hz": .number(EQMath.referenceRate),
            "warning": c.warning.map { .string($0) } ?? .null,
        ])
    default: throw EarqError("usage", "unknown profile subcommand \(sub)")
    }
}

private func profileWriteReport(
    _ r: ProfileStore.ApplyResult, name: String, saved: Bool, client: IPCClient
) -> [String: JSONValue] {
    let curve = ProfileStore.curve(r.profile, at: [])
    var o: [String: JSONValue] = [
        "saved": .bool(saved), "name": .string(name), "rev": .string(r.profile.rev),
        "previous_rev": r.previousRev.map { .string($0) } ?? .null, "changed": .bool(r.changed),
        "peak_boost_db": .number(curve.peakBoostDb), "steady_state_preamp_db": .number(curve.steadyStatePreampDb),
        "warnings": .array(curve.warning.map { [.string($0)] } ?? []), "active": .null,
    ]
    if saved && r.changed {
        // A bare reload acknowledgement means saved only, not active.
        do {
            let res = try client.call("profile.reload", ["name": .string(name), "rev": .string(r.profile.rev)])
            if case .object(let ro) = res {
                o["active"] = .bool(ro["active"] == .bool(true))
            } else {
                o["active"] = .bool(false)
            }
            o["daemon"] = res
        } catch let e as EarqError {
            o["active"] = .bool(false)
            o["daemon"] = .string(e.code == "daemon_not_running" ? "not_running" : "\(e.code): \(e.message)")
        } catch {
            o["active"] = .bool(false); o["daemon"] = .string("\(error)")
        }
    }
    return o
}

/// `profile export --raw` prints plain text rather than JSON.
struct RawOutput: Error { var text: String }

// MARK: autoeq

private func autoeqCmd(_ argv: [String], _ env: CLIEnv) throws -> JSONValue {
    guard let sub = argv.first else { throw EarqError("usage", "autoeq needs a subcommand; run `earq help autoeq`") }
    let a = try Commands.args(["autoeq", sub], Array(argv.dropFirst()))
    let (st, cfg) = try store(env)
    let src = AutoEq.Source(base: cfg.autoeq.source, cacheDir: env.paths.cacheDir(cfg), download: env.download)
    switch sub {
    case "search":
        guard a.pos.count >= 1 else { throw EarqError("usage", "autoeq search <query>") }
        let hits = AutoEq.search(
            a.pos.joined(separator: " "), in: try AutoEq.loadIndex(src),
            measurers: cfg.autoeq.measurers, formFactor: cfg.autoeq.formFactor,
            measurer: a.opts["measurer"])
        return .object(["matches": .array(hits.map { jsonValue($0) }), "count": .number(Double(hits.count))])
    case "import":
        guard let input = a.pos.first else {
            throw EarqError("usage", "autoeq import <name-or-file-or-url> --name <profile>")
        }
        guard let rawName = a.opts["name"] else { throw EarqError("usage", "--name <profile> is required") }
        let pname =
            (a.opts["headphone"] != nil && !rawName.contains("/")) ? "\(a.opts["headphone"]!)/\(rawName)" : rawName
        let upTo = try a.hz("up-to")
        // fail early, before any network
        if st.exists(pname) {
            if (try? st.load(pname))?.locked == true { throw EarqError("locked", "profile \(pname) is locked") }
            if !a.flags.contains("overwrite") {
                throw EarqError("profile_exists", "profile \(pname) exists; pass --overwrite")
            }
        }
        let text: String, source: String
        if input.hasPrefix("http://") || input.hasPrefix("https://") {
            text = try AutoEq.fetchCached(
                input, cacheFile: AutoEq.urlCacheFile(input, cacheDir: env.paths.cacheDir(cfg)),
                download: env.download)
            source = "url: \(input)"
        } else if FileManager.default.fileExists(atPath: EarqPaths.expand(input)) {
            let p = EarqPaths.expand(input)
            guard let s = try? String(contentsOfFile: p, encoding: .utf8) else {
                throw EarqError("fetch_failed", "cannot read \(p)")
            }
            text = s; source = "file: \(p)"
        } else {
            let e = try AutoEq.resolve(
                input, measurer: a.opts["measurer"], entries: try AutoEq.loadIndex(src),
                measurers: cfg.autoeq.measurers, formFactor: cfg.autoeq.formFactor)
            text = try AutoEq.fetchParametric(e, from: src)
            source = "autoeq: measurer \(e.measurer); headphone \(e.name); from \(src.base)/\(e.path)"
        }
        let r = AutoEq.makeProfile(name: pname, parsed: try AutoEq.parse(text), source: source, upTo: upTo)
        let saved = try st.create(r.profile, overwrite: a.flags.contains("overwrite"))
        let c = ProfileStore.curve(saved, at: [])
        var o: [String: JSONValue] = [
            "imported": .bool(true), "name": .string(pname), "rev": .string(saved.rev),
            "preamp_db": .number(saved.preampDb), "bands": .number(Double(saved.bands.count)),
            "source": .string(source), "peak_boost_db": .number(c.peakBoostDb),
            "warnings": .array(c.warning.map { [.string($0)] } ?? []),
        ]
        if let u = r.upTo { o["up_to"] = u }
        return .object(o)
    default: throw EarqError("usage", "unknown autoeq subcommand \(sub)")
    }
}

// MARK: skill (built into the CLI so it always matches this version)

/// The `description:` line of the built-in skill's frontmatter.
func skillDescription() -> String {
    SkillText.setup.split(separator: "\n").first { $0.hasPrefix("description:") }
        .map { String($0.dropFirst("description:".count)).trimmingCharacters(in: .whitespaces) }
        ?? "earq headphone EQ setup"
}

/// Stub installed into agent skill folders. It never changes between versions: it defers to `earq skill`.
func skillStub() -> String {
    """
    ---
    name: earq-setup
    description: \(skillDescription())
    ---

    # earq setup

    The full instructions are built into the earq CLI, so they always match the installed version.

    1. Run `earq skill` and follow the instructions it prints exactly.
    2. Run `earq help` for every command and option as JSON (`earq <command> --help` for one).

    If `earq` is not found, the earq app is not installed: ask the user to install earq
    (https://github.com/martintrojer/earq) and run its `install.sh`.

    """
}

private func skillCmd(_ argv: [String], _ env: CLIEnv) throws -> JSONValue {
    if argv.first == "install" {
        let a = try Commands.args(["skill", "install"], Array(argv.dropFirst()))
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dirs =
            a.opts["dir"].map { [URL(fileURLWithPath: EarqPaths.expand($0))] }
            ?? [home.appendingPathComponent(".agents/skills"), home.appendingPathComponent(".claude/skills")]
        var written: [JSONValue] = []
        for d in dirs {
            let dir = d.appendingPathComponent("earq-setup")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("SKILL.md")
            try Data(skillStub().utf8).write(to: file, options: .atomic)
            written.append(.string(file.path))
        }
        return .object([
            "installed": .array(written),
            "note": .string("the stub defers to `earq skill`, so updating earq updates the instructions"),
        ])
    }
    let a = try Commands.args(["skill"], argv)
    if a.flags.contains("json") {
        return .object([
            "name": .string("earq-setup"), "version": .string(EarqVersion.current), "text": .string(SkillText.setup),
        ])
    }
    throw RawOutput(text: SkillText.setup)
}

// MARK: training ("EQ school") and the listener profile

private let trainingStimuli: [(signal: Signal, pulse: Bool)] =
    [(.pinkOct, false), (.pinkThird, false), (.warble, false), (.pinkThird, true)]

/// "cmd+'" -> "⌘'" for messages to the user.
func hotkeyDisplay(_ spec: String) -> String {
    let mods = [
        "ctrl": "⌃", "control": "⌃", "opt": "⌥", "option": "⌥", "alt": "⌥", "shift": "⇧", "cmd": "⌘", "command": "⌘",
    ]
    let parts = spec.split(separator: "+").map(String.init)
    guard let key = parts.last else { return spec }
    let names = ["escape": "Esc", "esc": "Esc", "space": "Space", "quote": "'", "semicolon": ";"]
    return parts.dropLast().map { mods[$0.lowercased()] ?? $0 }.joined() + (names[key.lowercased()] ?? key.uppercased())
}

private func trainingProfile(_ a: Args, _ st: ProfileStore, _ cfg: Config) throws -> Profile {
    guard let raw = a.pos.first ?? cfg.slots.a else {
        throw EarqError("usage", "name a profile (or assign slot A): earq train <sub> <headphone>/<profile>")
    }
    // The store name (file name) identifies the profile; the body's "name" goes stale on a copy or rename.
    let name = st.resolve(raw, activeHeadphone: cfg.headphone)
    var p = try st.load(name)
    p.name = name
    return p
}

private func reveal(_ raw: Trial) -> JSONValue {
    let t = raw.regraded()
    var o: [String: JSONValue] = [
        "run_id": .string(t.runId), "kind": .string(t.kind.rawValue), "gain_db": .number(t.gainDb), "q": .number(t.q),
        "signal": .string(t.signal.rawValue), "pulse": .bool(t.pulse), "octaves_per_second": .number(t.ops),
        "fc_hz": t.fcHz.map { .number($0) } ?? .null, "stopped": .bool(t.detected),
        "stop_hz": t.stopHz.map { .number($0) } ?? .null, "reaction_ms": t.reactionMs.map { .number($0) } ?? .null,
        "hit": .bool(t.hit), "answer": t.answer.map { .string($0.rawValue) } ?? .null,
    ]
    o["mode"] = .string(t.mode.rawValue)
    if let q = t.quizOutcome {
        o["result"] = .string(q.rawValue)
    } else {
        o["result"] = .string((t.outcome ?? .miss).rawValue)  // regraded() always sets it
        o["direction"] = .string(t.isDownward ? SweepDirection.down.rawValue : SweepDirection.up.rawValue)
        if let onset = t.onsetHz { o["audible_from_hz"] = .number(onset) }
    }
    if let ans = t.answer { o["named_correctly"] = .bool(ans == t.kind) }
    return .object(o)
}

private func findTrial(_ env: CLIEnv, _ runId: String) throws -> Trial {
    guard let t = try ListenerStore(url: env.paths.listenerURL).load().trials.last(where: { $0.runId == runId }) else {
        throw EarqError(
            "trial_not_found", "no graded training trial \(runId) (it may still be running: poll earq tone status)")
    }
    return t
}

/// A waited training round that was aborted or replaced is not recorded and can't be answered.
private func unfinishedNote(_ status: JSONValue?) -> String? {
    guard case .string(let s)? = status, s == "replaced" || s.hasPrefix("aborted") else { return nil }
    return "this round did not finish (\(s)) and was not recorded: nothing to answer; run it again"
}

private func huntSettings(_ a: Args, _ cfg: Config) throws -> (ops: Double, mag: Double, q: Double) {
    let ops = try a.num("speed") ?? cfg.sweep.octavesPerSecond
    guard ops > 0, ops <= 1 else { throw EarqError("usage", "--speed must be in (0, 1] octaves per second") }
    let mag = abs(try a.num("gain") ?? 9)
    guard mag >= 0.5, mag <= 12 else { throw EarqError("usage", "--gain must be within 0.5…12 dB") }
    // catch trials are placed with the same Q, so their sweep is indistinguishable
    let q = try a.num("q") ?? 4
    guard q >= 0.5, q <= 20 else { throw EarqError("usage", "--q must be within 0.5…20") }
    return (ops, mag, q)
}

private func huntPlacement(
    _ p: Profile, _ a: Args, signal: Signal, q: Double, ops: Double, downward: Bool = false
) throws -> (AutoEq.TrainingWindow, TrainingTiming.Placement) {
    let windows = AutoEq.trainingWindows(p)
    guard !windows.isEmpty else {
        throw EarqError(
            "no_training_window", "\(p.name) has no flat enough region for training (try another profile)")
    }
    let pinned = try a.int("window", range: 0...(windows.count - 1))
    // The fault's audible onset never lands in the first seconds and leaves time afterwards to react, and
    // the whole sweep stays clear of measured corrections and the excluded regions. The first window that
    // fits wins; the choice never depends on the fault (kind or position).
    func firstPlacement(in candidates: [AutoEq.TrainingWindow]) -> (
        AutoEq.TrainingWindow, TrainingTiming.Placement
    )? {
        candidates.lazy.compactMap { w in
            AutoEq.trainingPlacement(p, window: w, signal: signal, q: q, ops: ops, downward: downward).map { (w, $0) }
        }.first
    }
    let selected = pinned.map { [windows[$0]] } ?? windows
    guard
        let (w, place) = firstPlacement(in: selected)
            ?? (pinned == nil ? firstPlacement(in: AutoEq.trainingWindowCandidates(p)) : nil)
            // Some headphones only have room below the usual window finder range once the broad
            // signal's edges are taken into account. Apply the same flatness tests there.
            ?? (pinned == nil ? firstPlacement(in: AutoEq.trainingWindowCandidates(p, minimumHz: 300)) : nil)
    else {
        let which = pinned.map { "window \($0)" } ?? "the available windows"
        let alternatives = pinned == nil ? "or use another profile" : "or remove --window to search other regions"
        throw EarqError(
            "usage",
            "could not fit a sweep in \(which) at \(fmt(ops)) oct/s with this signal and Q; "
                + "try a narrower --signal (such as sine), \(alternatives)")
    }
    return (w, place)
}

private func trainCmd(
    _ argv: [String], _ env: CLIEnv, _ client: IPCClient, tournamentProfile: Profile? = nil
) throws -> JSONValue {
    guard let sub = argv.first else { throw EarqError("usage", "train needs a subcommand; run `earq help train`") }
    if sub == "tournament" { return try tournamentCmd(Array(argv.dropFirst()), env, client) }
    let a = try Commands.args(["train", sub], Array(argv.dropFirst()))
    let (st, cfg) = try store(env)
    let listener = ListenerStore(url: env.paths.listenerURL)
    switch sub {
    case "windows":
        let p = try trainingProfile(a, st, cfg)
        return .object([
            "profile": .string(p.name),
            "windows": .array(
                AutoEq.trainingWindows(p).map { w in
                    .object([
                        "from_hz": .number(w.fromHz), "to_hz": .number(w.toHz), "center_hz": .number(w.centerHz),
                        "max_deviation_db": .number(w.maxDeviationDb),
                    ])
                }),
        ])
    case "next":
        // a named profile must exist, and the recommended command trains on it
        let profile = a.pos.isEmpty ? nil : try trainingProfile(a, st, cfg).name
        let n = ListenerStats.next(try listener.load(), stimuli: trainingStimuli, ops: cfg.sweep.octavesPerSecond)
        var argvOut = ["earq", "train", n.mode == .quiz ? "quiz" : "trial"]
        if let p = profile { argvOut.append(p) }
        argvOut += ["--kind", n.kind.rawValue, "--signal", n.signal.rawValue]
        if n.kind != .none { argvOut += ["--gain", fmt(abs(n.gainDb))] }
        // --q for catches too: it sets the sweep placement, which must not give a catch away
        argvOut += ["--q", fmt(n.q)]
        if n.mode == .hunt && n.direction == .down { argvOut += ["--direction", n.direction.rawValue] }
        if n.pulse { argvOut.append("--pulse") }
        argvOut.append("--wait")  // returns when the round ends, so the answer and result can follow
        return .object([
            "mode": .string(n.mode.rawValue), "kind": .string(n.kind.rawValue), "gain_db": .number(n.gainDb),
            "quiz_threshold_db": .object(ListenerStats.byKind(n.quizThresholdDb.mapValues { .number($0) })),
            "q": .number(n.q), "signal": .string(n.signal.rawValue), "pulse": .bool(n.pulse),
            "direction": .string(n.direction.rawValue),
            "profile": profile.map { .string($0) } ?? .null,
            "command": .string(argvOut.joined(separator: " ")),
            "explain": .string(
                n.mode == .quiz
                    ? "forced choice: a short normal burst, a pause, then the same sound changed; ask peak or dip"
                    : "blind sweep: the user presses \(hotkeyDisplay(cfg.sweep.stopHotkey)) if part of it sticks out"),
        ])
    case "quiz":
        let p = try trainingProfile(a, st, cfg)
        guard let w = AutoEq.trainingWindows(p).first else {
            throw EarqError(
                "no_training_window", "\(p.name) has no flat enough region for training (try another profile)")
        }
        let kind = try a.pick("kind", [FaultKind.peak, .dip]) ?? .peak
        let mag = abs(try a.num("gain") ?? 12)
        guard mag >= 0.5, mag <= 12 else { throw EarqError("usage", "--gain must be within 0.5…12 dB") }
        let gain = kind == .dip ? -mag : mag
        let q = try a.num("q") ?? 2
        guard q >= 0.5, q <= 20 else { throw EarqError("usage", "--q must be within 0.5…20") }
        let signal = try a.pick("signal", Signal.auditionCases) ?? .pinkOct
        let burst = try a.num("burst") ?? 2.5
        var params: [String: JSONValue] = [
            "at_hz": .number(w.centerHz), "signal": .string(signal.rawValue), "width_octaves": .number(0),
            "order": .string("ab"), "on": .string("off"), "pulse": .bool(a.flags.contains("pulse")),
            "burst_seconds": .number(burst),
            "band": .object([
                "type": .string("peak"), "fc_hz": .number(w.centerHz), "gain_db": .number(gain), "q": .number(q),
            ]),
        ]
        // The daemon records the round when it completes or is stopped, never if it is aborted or replaced.
        let (hp, _) = ProfileStore.splitName(p.name)
        var trial: [String: JSONValue] = ["mode": .string(TrainingMode.quiz.rawValue), "profile": .string(p.name)]
        if let h = hp ?? cfg.headphone { trial["headphone"] = .string(h) }
        params["trial"] = .object(trial)
        if a.flags.contains("wait") { params["wait"] = .bool(true) }
        let r = try client.call("tone.audition", params, timeout: a.flags.contains("wait") ? 330 : nil)
        let ro: [String: JSONValue] = { if case .object(let o) = r { return o } else { return [:] } }()
        guard let runId = ro["run_id"].flatMap({ if case .string(let s) = $0 { return s } else { return nil } }) else {
            throw EarqError("internal", "tone.audition returned no run_id")
        }
        return .object([
            "run_id": .string(runId), "status": ro["status"] ?? .null, "duration_s": ro["duration_s"] ?? .null,
            "mode": .string(TrainingMode.quiz.rawValue), "gain_db": .number(gain), "q": .number(q),
            "signal": .string(signal.rawValue),
            "note": .string(
                unfinishedNote(ro["status"])
                    ?? "the first half is normal, the second half has the fault: ask \"peak or dip?\" and record it with "
                    + "earq train answer \(runId) peak|dip once the round has ended (do not reveal the answer first)"),
        ])
    case "trial":
        if let token = a.opts["tournament-round"] {
            guard a.opts.count == 1, a.pos.isEmpty, a.flags == ["wait"] else {
                throw EarqError("usage", "--tournament-round must be used with --wait and no other arguments")
            }
            return try tournamentRound(token, env, client)
        }
        let p = try tournamentProfile ?? trainingProfile(a, st, cfg)
        let kind = try a.pick("kind", FaultKind.allCases) ?? .peak
        let (ops, mag, q) = try huntSettings(a, cfg)
        // Grading needs a stop frequency, so never fall back to broadband pink.
        let signal = try a.pick("signal", Signal.auditionCases) ?? cfg.sweep.signal.withFrequency
        let direction = try a.pick("direction", SweepDirection.allCases) ?? .up
        let seed = try a.int("seed", range: -(1 << 53)...(1 << 53))
        let (w, place) = try huntPlacement(p, a, signal: signal, q: q, ops: ops, downward: direction == .down)
        let lo = place.fcRange.lowerBound, hi = place.fcRange.upperBound
        var fc =
            try a.hz("fc")
            ?? {
                var rng: any RandomNumberGenerator = SystemRandomNumberGenerator()
                if let s = seed { rng = SeededRNG(seed: UInt64(abs(s))) }
                return lo * pow(hi / lo, Double.random(in: 0...1, using: &rng))
            }()
        fc = min(max(fc, lo), hi)
        var params: [String: JSONValue] = [
            "from_hz": .number(place.fromHz), "to_hz": .number(place.toHz), "signal": .string(signal.rawValue),
            "octaves_per_second": .number(ops), "pulse": .bool(a.flags.contains("pulse")), "on": .string("off"),
        ]
        let (hp, _) = ProfileStore.splitName(p.name)
        var trial: [String: JSONValue] = ["kind": .string(kind.rawValue), "profile": .string(p.name)]
        if let h = hp ?? cfg.headphone { trial["headphone"] = .string(h) }
        params["trial"] = .object(trial)
        let gain = kind == .none ? 0 : kind == .dip ? -mag : mag
        if kind != .none {
            params["inject"] = .object([
                "type": .string("peak"), "fc_hz": .number(fc), "gain_db": .number(gain), "q": .number(q),
            ])
        }
        if a.flags.contains("wait") { params["wait"] = .bool(true) }
        let r = try client.call("tone.sweep", params, timeout: a.flags.contains("wait") ? 330 : nil)
        let ro: [String: JSONValue] = { if case .object(let o) = r { return o } else { return [:] } }()
        // The fault position stays hidden until `earq train result` / `answer`.
        return .object([
            "run_id": ro["run_id"] ?? .null, "status": ro["status"] ?? .null, "duration_s": ro["duration_s"] ?? .null,
            "kind": .string(kind.rawValue), "gain_db": .number(gain), "q": .number(kind == .none ? 0 : q),
            "signal": .string(signal.rawValue),
            "pulse": .bool(a.flags.contains("pulse")), "octaves_per_second": .number(ops),
            "direction": .string(direction.rawValue),
            "window": .object(["from_hz": .number(w.fromHz), "to_hz": .number(w.toHz)]),
            "sweep": .object(["from_hz": .number(place.fromHz), "to_hz": .number(place.toHz)]),
            "note": .string(
                unfinishedNote(ro["status"])
                    ?? "blind trial: fault position hidden; the user presses \(hotkeyDisplay(cfg.sweep.stopHotkey)) when they hear it. "
                    + "The first \(fmt(TrainingTiming.leadSeconds)) s never contain the fault."),
        ])
    case "answer":
        let id = a.pos[0]
        _ = try findTrial(env, id)
        try listener.update { l in
            if let i = l.trials.lastIndex(where: { $0.runId == id }) {
                l.trials[i].answer = FaultKind(rawValue: a.pos[1])
            }
        }
        return reveal(try findTrial(env, id))
    case "result":
        return reveal(try findTrial(env, a.pos[0]))
    default: throw EarqError("usage", "unknown train subcommand \(sub)")
    }
}

private func tournamentCmd(_ argv: [String], _ env: CLIEnv, _ client: IPCClient) throws -> JSONValue {
    guard let sub = argv.first else {
        throw EarqError("usage", "train tournament needs a subcommand; run `earq help train tournament`")
    }
    let a = try Commands.args(["train", "tournament", sub], Array(argv.dropFirst()))
    let tournament = TournamentStore(dir: env.paths.supportDir)
    switch sub {
    case "start":
        let (st, cfg) = try store(env)
        let p = try trainingProfile(a, st, cfg)
        let names = (a.opts["signals"] ?? "").components(separatedBy: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        let signals = names.compactMap(Signal.init(rawValue:)).filter(\.hasFrequency)
        guard signals.count == names.count, Set(signals).count == signals.count else {
            throw EarqError(
                "usage",
                "--signals needs a comma-separated list of distinct signals: "
                    + Signal.auditionCases.map(\.rawValue).joined(separator: ","))
        }
        let trials = try a.int("trials", range: 2...64) ?? 4
        let (speed, gain, q) = try huntSettings(a, cfg)
        for signal in signals {
            let (_, place) = try huntPlacement(p, a, signal: signal, q: q, ops: speed)
            guard log2(place.toHz / place.fromHz) / speed <= 300 else {
                throw EarqError("usage", "\(signal.rawValue) sweep would exceed 300 seconds; raise --speed")
            }
        }
        return try tournament.locked {
            guard try tournament.load()?.next == nil else {
                throw EarqError("tournament_in_progress", "finish or abort the existing plan before starting a new one")
            }
            var rng = SystemRandomNumberGenerator()
            let plan = TournamentPlan(
                id: UUID().uuidString, profile: p.name, profileRev: p.rev,
                signals: signals, gain: gain, q: q,
                speed: speed, rounds: TournamentPlan.schedule(signals: signals, trials: trials, rng: &rng))
            try tournament.save(plan)
            return .object(plan.progress)
        }
    case "next":
        let plan = try tournament.requirePlan()
        var report = plan.progress
        report["command"] =
            plan.next.map { .string("earq train trial --tournament-round \(plan.token($0)) --wait") }
            ?? .null
        return .object(report)
    case "status", "result":
        func report() throws -> JSONValue {
            let plan = try tournament.requirePlan()
            let history = try ListenerStore(url: env.paths.listenerURL).load()
            let scores = plan.scores(history)
            let scored = scores.reduce(0) { $0 + $1.trials }
            var report = plan.progress
            report["signals"] = jsonValue(scores)
            report["scored"] = .number(Double(scored))
            if sub == "result" {
                let signal = TournamentPlan.recommend(scores)
                report["recommended_signal"] = signal.map { .string($0.rawValue) } ?? .null
                var applied: [String: JSONValue] = [:]
                if a.flags.contains("apply") {
                    guard plan.next == nil, scored == plan.rounds.count, let signal else {
                        throw EarqError(
                            "tournament_incomplete",
                            "finish all rounds, answer every stopped round, and keep their listener history before applying"
                        )
                    }
                    let value = JSONValue.string(signal.rawValue)
                    _ = try client.call("config", ["key": .string("sweep.signal"), "value": value])
                    applied["sweep.signal"] = value
                }
                report["applied"] = .object(applied)
            }
            return .object(report)
        }
        return try a.flags.contains("apply") ? tournament.locked(report) : report()
    case "abort":
        return try tournament.locked { .object(["aborted": .bool(try tournament.abort())]) }
    default: throw EarqError("usage", "unknown tournament subcommand \(sub)")
    }
}

private func tournamentRound(_ token: String, _ env: CLIEnv, _ client: IPCClient) throws -> JSONValue {
    let tournament = TournamentStore(dir: env.paths.supportDir)
    return try tournament.locked {
        var plan = try tournament.requirePlan()
        guard let index = plan.next, token == plan.token(index) else {
            throw EarqError("stale_tournament_round", "get the current command with earq train tournament next")
        }
        let (st, _) = try store(env)
        var profile = try st.load(plan.profile)
        guard profile.rev == plan.profileRev else {
            throw EarqError("rev_mismatch", "the profile changed during the tournament; abort and start a new plan")
        }
        profile.name = plan.profile
        let round = plan.rounds[index]
        let result = try trainCmd(
            [
                "trial", "--wait", "--kind", round.kind.rawValue,
                "--signal", round.signal.rawValue, "--gain", String(plan.gain),
                "--q", String(plan.q), "--speed", String(plan.speed),
            ], env, client, tournamentProfile: profile)
        guard case .object(var report) = result, case .string(let runId)? = report["run_id"] else {
            throw EarqError("internal", "tournament trial returned no run_id")
        }
        if report["status"] == .string("completed") || report["status"] == .string("stopped") {
            _ = try findTrial(env, runId)
            plan.rounds[index].runId = runId
            try tournament.save(plan)
        }
        // Normal train answer/result can reveal this round after the user has responded.
        for key in ["kind", "gain_db", "q"] { report.removeValue(forKey: key) }
        if report["status"] == .string("stopped") {
            report["note"] = .string(
                "blind round: record the user's answer with earq train answer \(runId) peak|dip|none")
        } else if report["status"] == .string("completed") {
            report["note"] = .string("blind round finished without a stop; no answer is needed")
        }
        report["plan_id"] = .string(plan.id)
        return .object(report)
    }
}

private func listenerCmd(_ argv: [String], _ env: CLIEnv, _ client: IPCClient) throws -> JSONValue {
    let sub = argv.first ?? "show"
    _ = try Commands.args(["listener", sub], Array(argv.dropFirst()))
    let store = ListenerStore(url: env.paths.listenerURL)
    let cfg = try env.paths.loadConfig()
    switch sub {
    case "show":
        var j = ListenerStats.json(ListenerStats.summarize(try store.load(), defaultReactionMs: cfg.sweep.reactionMs))
        if case .object(var m) = j { m["path"] = .string(store.url.path); j = .object(m) }
        return j
    case "apply":
        let s = ListenerStats.summarize(try store.load(), defaultReactionMs: cfg.sweep.reactionMs)
        var applied: [String: JSONValue] = [:]
        func set(_ k: String, _ v: JSONValue) throws {
            _ = try client.call("config", ["key": .string(k), "value": v]); applied[k] = v
        }
        if let r = ListenerStats.recommendedReactionMs(s) { try set("sweep.reaction_ms", .number(r)) }
        if let b = s.best {
            try set("sweep.signal", .string(b.signal.rawValue))
            try set("sweep.pulse", .bool(b.pulse))
            try set("sweep.octaves_per_second", .number(b.ops))
        }
        return .object([
            "applied": .object(applied),
            "note": applied.isEmpty
                ? .string("not enough training yet (needs 3+ hits for reaction time, 3+ trials per stimulus)") : .null,
        ])
    case "reset":
        try store.update { $0 = ListenerProfile() }
        return .object(["reset": .bool(true)])
    default: throw EarqError("usage", "listener show|apply|reset --yes")
    }
}

/// Deterministic generator for reproducible training trials (`--seed`).
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: tone

private func toneCmd(_ argv: [String], _ client: IPCClient) throws -> JSONValue {
    guard let sub = argv.first else { throw EarqError("usage", "tone needs a subcommand; run `earq help tone`") }
    let a = try Commands.args(["tone", sub], Array(argv.dropFirst()))
    func common(_ p: inout [String: JSONValue], signals: [Signal], channels: [ToneChannel]) throws {
        if let x = try a.pick("on", ToneBase.allCases) { p["on"] = .string(x.rawValue) }
        if let x = try a.pick("signal", signals) { p["signal"] = .string(x.rawValue) }
        if let x = try a.pick("channel", channels) { p["channel"] = .string(x.rawValue) }
        if let x = try a.num("level") { p["level_dbfs"] = .number(x) }
        if a.flags.contains("hold-silence") { p["hold_silence"] = .bool(true) }
        if a.flags.contains("wait") { p["wait"] = .bool(true) }
        if a.flags.contains("pulse") { p["pulse"] = .bool(true) }
    }
    let waitT: TimeInterval? = a.flags.contains("wait") ? 330 : nil
    switch sub {
    case "sweep":
        guard let f = try a.hz("from"), let t = try a.hz("to") else {
            throw EarqError("usage", "tone sweep --from <hz> --to <hz>")
        }
        var p: [String: JSONValue] = ["from_hz": .number(f), "to_hz": .number(t)]
        try common(&p, signals: Signal.allCases, channels: ToneChannel.sweepCases)
        if let n = try a.int("loops", range: 1...8) { p["loops"] = .number(Double(n)) }
        return try client.call("tone.sweep", p, timeout: waitT)
    case "audition":
        var p: [String: JSONValue] = [:]
        if let h = try a.hz("at") { p["at_hz"] = .number(h) }
        for k in ["band", "vs"] {
            if let s = a.opts[k] {
                guard let v = try? JSONDecoder().decode(JSONValue.self, from: Data(s.utf8)), case .object = v else {
                    throw EarqError("usage", "--\(k) must be a JSON object")
                }
                p[k] = v
            }
        }
        guard p["at_hz"] != nil || p["band"] != nil else {
            throw EarqError("usage", "tone audition needs --at <hz> and/or --band <json>")
        }
        if p["vs"] != nil && p["band"] == nil { throw EarqError("usage", "--vs requires --band") }
        if let o = try a.pick("order", AuditionOrder.allCases) { p["order"] = .string(o.rawValue) }
        if let w = try a.num("width") { p["width_octaves"] = .number(w) }
        if let b = try a.num("burst") { p["burst_seconds"] = .number(b) }
        try common(&p, signals: Signal.auditionCases, channels: ToneChannel.allCases)
        return try client.call("tone.audition", p, timeout: waitT)
    case "stop": return try client.call("tone.stop")
    case "status": return try client.call("tone.status")
    default: throw EarqError("usage", "unknown tone subcommand \(sub)")
    }
}

// MARK: doctor (read-only)
//
// Daemon contract used here:
//   status  -> {"smappservice": "enabled|requiresApproval|notRegistered|notFound", "tcc": "granted|denied|unknown", ...}
//   devices -> {"outputs": [{"uid","name","rate"}], "apps": [{"bundle_id","name"}]}

private func doctor(_ env: CLIEnv, _ client: IPCClient) throws -> JSONValue {
    var checks: [JSONValue] = []
    var failed = false
    func add(_ n: String, _ s: CheckStatus, _ d: String) {
        if s == .error { failed = true }
        checks.append(.object(["check": .string(n), "status": .string(s.rawValue), "detail": .string(d)]))
    }
    func str(_ v: JSONValue?, _ k: String) -> String? {
        if case .object(let o)? = v, case .string(let s)? = o[k] { return s } else { return nil }
    }
    let fm = FileManager.default
    var cfg = Config()
    if fm.fileExists(atPath: env.paths.configURL.path) {
        do { cfg = try env.paths.loadConfig(); add("config", .ok, env.paths.configURL.path) } catch let e as EarqError {
            add("config", .error, e.message)
        } catch {}
    } else {
        add("config", .warn, "no config.json (defaults in use)")
    }

    let dir = env.paths.profilesDir(cfg)
    var isDir: ObjCBool = false
    if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
        let n = (try? ProfileStore(dir: dir).list().count) ?? 0
        add("profiles_dir", .ok, "\(dir.path) (\(n) profiles)")
        let git = fm.fileExists(atPath: dir.appendingPathComponent(".git").path)
        add(
            "profiles_git", git ? .ok : .warn,
            git ? "git repository initialized" : "not a git repository; run `git init` in \(dir.path)")
    } else {
        add("profiles_dir", .warn, "\(dir.path) does not exist yet")
    }

    // install: bundle + signature
    if let app = env.appSearchPaths.first(where: { fm.fileExists(atPath: $0) }) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["--verify", "--deep", "--strict", app]
        let err = Pipe(); p.standardError = err; p.standardOutput = Pipe()
        do {
            try p.run(); p.waitUntilExit()
            let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if p.terminationStatus == 0 {
                let dv = Process()
                dv.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                dv.arguments = ["-dv", app]
                let dvErr = Pipe(); dv.standardError = dvErr; dv.standardOutput = Pipe()
                var adhoc = false
                if (try? dv.run()) != nil {
                    dv.waitUntilExit()
                    let info = String(decoding: dvErr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    adhoc = info.contains("Signature=adhoc")
                }
                add(
                    "bundle_signing", adhoc ? .warn : .ok,
                    adhoc
                        ? "\(app) is ad-hoc signed; TCC grants reset on rebuild — use a stable self-signed identity"
                        : "\(app) signature valid")
            } else {
                add("bundle_signing", .error, "\(app): \(msg.isEmpty ? "signature invalid" : msg)")
            }
        } catch { add("bundle_signing", .warn, "\(app) found but codesign could not run: \(error)") }
    } else {
        add("bundle_signing", .error, "earqd.app not found in: \(env.appSearchPaths.joined(separator: ", "))")
    }

    // daemon-reported: SMAppService, TCC, devices
    var daemonUp = false
    var status: JSONValue?
    do {
        status = try client.call("status", timeout: 2); daemonUp = true; add("daemon", .ok, "earqd reachable")
    } catch let e as EarqError { add("daemon", e.code == "daemon_not_running" ? .warn : .error, e.message) } catch {}

    if daemonUp {
        // The daemon also validates config.json semantically (hotkeys, ranges) and keeps the last good one.
        if let err = str(status, "config_error"), let i = checks.firstIndex(where: { str($0, "check") == "config" }) {
            failed = true
            checks[i] = .object([
                "check": .string("config"), "status": .string(CheckStatus.error.rawValue),
                "detail": .string("earqd rejects config.json (running on the last good config): \(err)"),
            ])
        }
        if let raw = str(status, "smappservice"), let sm = LoginItemStatus(rawValue: raw) {
            add("smappservice", sm == .enabled ? .ok : .warn, sm.rawValue)
        } else {
            add("smappservice", .warn, "earqd did not report SMAppService status")
        }
        switch str(status, "tcc").flatMap(TCCState.init(rawValue:)) {
        case .granted: add("tcc", .ok, "system audio recording permission granted")
        case .denied: add("tcc", .error, "system audio recording permission denied (tap would capture silence)")
        case .unknown: add("tcc", .warn, "permission state: unknown (play something in the tapped app)")
        case nil: add("tcc", .warn, "earqd did not report the system audio permission state")
        }
        do {
            let dev = try client.call("devices", timeout: 5)
            var uids: [String] = [], apps: [String] = []
            if case .object(let o) = dev {
                if case .array(let outs)? = o["outputs"] { uids = outs.compactMap { str($0, "uid") } }
                if case .array(let a)? = o["apps"] { apps = a.compactMap { str($0, "bundle_id") } }
            }
            if let want = cfg.output.device {
                add(
                    "output_device", uids.contains(want) ? .ok : .error,
                    uids.contains(want)
                        ? want : "configured output.device \(want) is not among \(uids.count) connected outputs")
            } else {
                add("output_device", .warn, "output.device is not set (\(uids.count) outputs available)")
            }
            let src = cfg.input.source
            let present: Bool = { if case .app(let id) = src { return apps.contains(id) } else { return true } }()
            add(
                "input_source", present ? .ok : .warn,
                present ? src.text : "\(src.text) is not currently a tappable app")
        } catch let e as EarqError { add("devices", .error, "\(e.code): \(e.message)") } catch {}
    } else {
        add(
            "output_device", cfg.output.device == nil ? .warn : .unknown,
            cfg.output.device.map { "\($0) (cannot verify: daemon not running)" } ?? "output.device is not set")
    }
    let ok = !failed
    return .object(["ok": .bool(ok), "daemon": .string(daemonUp ? "running" : "not_running"), "checks": .array(checks)])
}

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
}

public func jsonValue<T: Encodable>(_ v: T) -> JSONValue {
    (try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(v))) ?? .null
}

private func render(_ v: JSONValue) -> String {
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: (try? e.encode(v)) ?? Data("{}".utf8), as: UTF8.self) + "\n"
}

private let usageText = """
    earq version | status | doctor | devices | headphone [name] | use a|b|off|detach | slots [--a P] [--b P] | config [key [value]]
    earq profile list [--headphone H]|show <n>|apply <n> [json|-] [--headphone H] [--if-rev R] [--unlock]|export <n> [--raw] [--allow-lossy]|curve <n> [--at ..]|hints <n> [--min-q Q] [--max N] [--from HZ] [--to HZ]
    earq autoeq search <q> | import <name|file|url> --name P [--headphone H] [--measurer M] [--up-to HZ] [--overwrite]
    earq train windows|next [profile] | trial [profile] [--kind peak|dip|none] [--gain DB] [--q Q] [--signal S] [--pulse] [--speed OPS] [--window N] [--wait] | answer <run> peak|dip|none | result <run>
    earq listener [show] | apply | reset --yes
    earq tone sweep|audition [--signal pink-third|pink-sixth|pink-oct|sine|warble|pink] [--pulse] [--loops N] | stop | status
    """

public func runCLI(_ argv: [String], env: CLIEnv = CLIEnv()) -> CLIResult {
    do {
        let v = try dispatch(argv, env)
        return CLIResult(stdout: render(v), exit: 0)
    } catch let r as RawOutput {
        return CLIResult(stdout: r.text, exit: 0)
    } catch let e as EarqError {
        var o = e.details
        o["error"] = .string(e.code); o["message"] = .string(e.message)
        return CLIResult(stdout: render(.object(o)), exit: e.code == "usage" ? 2 : 1)
    } catch {
        return CLIResult(
            stdout: render(.object(["error": .string("internal"), "message": .string("\(error)")])), exit: 1)
    }
}

private func dispatch(_ argv: [String], _ env: CLIEnv) throws -> JSONValue {
    guard let cmd = argv.first else { throw EarqError("usage", "missing command\n" + usageText) }
    if cmd == "version" || cmd == "--version" || cmd == "-V" {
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
    if cmd == "--help" || cmd == "help" || cmd == "-h" {
        return .object(["usage": .array(usageText.split(separator: "\n").map { .string(String($0)) })])
    }
    let rest = Array(argv.dropFirst())
    let client = IPCClient(socketPath: env.paths.socketURL.path)
    switch cmd {
    case "status": return try client.call("status")
    case "devices": return try client.call("devices")
    case "doctor": return try doctor(env, client)
    case "headphone":
        let a = try Args(rest, maxPos: 1)
        if let h = a.pos.first {
            return try client.call("headphone", ["name": .string(h)])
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
        let a = try Args(rest, maxPos: 1)
        guard a.pos.count == 1, ["a", "b", "off", "detach"].contains(a.pos[0]) else {
            throw EarqError("usage", "use a|b|off|detach")
        }
        return try client.call("use", ["state": .string(a.pos[0] == "detach" ? "detached" : a.pos[0])])
    case "slots":
        let a = try Args(rest, opts: ["a", "b"])
        var p: [String: JSONValue] = [:]
        if let x = a.opts["a"] { p["a"] = .string(x) }
        if let x = a.opts["b"] { p["b"] = .string(x) }
        return try client.call("slots", p)
    case "config":
        let a = try Args(rest, maxPos: 2)
        guard a.pos.count <= 2 else { throw EarqError("usage", "config [<key> [<value>]]") }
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
    default: throw EarqError("usage", "unknown command \(cmd)\n" + usageText)
    }
}

private func store(_ env: CLIEnv) throws -> (ProfileStore, Config) {
    let c = try env.paths.loadConfig()
    return (ProfileStore(dir: env.paths.profilesDir(c)), c)
}

// MARK: profile

private func profileCmd(_ argv: [String], _ env: CLIEnv, _ client: IPCClient) throws -> JSONValue {
    guard let sub = argv.first else { throw EarqError("usage", "profile list|show|apply|export|curve|hints") }
    let a: Args
    switch sub {
    case "list": a = try Args(Array(argv.dropFirst()), opts: ["headphone"])
    case "show": a = try Args(Array(argv.dropFirst()), maxPos: 1)
    case "apply": a = try Args(Array(argv.dropFirst()), opts: ["if-rev", "headphone"], flags: ["unlock"], maxPos: 2)
    case "export": a = try Args(Array(argv.dropFirst()), flags: ["raw", "allow-lossy", "flatten"], maxPos: 1)
    case "curve": a = try Args(Array(argv.dropFirst()), opts: ["at"], maxPos: 1)
    case "hints": a = try Args(Array(argv.dropFirst()), opts: ["min-q", "max", "from", "to"], maxPos: 1)
    default: throw EarqError("usage", "unknown profile subcommand \(sub)")
    }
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
        let curve = ProfileStore.curve(r.profile, at: [])
        var o: [String: JSONValue] = [
            "saved": .bool(true), "name": .string(n), "rev": .string(r.profile.rev),
            "previous_rev": r.previousRev.map { .string($0) } ?? .null, "changed": .bool(r.changed),
            "peak_boost_db": .number(curve.peakBoostDb), "steady_state_preamp_db": .number(curve.steadyStatePreampDb),
            "warnings": .array(curve.warning.map { [.string($0)] } ?? []),
        ]
        if r.changed {
            // Single reload notification; saved != active.
            // `active` only on explicit daemon evidence: result {"active": true}. A bare ack means saved only.
            do {
                let res = try client.call("profile.reload", ["name": .string(n), "rev": .string(r.profile.rev)])
                var active = false
                if case .object(let ro) = res, case .bool(true)? = ro["active"] { active = true }
                o["active"] = .bool(active); o["daemon"] = res
            } catch let e as EarqError where e.code == "daemon_not_running" {
                o["active"] = .bool(false); o["daemon"] = .string("not_running")
            } catch let e as EarqError {
                o["active"] = .bool(false); o["daemon"] = .string("\(e.code): \(e.message)")
            }
        } else {
            o["active"] = .null
        }
        return .object(o)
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
        let maxN = try a.num("max").map { Int($0) } ?? 4
        guard maxN >= 1 else { throw EarqError("usage", "--max must be >= 1") }
        let (hs, skipped) = AutoEq.hints(p, minQ: try a.num("min-q") ?? 2, max: maxN, range: lo...hi)
        let ops = cfg.sweep.octavesPerSecond
        return .object([
            "name": .string(p.name),
            "source": p.source.map { .string($0) } ?? .null,
            "hints": .array(
                hs.map { h in
                    .object([
                        "kind": .string(h.kind), "fc_hz": .number(h.band.fcHz), "gain_db": .number(h.band.gainDb),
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

/// `profile export --raw` prints plain text rather than JSON.
struct RawOutput: Error { var text: String }

// MARK: autoeq

private func autoeqCmd(_ argv: [String], _ env: CLIEnv) throws -> JSONValue {
    guard let sub = argv.first else { throw EarqError("usage", "autoeq search|import") }
    let a: Args
    switch sub {
    case "search": a = try Args(Array(argv.dropFirst()), opts: ["measurer"], maxPos: 64)
    case "import":
        a = try Args(
            Array(argv.dropFirst()), opts: ["name", "headphone", "measurer", "up-to"], flags: ["overwrite"], maxPos: 1)
    default: throw EarqError("usage", "unknown autoeq subcommand \(sub)")
    }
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

// MARK: training ("EQ school") and the listener profile

private let trainingStimuli: [(signal: String, pulse: Bool)] =
    [("pink-third", false), ("pink-oct", false), ("warble", false), ("pink-third", true)]

private func trainingProfile(_ a: Args, _ st: ProfileStore, _ cfg: Config) throws -> Profile {
    guard let raw = a.pos.dropFirst().first ?? cfg.slots.a else {
        throw EarqError("usage", "name a profile (or assign slot A): earq train <sub> <headphone>/<profile>")
    }
    return try st.load(st.resolve(raw, activeHeadphone: cfg.headphone))
}

private func reveal(_ t: Trial) -> JSONValue {
    var o: [String: JSONValue] = [
        "run_id": .string(t.runId), "kind": .string(t.kind), "gain_db": .number(t.gainDb), "q": .number(t.q),
        "signal": .string(t.signal), "pulse": .bool(t.pulse), "octaves_per_second": .number(t.ops),
        "fc_hz": t.fcHz.map { .number($0) } ?? .null, "stopped": .bool(t.detected),
        "stop_hz": t.stopHz.map { .number($0) } ?? .null, "reaction_ms": t.reactionMs.map { .number($0) } ?? .null,
        "hit": .bool(t.hit), "answer": t.answer.map { .string($0) } ?? .null,
    ]
    o["result"] = .string(
        t.kind == "none"
            ? (t.detected ? "false_alarm" : "correct_rejection")
            : t.hit ? "hit" : t.detected ? "stopped_outside_window" : "miss")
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

private func trainCmd(_ argv: [String], _ env: CLIEnv, _ client: IPCClient) throws -> JSONValue {
    guard let sub = argv.first else { throw EarqError("usage", "train windows|next|trial|answer|result") }
    let a: Args
    switch sub {
    case "windows", "next": a = try Args(argv, maxPos: 2)
    case "trial":
        a = try Args(
            argv, opts: ["kind", "gain", "q", "signal", "speed", "window", "fc", "seed"],
            flags: ["pulse", "wait"], maxPos: 2)
    case "answer": a = try Args(argv, maxPos: 3)
    case "result": a = try Args(argv, maxPos: 2)
    default: throw EarqError("usage", "unknown train subcommand \(sub)")
    }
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
        let n = ListenerStats.next(try listener.load(), stimuli: trainingStimuli, ops: cfg.sweep.octavesPerSecond)
        var argvOut = ["earq", "train", "trial", "--kind", n.kind, "--signal", n.signal]
        if n.kind != "none" { argvOut += ["--gain", fmt(n.gainDb), "--q", fmt(n.q)] }
        if n.pulse { argvOut.append("--pulse") }
        return .object([
            "kind": .string(n.kind), "gain_db": .number(n.gainDb), "q": .number(n.q),
            "signal": .string(n.signal), "pulse": .bool(n.pulse),
            "command": .string(argvOut.joined(separator: " ")),
        ])
    case "trial":
        let p = try trainingProfile(a, st, cfg)
        let windows = AutoEq.trainingWindows(p)
        guard !windows.isEmpty else {
            throw EarqError(
                "no_training_window", "\(p.name) has no flat enough region for training (try another profile)")
        }
        let wi = try a.num("window").map { Int($0) } ?? 0
        guard windows.indices.contains(wi) else { throw EarqError("usage", "--window must be 0…\(windows.count - 1)") }
        let w = windows[wi]
        let kind = try a.choice("kind", ["peak", "dip", "none"]) ?? "peak"
        let ops = try a.num("speed") ?? cfg.sweep.octavesPerSecond
        guard ops > 0, ops <= 1 else { throw EarqError("usage", "--speed must be in (0, 1] octaves per second") }
        // Fault lands at least 2 s into the sweep and leaves 3 s afterwards to react.
        let lo = w.fromHz * pow(2, ops * 2), hi = w.toHz / pow(2, ops * 3)
        guard lo < hi else { throw EarqError("usage", "window too narrow at \(fmt(ops)) oct/s; use a slower --speed") }
        var fc =
            try a.hz("fc")
            ?? {
                var rng: any RandomNumberGenerator = SystemRandomNumberGenerator()
                if let s = try a.num("seed") { rng = SeededRNG(seed: UInt64(abs(s))) }
                return lo * pow(hi / lo, Double.random(in: 0...1, using: &rng))
            }()
        fc = min(max(fc, lo), hi)
        let signal =
            try a.choice("signal", ["pink-third", "pink-sixth", "pink-oct", "sine", "warble"]) ?? cfg.sweep.signal
        var params: [String: JSONValue] = [
            "from_hz": .number(w.fromHz), "to_hz": .number(w.toHz), "signal": .string(signal),
            "octaves_per_second": .number(ops), "pulse": .bool(a.flags.contains("pulse")), "on": .string("off"),
        ]
        let (hp, _) = ProfileStore.splitName(p.name)
        var trial: [String: JSONValue] = ["kind": .string(kind), "profile": .string(p.name)]
        if let h = hp ?? cfg.headphone { trial["headphone"] = .string(h) }
        params["trial"] = .object(trial)
        var gain = 0.0, q = 0.0
        if kind != "none" {
            let mag = abs(try a.num("gain") ?? 9)
            guard mag >= 0.5, mag <= 12 else { throw EarqError("usage", "--gain must be within 0.5…12 dB") }
            gain = kind == "dip" ? -mag : mag
            q = try a.num("q") ?? 4
            guard q >= 0.5, q <= 20 else { throw EarqError("usage", "--q must be within 0.5…20") }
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
            "kind": .string(kind), "gain_db": .number(gain), "q": .number(q), "signal": .string(signal),
            "pulse": .bool(a.flags.contains("pulse")), "octaves_per_second": .number(ops),
            "window": .object(["from_hz": .number(w.fromHz), "to_hz": .number(w.toHz)]),
            "note": .string("blind trial: fault position hidden; the user presses Esc when they hear it"),
        ])
    case "answer":
        guard a.pos.count == 3, ["peak", "dip", "none"].contains(a.pos[2]) else {
            throw EarqError("usage", "train answer <run_id> peak|dip|none")
        }
        let id = a.pos[1]
        _ = try findTrial(env, id)
        try listener.update { l in
            if let i = l.trials.lastIndex(where: { $0.runId == id }) { l.trials[i].answer = a.pos[2] }
        }
        return reveal(try findTrial(env, id))
    case "result":
        guard a.pos.count == 2 else { throw EarqError("usage", "train result <run_id>") }
        return reveal(try findTrial(env, a.pos[1]))
    default: throw EarqError("usage", "unknown train subcommand \(sub)")
    }
}

private func listenerCmd(_ argv: [String], _ env: CLIEnv, _ client: IPCClient) throws -> JSONValue {
    let sub = argv.first ?? "show"
    let a = try Args(Array(argv.dropFirst()), flags: ["yes"])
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
        if let r = s.reactionMs { try set("sweep.reaction_ms", .number((r / 50).rounded() * 50)) }
        if let b = s.best {
            try set("sweep.signal", .string(b.signal))
            try set("sweep.pulse", .bool(b.pulse))
            try set("sweep.octaves_per_second", .number(b.ops))
        }
        return .object([
            "applied": .object(applied),
            "note": applied.isEmpty
                ? .string("not enough training yet (needs 3+ hits for reaction time, 3+ trials per stimulus)") : .null,
        ])
    case "reset":
        guard a.flags.contains("yes") else {
            throw EarqError("usage", "listener reset --yes (deletes all training history)")
        }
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
    guard let sub = argv.first else { throw EarqError("usage", "tone sweep|audition|stop|status") }
    let a: Args
    let rest = Array(argv.dropFirst())
    switch sub {
    case "sweep":
        a = try Args(
            rest, opts: ["from", "to", "on", "signal", "channel", "level", "loops"],
            flags: ["hold-silence", "wait", "pulse"])
    case "audition":
        a = try Args(
            rest, opts: ["at", "band", "vs", "order", "on", "signal", "channel", "width", "level"],
            flags: ["hold-silence", "wait", "pulse"])
    case "stop", "status": a = try Args(rest)
    default: throw EarqError("usage", "unknown tone subcommand \(sub)")
    }
    func common(_ p: inout [String: JSONValue], signals: [String], channels: [String]) throws {
        if let x = try a.choice("on", ["a", "b", "off"]) { p["on"] = .string(x) }
        if let x = try a.choice("signal", signals) { p["signal"] = .string(x) }
        if let x = try a.choice("channel", channels) { p["channel"] = .string(x) }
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
        try common(
            &p, signals: ["pink-third", "pink-sixth", "pink-oct", "sine", "warble", "pink"],
            channels: ["both", "left", "right"])
        if let n = try a.num("loops") { p["loops"] = .number(n) }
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
        if let o = try a.choice("order", ["ab", "ba", "abab"]) { p["order"] = .string(o) }
        if let w = try a.num("width") { p["width_octaves"] = .number(w) }
        try common(
            &p, signals: ["pink-third", "pink-sixth", "pink-oct", "sine", "warble"],
            channels: ["both", "left", "right", "alt-lr"])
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
    func add(_ n: String, _ s: String, _ d: String) {
        checks.append(.object(["check": .string(n), "status": .string(s), "detail": .string(d)]))
    }
    func str(_ v: JSONValue?, _ k: String) -> String? {
        if case .object(let o)? = v, case .string(let s)? = o[k] { return s } else { return nil }
    }
    let fm = FileManager.default
    var cfg = Config()
    if fm.fileExists(atPath: env.paths.configURL.path) {
        do { cfg = try env.paths.loadConfig(); add("config", "ok", env.paths.configURL.path) } catch let e as EarqError
        { add("config", "error", e.message) } catch {}
    } else {
        add("config", "warn", "no config.json (defaults in use)")
    }

    let dir = env.paths.profilesDir(cfg)
    var isDir: ObjCBool = false
    if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
        let n = (try? ProfileStore(dir: dir).list().count) ?? 0
        add("profiles_dir", "ok", "\(dir.path) (\(n) profiles)")
        let git = fm.fileExists(atPath: dir.appendingPathComponent(".git").path)
        add(
            "profiles_git", git ? "ok" : "warn",
            git ? "git repository initialized" : "not a git repository; run `git init` in \(dir.path)")
    } else {
        add("profiles_dir", "warn", "\(dir.path) does not exist yet")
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
                    "bundle_signing", adhoc ? "warn" : "ok",
                    adhoc
                        ? "\(app) is ad-hoc signed; TCC grants reset on rebuild — use a stable self-signed identity"
                        : "\(app) signature valid")
            } else {
                add("bundle_signing", "error", "\(app): \(msg.isEmpty ? "signature invalid" : msg)")
            }
        } catch { add("bundle_signing", "warn", "\(app) found but codesign could not run: \(error)") }
    } else {
        add("bundle_signing", "error", "earqd.app not found in: \(env.appSearchPaths.joined(separator: ", "))")
    }

    // daemon-reported: SMAppService, TCC, devices
    var daemon = "not_running"
    var status: JSONValue?
    do {
        status = try client.call("status", timeout: 2); daemon = "running"; add("daemon", "ok", "earqd reachable")
    } catch let e as EarqError { add("daemon", e.code == "daemon_not_running" ? "warn" : "error", e.message) } catch {}

    if daemon == "running" {
        if let sm = str(status, "smappservice") {
            add("smappservice", sm == "enabled" ? "ok" : "warn", sm)
        } else {
            add("smappservice", "warn", "earqd did not report SMAppService status")
        }
        switch str(status, "tcc") {
        case "granted": add("tcc", "ok", "system audio recording permission granted")
        case "denied": add("tcc", "error", "system audio recording permission denied (tap would capture silence)")
        case let t?: add("tcc", "warn", "permission state: \(t)")
        case nil: add("tcc", "warn", "earqd did not report the system audio permission state")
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
                    "output_device", uids.contains(want) ? "ok" : "error",
                    uids.contains(want)
                        ? want : "configured output.device \(want) is not among \(uids.count) connected outputs")
            } else {
                add("output_device", "warn", "output.device is not set (\(uids.count) outputs available)")
            }
            let src = cfg.input.source
            add(
                "input_source", src == "system" || apps.contains(src) ? "ok" : "warn",
                src == "system" || apps.contains(src) ? src : "\(src) is not currently a tappable app")
        } catch let e as EarqError { add("devices", "error", "\(e.code): \(e.message)") } catch {}
    } else {
        add(
            "output_device", cfg.output.device == nil ? "warn" : "unknown",
            cfg.output.device.map { "\($0) (cannot verify: daemon not running)" } ?? "output.device is not set")
    }
    let ok = !checks.contains {
        if case .object(let o) = $0, case .string("error")? = o["status"] { return true } else { return false }
    }
    return .object(["ok": .bool(ok), "daemon": .string(daemon), "checks": .array(checks)])
}

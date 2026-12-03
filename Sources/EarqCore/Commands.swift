import Foundation

// MARK: - Self-describing command table
//
// Single source of truth for the CLI surface: the parser takes its accepted options,
// flags and positional arity from here, and `earq help` / `earq <command> --help`
// render it. Adding an option anywhere else is a usage error, so help cannot drift.

public struct ArgSpec: Sendable {
    public var name: String
    public var help: String
    public var required: Bool = true
    public var variadic: Bool = false
    public var choices: [String]? = nil
}

public struct OptSpec: Sendable {
    public enum Kind: String, Sendable { case flag, string, number, int, hz, hzList = "hz_list", json, choice }
    public var name: String
    public var kind: Kind
    public var help: String
    public var required: Bool = false
    public var choices: [String]? = nil
    public var defaultValue: String? = nil
}

public struct CommandSpec: Sendable {
    public var path: [String]
    public var summary: String
    public var args: [ArgSpec] = []
    public var options: [OptSpec] = []
    public var daemon: Bool = false  // needs a running earqd
    public var output: String = "json"  // json, or text for raw-output commands

    var flagNames: Set<String> { Set(options.filter { $0.kind == .flag }.map(\.name)) }
    var optionNames: Set<String> { Set(options.filter { $0.kind != .flag }.map(\.name)) }
    var maxPositional: Int { args.contains(where: \.variadic) ? 64 : args.count }
}

public enum Commands {
    static let signals = Signal.allCases.map(\.rawValue)
    static let auditionSignals = Signal.auditionCases.map(\.rawValue)

    static func profileArg(
        _ help: String = "profile name, <headphone>/<profile> or a short name in the active headphone",
        required: Bool = true
    ) -> ArgSpec {
        ArgSpec(name: "profile", help: help, required: required)
    }
    static let wait = OptSpec(name: "wait", kind: .flag, help: "block until the tone ends (or is stopped)")
    static let hold = OptSpec(
        name: "hold-silence", kind: .flag, help: "keep Music muted after the tone until `earq tone stop`")
    static let pulse = OptSpec(name: "pulse", kind: .flag, help: "gate the signal on/off at 2 Hz (soft 25 ms ramps)")
    static let base = OptSpec(
        name: "on", kind: .choice, help: "EQ the tone plays through", choices: ToneBase.allCases.map(\.rawValue),
        defaultValue: "current state")
    static let level = OptSpec(
        name: "level", kind: .number, help: "tone level in dBFS (never above the -20 dBFS ceiling)",
        defaultValue: "sweep.level_dbfs")

    public static let all: [CommandSpec] = [
        CommandSpec(path: ["version"], summary: "CLI and running daemon versions."),
        CommandSpec(
            path: ["help"], summary: "Describe commands as JSON (all, or those under a command path).",
            args: [ArgSpec(name: "command", help: "command path, e.g. `tone sweep`", required: false, variadic: true)]),
        CommandSpec(
            path: ["skill"], summary: "Print the built-in earq-setup agent skill (always matches this CLI version).",
            options: [OptSpec(name: "json", kind: .flag, help: "wrap the text in JSON")], output: "text"),
        CommandSpec(
            path: ["skill", "install"],
            summary:
                "Install a small stub skill that tells agents to run `earq skill` (default: ~/.agents/skills and ~/.claude/skills).",
            options: [
                OptSpec(name: "dir", kind: .string, help: "skills directory to install into instead of the defaults")
            ]),
        CommandSpec(
            path: ["status"],
            summary: "Desired/effective state, headphone, slots, IO rate, clipping, tone status, config.",
            daemon: true),
        CommandSpec(
            path: ["doctor"],
            summary: "Read-only install and audio diagnostics (signing, login item, TCC, devices, git repo)."),
        CommandSpec(path: ["devices"], summary: "Output devices (UIDs, rates) and tappable apps.", daemon: true),
        CommandSpec(
            path: ["headphone"], summary: "Show or select the active headphone (restores its remembered A/B slots).",
            args: [ArgSpec(name: "name", help: "headphone to select (`none` clears); omit to show", required: false)],
            daemon: true),
        CommandSpec(
            path: ["use"], summary: "Switch Preset A, Preset B, Off, or detach the audio tap (global off).",
            args: [ArgSpec(name: "state", help: "target state", choices: ["a", "b", "off", "detach"])], daemon: true),
        CommandSpec(
            path: ["slots"], summary: "Assign profiles to slot A and/or B of the active headphone.",
            options: [
                OptSpec(name: "a", kind: .string, help: "profile for slot A (`none` clears)"),
                OptSpec(name: "b", kind: .string, help: "profile for slot B (`none` clears)"),
            ], daemon: true),
        CommandSpec(
            path: ["config"],
            summary: "Get all config, get one key, or set a key (value parsed as JSON when possible).",
            args: [
                ArgSpec(name: "key", help: "dotted key, e.g. sweep.level_dbfs", required: false),
                ArgSpec(name: "value", help: "new value", required: false),
            ], daemon: true),

        CommandSpec(
            path: ["profile", "list"], summary: "List profiles (and headphones).",
            options: [OptSpec(name: "headphone", kind: .string, help: "only this headphone's profiles")]),
        CommandSpec(path: ["profile", "show"], summary: "Print a profile as JSON (with rev).", args: [profileArg()]),
        CommandSpec(
            path: ["profile", "apply"],
            summary: "Validate and write a profile; the daemon crossfades to it if it is active.",
            args: [
                profileArg(),
                ArgSpec(
                    name: "json", help: "profile JSON, a file path, or `-` / omitted for stdin",
                    required: false),
            ],
            options: [
                OptSpec(name: "headphone", kind: .string, help: "store under this headphone"),
                OptSpec(
                    name: "if-rev", kind: .string, help: "refuse unless the stored rev matches (optimistic concurrency)"
                ),
                OptSpec(name: "unlock", kind: .flag, help: "allow editing a locked profile"),
            ]),
        CommandSpec(
            path: ["profile", "simplify"], summary: "Fit adjacent EQ bands into fewer bands within an error budget.",
            args: [profileArg()],
            options: [
                OptSpec(
                    name: "max-error-db", kind: .number, help: "per-ear response error budget in dB",
                    defaultValue: "0.5"),
                OptSpec(
                    name: "within-octaves", kind: .number, help: "maximum separation between band centres",
                    defaultValue: "0.33"),
                OptSpec(name: "dry-run", kind: .flag, help: "report the fit without writing or reloading"),
                OptSpec(name: "if-rev", kind: .string, help: "refuse unless the stored rev matches"),
            ]),
        CommandSpec(
            path: ["profile", "export"], summary: "Export as AutoEq ParametricEQ.txt (JSON-wrapped unless --raw).",
            args: [profileArg()],
            options: [
                OptSpec(name: "raw", kind: .flag, help: "print plain text"),
                OptSpec(
                    name: "allow-lossy", kind: .flag, help: "drop tilt / per-ear bands that the format cannot hold"),
                OptSpec(name: "flatten", kind: .flag, help: "same as --allow-lossy"),
            ]),
        CommandSpec(
            path: ["profile", "curve"], summary: "Combined L/R response, peak boost and steady-state preamp.",
            args: [profileArg()],
            options: [
                OptSpec(
                    name: "at", kind: .hzList, help: "comma-separated frequencies",
                    defaultValue: "60,200,1k,3k,8k,16k")
            ]),
        CommandSpec(
            path: ["profile", "hints"],
            summary: "Measurement-guided scan windows: narrow filters that --up-to left out, ranked and merged.",
            args: [profileArg()],
            options: [
                OptSpec(name: "min-q", kind: .number, help: "only filters at least this narrow", defaultValue: "2"),
                OptSpec(name: "max", kind: .int, help: "at most this many windows", defaultValue: "4"),
                OptSpec(name: "from", kind: .hz, help: "lowest frequency", defaultValue: "800"),
                OptSpec(name: "to", kind: .hz, help: "highest frequency", defaultValue: "16k"),
            ]),

        CommandSpec(
            path: ["autoeq", "search"], summary: "Search the AutoEq index.",
            args: [ArgSpec(name: "query", help: "headphone name", variadic: true)],
            options: [OptSpec(name: "measurer", kind: .string, help: "only this measurer")]),
        CommandSpec(
            path: ["autoeq", "import"], summary: "Import an AutoEq result (by name, file or URL) as a profile.",
            args: [ArgSpec(name: "source", help: "headphone name, local ParametricEQ.txt, or URL")],
            options: [
                OptSpec(name: "name", kind: .string, help: "profile name", required: true),
                OptSpec(name: "headphone", kind: .string, help: "store under this headphone"),
                OptSpec(name: "measurer", kind: .string, help: "pick this measurer when several match"),
                OptSpec(
                    name: "up-to", kind: .hz, help: "keep only filters at or below this frequency (others become hints)"
                ),
                OptSpec(name: "overwrite", kind: .flag, help: "replace an existing (unlocked) profile"),
            ]),

        CommandSpec(
            path: ["tone", "sweep"],
            summary: "Finite sweep through the EQ; ⌘' (sweep.stop_hotkey) or `tone stop` records the stop point.",
            options: [
                OptSpec(name: "from", kind: .hz, help: "start frequency", required: true),
                OptSpec(name: "to", kind: .hz, help: "end frequency", required: true),
                base,
                OptSpec(
                    name: "signal", kind: .choice, help: "test signal (all RMS-matched)", choices: signals,
                    defaultValue: "sweep.signal"),
                OptSpec(
                    name: "channel", kind: .choice, help: "ears", choices: ToneChannel.sweepCases.map(\.rawValue),
                    defaultValue: "both"),
                level,
                OptSpec(
                    name: "loops", kind: .int, help: "repeat 1-8 times with 1 s silence (300 s total max)",
                    defaultValue: "1"),
                pulse, hold, wait,
            ], daemon: true),
        CommandSpec(
            path: ["tone", "audition"],
            summary: "Short OFF-vs-ON (or A-vs-B) comparison burst around a frequency, then silence.",
            options: [
                OptSpec(name: "at", kind: .hz, help: "centre frequency (default: the band's fc)"),
                OptSpec(
                    name: "band", kind: .json,
                    help: #"candidate band, e.g. {"type":"peak","fc_hz":5000,"gain_db":-3,"q":4}"#),
                OptSpec(name: "vs", kind: .json, help: "second candidate (bracket A vs B); needs --band"),
                OptSpec(
                    name: "order", kind: .choice, help: "presentation order",
                    choices: AuditionOrder.allCases.map(\.rawValue),
                    defaultValue: "ab"),
                base,
                OptSpec(
                    name: "signal", kind: .choice, help: "test signal", choices: auditionSignals,
                    defaultValue: "sweep.signal"),
                OptSpec(
                    name: "channel", kind: .choice, help: "ears (alt-lr: left then right)",
                    choices: ToneChannel.allCases.map(\.rawValue), defaultValue: "both"),
                OptSpec(
                    name: "width", kind: .number, help: "sweep width in octaves (0 = fixed tone)",
                    defaultValue: "sweep.audition_width_octaves"),
                OptSpec(
                    name: "burst", kind: .number, help: "seconds per half, 0.5-6 (longer = easier)", defaultValue: "2.5"
                ),
                level, pulse, hold, wait,
            ], daemon: true),
        CommandSpec(
            path: ["tone", "stop"],
            summary: "Stop the tone now (also the ⌘' stop hotkey); returns `stopped_at` for sweeps.",
            daemon: true),
        CommandSpec(path: ["tone", "status"], summary: "Current tone, run outcome and stop points.", daemon: true),

        CommandSpec(
            path: ["train", "windows"], summary: "Flat regions of a headphone's measurement used for EQ school.",
            args: [profileArg(required: false)]),
        CommandSpec(
            path: ["train", "quiz"],
            summary: "Forced-choice round: normal, then the same sound with a peak or dip; the user names it.",
            args: [profileArg("profile (default: slot A)", required: false)],
            options: [
                OptSpec(
                    name: "kind", kind: .choice, help: "fault kind", choices: [FaultKind.peak, .dip].map(\.rawValue),
                    defaultValue: "peak"),
                OptSpec(name: "gain", kind: .number, help: "fault size in dB (0.5-12)", defaultValue: "12"),
                OptSpec(name: "q", kind: .number, help: "fault Q (0.5-20)", defaultValue: "2"),
                OptSpec(
                    name: "signal", kind: .choice, help: "test signal", choices: auditionSignals,
                    defaultValue: "pink-oct"),
                OptSpec(name: "burst", kind: .number, help: "seconds per half, 0.5-6", defaultValue: "2.5"),
                pulse, wait,
            ], daemon: true),
        CommandSpec(
            path: ["train", "next"],
            summary: "Next training step: quiz rounds first, then blind sweeps (adaptive).",
            args: [profileArg("profile the recommended command trains on (default: slot A)", required: false)]),
        CommandSpec(
            path: ["train", "trial"], summary: "Blind training sweep with a hidden fault; graded when it ends.",
            args: [profileArg("profile (default: slot A)", required: false)],
            options: [
                OptSpec(
                    name: "kind", kind: .choice, help: "fault kind (none = catch trial)",
                    choices: FaultKind.allCases.map(\.rawValue), defaultValue: "peak"),
                OptSpec(name: "gain", kind: .number, help: "fault size in dB (0.5-12)", defaultValue: "9"),
                OptSpec(name: "q", kind: .number, help: "fault and sweep placement Q (0.5-20)", defaultValue: "4"),
                OptSpec(
                    name: "signal", kind: .choice, help: "test signal", choices: auditionSignals,
                    defaultValue: "sweep.signal"),
                OptSpec(
                    name: "speed", kind: .number, help: "octaves per second (0-1]",
                    defaultValue: "sweep.octaves_per_second"),
                OptSpec(
                    name: "direction", kind: .choice, help: "sweep direction (up = low to high, down = high to low)",
                    choices: SweepDirection.allCases.map(\.rawValue), defaultValue: "up"),
                OptSpec(
                    name: "window", kind: .int, help: "pin the index from train windows",
                    defaultValue: "first window that fits"),
                OptSpec(name: "fc", kind: .hz, help: "fix the fault frequency (testing only)"),
                OptSpec(name: "seed", kind: .int, help: "reproducible random fault position"),
                OptSpec(
                    name: "tournament-round", kind: .string,
                    help: "opaque round token from tournament next; use only with --wait"),
                pulse, wait,
            ], daemon: true),
        CommandSpec(
            path: ["train", "answer"], summary: "Record what the user said it was; reveals the graded trial.",
            args: [
                ArgSpec(name: "run_id", help: "training run id"),
                ArgSpec(name: "answer", help: "the user's answer", choices: FaultKind.allCases.map(\.rawValue)),
            ]),
        CommandSpec(
            path: ["train", "result"],
            summary: "Graded trial: hit / miss / false alarm, fault position, reaction time.",
            args: [ArgSpec(name: "run_id", help: "training run id")]),

        CommandSpec(
            path: ["train", "tournament", "start"], summary: "Plan a blind, balanced comparison of test signals.",
            args: [profileArg("profile (default: slot A)", required: false)],
            options: [
                OptSpec(
                    name: "signals", kind: .string, help: "distinct frequency-bearing signals, comma-separated",
                    required: true),
                OptSpec(
                    name: "trials", kind: .int, help: "fault trials per signal (2-64); catches are additional",
                    defaultValue: "4"),
                OptSpec(name: "gain", kind: .number, help: "fault size in dB (0.5-12)", defaultValue: "9"),
                OptSpec(name: "q", kind: .number, help: "fault and sweep placement Q (0.5-20)", defaultValue: "4"),
                OptSpec(
                    name: "speed", kind: .number, help: "octaves per second (0-1]",
                    defaultValue: "sweep.octaves_per_second"),
            ]),
        CommandSpec(
            path: ["train", "tournament", "next"], summary: "Get the next blind command without playing it, or done."),
        CommandSpec(
            path: ["train", "tournament", "status"],
            summary: "Show progress and scored rounds (stopped rounds need an answer)."),
        CommandSpec(
            path: ["train", "tournament", "result"], summary: "Compare scores and recommend a signal.",
            options: [
                OptSpec(
                    name: "apply", kind: .flag,
                    help: "set sweep.signal through earqd after all rounds finish and stops are answered")
            ]),
        CommandSpec(
            path: ["train", "tournament", "abort"], summary: "Clear the plan without deleting listener history."),

        CommandSpec(
            path: ["listener", "show"],
            summary: "Listener profile: reaction time, thresholds, best stimulus, recommendations."),
        CommandSpec(
            path: ["listener", "apply"],
            summary: "Write the learned reaction time and best stimulus into the sweep config.",
            daemon: true),
        CommandSpec(
            path: ["listener", "reset"], summary: "Delete all training history.",
            options: [OptSpec(name: "yes", kind: .flag, help: "confirm", required: true)]),
    ]

    /// Commands that run their first sub-command when none is given.
    static let defaultSub: [String: String] = ["listener": "show"]

    public static func spec(_ path: [String]) -> CommandSpec? { all.first { $0.path == path } }

    /// Longest command path matching the leading words of argv.
    public static func match(_ argv: [String]) -> CommandSpec? {
        for n in stride(from: min(argv.count, all.map { $0.path.count }.max() ?? 0), through: 1, by: -1) {
            if let s = spec(Array(argv.prefix(n))) { return s }
        }
        return nil
    }

    static func groups() -> [String] {
        var seen: [String] = []
        for s in all where !seen.contains(s.path[0]) { seen.append(s.path[0]) }
        return seen
    }

    /// Parse argv (after the command path) strictly against the command's spec.
    static func args(_ path: [String], _ argv: [String]) throws -> Args {
        guard let s = spec(path) else {
            let prefix = path.dropLast()
            let subs = Set(
                all.filter { $0.path.starts(with: prefix) && $0.path.count >= path.count }
                    .map { $0.path[path.count - 1] }
            ).sorted()
            throw EarqError(
                "usage",
                "unknown command \(path.joined(separator: " "))"
                    + (subs.isEmpty ? "" : "; expected one of \(subs.joined(separator: "|"))"))
        }
        let a = try Args(argv, opts: s.optionNames, flags: s.flagNames, maxPos: s.maxPositional)
        let required = s.args.filter(\.required).count
        if a.pos.count < required {
            throw EarqError(
                "usage",
                "\(path.joined(separator: " ")) needs <\(s.args[a.pos.count].name)>; see earq \(path.joined(separator: " ")) --help"
            )
        }
        for (i, arg) in s.args.enumerated() where i < a.pos.count {
            if let c = arg.choices, !c.contains(a.pos[i]) {
                throw EarqError("usage", "<\(arg.name)> must be one of \(c.joined(separator: "|"))")
            }
        }
        for o in s.options where o.required && (o.kind == .flag ? !a.flags.contains(o.name) : a.opts[o.name] == nil) {
            throw EarqError("usage", "--\(o.name) is required; see earq \(path.joined(separator: " ")) --help")
        }
        return a
    }

    public static func json(_ s: CommandSpec) -> JSONValue {
        func opt(_ x: String?) -> JSONValue { x.map { .string($0) } ?? .null }
        var o: [String: JSONValue] = [
            "command": .string(s.path.joined(separator: " ")),
            "summary": .string(s.summary),
            "usage": .string(usage(s)),
            "needs_daemon": .bool(s.daemon),
            "output": .string(s.output),
            "args": .array(
                s.args.map { a in
                    .object([
                        "name": .string(a.name), "help": .string(a.help), "required": .bool(a.required),
                        "variadic": .bool(a.variadic),
                        "choices": a.choices.map { .array($0.map { .string($0) }) } ?? .null,
                    ])
                }),
            "options": .array(
                s.options.map { x in
                    .object([
                        "name": .string("--\(x.name)"), "type": .string(x.kind.rawValue), "help": .string(x.help),
                        "required": .bool(x.required),
                        "choices": x.choices.map { .array($0.map { .string($0) }) } ?? .null,
                        "default": opt(x.defaultValue),
                    ])
                }),
        ]
        if let d = defaultSub[s.path[0]], s.path.count == 2, s.path[1] == d { o["default_subcommand"] = .bool(true) }
        return .object(o)
    }

    public static func usage(_ s: CommandSpec) -> String {
        var parts = ["earq"] + s.path
        for a in s.args {
            let n = a.choices.map { $0.joined(separator: "|") } ?? "<\(a.name)>"
            parts.append((a.required ? n : "[\(n)]") + (a.variadic ? "..." : ""))
        }
        for o in s.options {
            let v: String
            switch o.kind {
            case .flag: v = ""
            case .choice: v = " " + (o.choices ?? []).joined(separator: "|")
            default: v = " <\(o.kind.rawValue)>"
            }
            parts.append(o.required ? "--\(o.name)\(v)" : "[--\(o.name)\(v)]")
        }
        return parts.joined(separator: " ")
    }

    /// `earq help [path...]`: everything, a group (`tone`), or one command (`tone sweep`).
    public static func help(_ path: [String]) throws -> JSONValue {
        let picked = path.isEmpty ? all : all.filter { Array($0.path.prefix(path.count)) == path }
        guard !picked.isEmpty else {
            throw EarqError("usage", "no command \(path.joined(separator: " ")); try `earq help`")
        }
        if picked.count == 1, picked[0].path == path { return json(picked[0]) }
        return .object([
            "version": .string(EarqVersion.current),
            "about": .string(
                "earq: agent-driven headphone EQ. Every command prints JSON on stdout; errors exit 1 "
                    + "(2 for usage) with {\"error\",\"message\"}. Frequencies accept 1000, 1k or 1kHz. "
                    + "`earq <command> --help` describes one command; `earq skill` prints the setup workflow."),
            "commands": .array(picked.map(json)),
        ])
    }
}

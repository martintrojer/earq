import Foundation
@_exported import earq_dsp

// MARK: - Profile

public enum BandType: String, Codable, Sendable { case peak, lowshelf, highshelf }
public enum BandChannel: String, Codable, Sendable { case both, left, right }

public struct Band: Codable, Equatable, Sendable {
    public var id: String
    public var type: BandType
    public var fcHz: Double
    public var gainDb: Double
    public var q: Double
    public var channel: BandChannel
    public var enabled: Bool

    public init(
        id: String, type: BandType, fcHz: Double, gainDb: Double, q: Double,
        channel: BandChannel = .both, enabled: Bool = true
    ) {
        self.id = id; self.type = type; self.fcHz = fcHz; self.gainDb = gainDb
        self.q = q; self.channel = channel; self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case id, type, q, channel, enabled
        case fcHz = "fc_hz"
        case gainDb = "gain_db"
    }
}

public struct Tilt: Codable, Equatable, Sendable {
    public var db: Double
    public var excludeMid: Bool
    public init(db: Double = 0, excludeMid: Bool = false) { self.db = db; self.excludeMid = excludeMid }
    enum CodingKeys: String, CodingKey {
        case db
        case excludeMid = "exclude_mid"
    }
}

public struct Profile: Codable, Equatable, Sendable {
    public var name: String
    public var preampDb: Double
    public var locked: Bool
    public var rev: String
    public var tilt: Tilt
    public var bands: [Band]
    public var source: String?
    /// Filters from the full measurement that `--up-to` left out. Never applied; used by `earq profile hints`.
    public var hints: [Band]?

    public init(
        name: String, preampDb: Double = 0, locked: Bool = false, rev: String = "0",
        tilt: Tilt = Tilt(), bands: [Band] = [], source: String? = nil, hints: [Band]? = nil
    ) {
        self.name = name; self.preampDb = preampDb; self.locked = locked; self.rev = rev
        self.tilt = tilt; self.bands = bands; self.source = source; self.hints = hints
    }

    enum CodingKeys: String, CodingKey {
        case name, locked, rev, tilt, bands, source, hints
        case preampDb = "preamp_db"
    }
}

// MARK: - Config

public enum EarqState: String, Codable, Sendable { case a, b, off, detached }
public enum HeadroomMode: String, Codable, Sendable { case profile, auto }

public struct Config: Codable, Equatable, Sendable {
    public struct Slots: Codable, Equatable, Sendable {
        public var a: String?
        public var b: String?
        public init(a: String? = nil, b: String? = nil) { self.a = a; self.b = b }

        /// Omitted keys fall back to documented defaults.
        public init(from decoder: Decoder) throws {
            let d = Self()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            a = try c.decodeIfPresent(String.self, forKey: .a) ?? d.a
            b = try c.decodeIfPresent(String.self, forKey: .b) ?? d.b
        }
    }
    public struct Output: Codable, Equatable, Sendable {
        public var device: String?
        public init(device: String? = nil) { self.device = device }

        /// Omitted keys fall back to documented defaults.
        public init(from decoder: Decoder) throws {
            let d = Self()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            device = try c.decodeIfPresent(String.self, forKey: .device) ?? d.device
        }
    }
    public struct Input: Codable, Equatable, Sendable {
        public var source: InputSource
        public init(source: InputSource = .app(bundleID: "com.apple.Music")) { self.source = source }

        /// Omitted keys fall back to documented defaults.
        public init(from decoder: Decoder) throws {
            let d = Self()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            source = c.contains(.source) ? try c.decode(InputSource.self, forKey: .source) : d.source
        }
    }
    public struct Switch: Codable, Equatable, Sendable {
        public var crossfadeMs: Double
        public var levelMatch: Bool
        public var toggleHotkey: String?
        public var cycleHotkey: String?
        public init(
            crossfadeMs: Double = 10, levelMatch: Bool = false, toggleHotkey: String? = nil, cycleHotkey: String? = nil
        ) {
            self.crossfadeMs = crossfadeMs; self.levelMatch = levelMatch
            self.toggleHotkey = toggleHotkey; self.cycleHotkey = cycleHotkey
        }
        enum CodingKeys: String, CodingKey {
            case crossfadeMs = "crossfade_ms"
            case levelMatch = "level_match"
            case toggleHotkey = "toggle_hotkey"
            case cycleHotkey = "cycle_hotkey"
        }

        /// Omitted keys fall back to documented defaults.
        public init(from decoder: Decoder) throws {
            let d = Self()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            crossfadeMs = c.contains(.crossfadeMs) ? try c.decode(Double.self, forKey: .crossfadeMs) : d.crossfadeMs
            levelMatch = c.contains(.levelMatch) ? try c.decode(Bool.self, forKey: .levelMatch) : d.levelMatch
            toggleHotkey = try c.decodeIfPresent(String.self, forKey: .toggleHotkey)
            cycleHotkey = try c.decodeIfPresent(String.self, forKey: .cycleHotkey)
        }
    }
    public struct Headroom: Codable, Equatable, Sendable {
        public var mode: HeadroomMode
        public init(mode: HeadroomMode = .profile) { self.mode = mode }

        /// Omitted keys fall back to documented defaults.
        public init(from decoder: Decoder) throws {
            let d = Self()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mode = c.contains(.mode) ? try c.decode(HeadroomMode.self, forKey: .mode) : d.mode
        }
    }
    public struct Profiles: Codable, Equatable, Sendable {
        /// nil: `<support dir>/profiles`, so it follows EARQ_SUPPORT_DIR.
        public var dir: String?
        public init(dir: String? = nil) { self.dir = dir }

        /// 0.1-0.3 wrote the default path explicitly; treat it as "automatic".
        static let legacyDefault = "~/Library/Application Support/earq/profiles"
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let v = try c.decodeIfPresent(String.self, forKey: .dir)
            dir = v == Self.legacyDefault ? nil : v
        }
    }
    public struct AutoEq: Codable, Equatable, Sendable {
        public var source: String
        public var measurers: [String]
        public var formFactor: String?
        /// nil: `<support dir>/autoeq-cache`, so it follows EARQ_SUPPORT_DIR.
        public var cacheDir: String?
        public init(
            source: String = "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results",
            measurers: [String] = [], formFactor: String? = nil,
            cacheDir: String? = nil
        ) {
            self.source = source; self.measurers = measurers
            self.formFactor = formFactor; self.cacheDir = cacheDir
        }
        enum CodingKeys: String, CodingKey {
            case source, measurers
            case formFactor = "form_factor"
            case cacheDir = "cache_dir"
        }

        /// Omitted keys fall back to documented defaults.
        public init(from decoder: Decoder) throws {
            let d = Self()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            source = c.contains(.source) ? try c.decode(String.self, forKey: .source) : d.source
            measurers = c.contains(.measurers) ? try c.decode([String].self, forKey: .measurers) : d.measurers
            // "" and null both mean "any form factor"
            formFactor = try c.decodeIfPresent(String.self, forKey: .formFactor).flatMap { $0.isEmpty ? nil : $0 }
            let cd = try c.decodeIfPresent(String.self, forKey: .cacheDir)
            cacheDir = cd == "~/Library/Application Support/earq/autoeq-cache" ? nil : cd  // legacy explicit default
        }
    }
    public struct Sweep: Codable, Equatable, Sendable {
        public var signal: Signal
        public var octavesPerSecond: Double
        public var reactionMs: Double
        public var auditionWidthOctaves: Double
        public var levelDbfs: Double
        public var stopHotkey: String
        public var pulse: Bool
        /// Values `sweep.reaction_ms` may take.
        public static let reactionMsRange: ClosedRange<Double> = 0...10000
        public init(
            signal: Signal = .pinkThird, octavesPerSecond: Double = 0.12,
            reactionMs: Double = 1500, auditionWidthOctaves: Double = 0.67,
            levelDbfs: Double = -45, stopHotkey: String = "cmd+'", pulse: Bool = false
        ) {
            self.signal = signal; self.octavesPerSecond = octavesPerSecond
            self.reactionMs = reactionMs; self.auditionWidthOctaves = auditionWidthOctaves
            self.levelDbfs = levelDbfs; self.stopHotkey = stopHotkey; self.pulse = pulse
        }
        enum CodingKeys: String, CodingKey {
            case signal
            case octavesPerSecond = "octaves_per_second"
            case reactionMs = "reaction_ms"
            case auditionWidthOctaves = "audition_width_octaves"
            case levelDbfs = "level_dbfs"
            case stopHotkey = "stop_hotkey"
            case pulse
        }

        /// Omitted keys fall back to documented defaults.
        public init(from decoder: Decoder) throws {
            let d = Self()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            signal = c.contains(.signal) ? try c.decode(Signal.self, forKey: .signal) : d.signal
            octavesPerSecond =
                c.contains(.octavesPerSecond)
                ? try c.decode(Double.self, forKey: .octavesPerSecond) : d.octavesPerSecond
            reactionMs = c.contains(.reactionMs) ? try c.decode(Double.self, forKey: .reactionMs) : d.reactionMs
            auditionWidthOctaves =
                c.contains(.auditionWidthOctaves)
                ? try c.decode(Double.self, forKey: .auditionWidthOctaves) : d.auditionWidthOctaves
            levelDbfs = c.contains(.levelDbfs) ? try c.decode(Double.self, forKey: .levelDbfs) : d.levelDbfs
            stopHotkey = c.contains(.stopHotkey) ? try c.decode(String.self, forKey: .stopHotkey) : d.stopHotkey
            // 0.2.0 wrote its default chord into every config; treat it as "use the current default".
            if stopHotkey == "ctrl+opt+cmd+x" { stopHotkey = d.stopHotkey }
            pulse = c.contains(.pulse) ? try c.decode(Bool.self, forKey: .pulse) : d.pulse
        }
    }
    public struct Log: Codable, Equatable, Sendable {
        public var level: LogLevel
        public init(level: LogLevel = .info) { self.level = level }

        /// Omitted keys fall back to documented defaults.
        public init(from decoder: Decoder) throws {
            let d = Self()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            level = c.contains(.level) ? try c.decode(LogLevel.self, forKey: .level) : d.level
        }
    }

    public var state: EarqState
    public var headphone: String?
    public var headphones: [String: Slots]
    public var slots: Slots
    public var output: Output
    public var input: Input
    public var `switch`: Switch
    public var headroom: Headroom
    public var profiles: Profiles
    public var autoeq: AutoEq
    public var sweep: Sweep
    public var log: Log
    public var launchAtLogin: Bool

    public init(
        state: EarqState = .detached, headphone: String? = nil, headphones: [String: Slots] = [:],
        slots: Slots = .init(), output: Output = .init(),
        input: Input = .init(), switch sw: Switch = .init(), headroom: Headroom = .init(),
        profiles: Profiles = .init(), autoeq: AutoEq = .init(), sweep: Sweep = .init(),
        log: Log = .init(), launchAtLogin: Bool = true
    ) {
        self.state = state; self.headphone = headphone; self.headphones = headphones
        self.slots = slots; self.output = output; self.input = input
        self.switch = sw; self.headroom = headroom; self.profiles = profiles
        self.autoeq = autoeq; self.sweep = sweep; self.log = log; self.launchAtLogin = launchAtLogin
    }

    enum CodingKeys: String, CodingKey {
        case state, headphone, headphones, slots, output, input, `switch`, headroom, profiles, autoeq, sweep, log
        case launchAtLogin = "launch_at_login"
    }

    /// Missing keys fall back to defaults so hand-edited partial configs load.
    public init(from decoder: Decoder) throws {
        let d = Config()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = c.contains(.state) ? try c.decode(EarqState.self, forKey: .state) : d.state
        headphone = try c.decodeIfPresent(String.self, forKey: .headphone)
        headphones = c.contains(.headphones) ? try c.decode([String: Slots].self, forKey: .headphones) : d.headphones
        slots = c.contains(.slots) ? try c.decode(Slots.self, forKey: .slots) : d.slots
        output = c.contains(.output) ? try c.decode(Output.self, forKey: .output) : d.output
        input = c.contains(.input) ? try c.decode(Input.self, forKey: .input) : d.input
        `switch` = c.contains(.switch) ? try c.decode(Switch.self, forKey: .switch) : d.switch
        headroom = c.contains(.headroom) ? try c.decode(Headroom.self, forKey: .headroom) : d.headroom
        profiles = c.contains(.profiles) ? try c.decode(Profiles.self, forKey: .profiles) : d.profiles
        autoeq = c.contains(.autoeq) ? try c.decode(AutoEq.self, forKey: .autoeq) : d.autoeq
        sweep = c.contains(.sweep) ? try c.decode(Sweep.self, forKey: .sweep) : d.sweep
        log = c.contains(.log) ? try c.decode(Log.self, forKey: .log) : d.log
        launchAtLogin = c.contains(.launchAtLogin) ? try c.decode(Bool.self, forKey: .launchAtLogin) : d.launchAtLogin
    }
}

// MARK: - Tone / marks

public struct Mark: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case peak, dip, stop }
    public var runId: String
    public var kind: Kind
    public var rawHz: Double
    public var adjustedHz: Double
    public var timestampMs: Double
    public init(runId: String, kind: Kind, rawHz: Double, adjustedHz: Double, timestampMs: Double) {
        self.runId = runId; self.kind = kind; self.rawHz = rawHz
        self.adjustedHz = adjustedHz; self.timestampMs = timestampMs
    }
    enum CodingKeys: String, CodingKey {
        case kind
        case runId = "run_id"
        case rawHz = "raw_hz"
        case adjustedHz = "adjusted_hz"
        case timestampMs = "timestamp_ms"
    }
}

// MARK: - IPC

/// Minimal JSON value for free-form IPC params/results.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Double.self) {
            self = .number(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([JSONValue].self) {
            self = .array(v)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

public struct IPCRequest: Codable, Equatable, Sendable {
    public var id: String
    public var method: String  // e.g. "use", "slots", "config", "tone.sweep", "status"
    public var params: [String: JSONValue]
    public init(id: String = UUID().uuidString, method: String, params: [String: JSONValue] = [:]) {
        self.id = id; self.method = method; self.params = params
    }
}

public struct IPCError: Codable, Equatable, Sendable {
    public var code: String  // e.g. "daemon_not_running", "locked", "rev_mismatch"
    public var message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
}

public struct IPCResponse: Codable, Equatable, Sendable {
    public var id: String?  // nil when the request could not be parsed far enough to read its id
    public var ok: Bool
    public var result: JSONValue?
    public var error: IPCError?
    public init(id: String?, ok: Bool, result: JSONValue? = nil, error: IPCError? = nil) {
        self.id = id; self.ok = ok; self.result = result; self.error = error
    }
    public static func success(id: String, _ result: JSONValue? = nil) -> IPCResponse {
        .init(id: id, ok: true, result: result)
    }
    public static func failure(id: String?, code: String, message: String) -> IPCResponse {
        .init(id: id, ok: false, error: IPCError(code: code, message: message))
    }
}

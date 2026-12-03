import Foundation
import earq_dsp

// MARK: - Shared value types
//
// Closed sets that used to travel as strings. Each is String-backed, so the JSON on the
// wire (config.json, listener.json, IPC, CLI output) is unchanged.

/// Sweep direction for training trials (upward = low→high, downward = high→low).
public enum SweepDirection: String, Codable, CaseIterable, Sendable {
    case up, down
}

/// A test signal. Every per-signal fact lives here.
public enum Signal: String, Codable, CaseIterable, Sendable {
    case pinkThird = "pink-third"
    case pinkSixth = "pink-sixth"
    case pinkOct = "pink-oct"
    case sine
    case warble
    case pink

    /// Band edge relative to the centre (1 = no band). Used for the Nyquist check.
    public var edgeRatio: Double {
        switch self {
        case .pinkThird: return pow(2, 1.0 / 6)
        case .pinkSixth: return pow(2, 1.0 / 12)
        case .pinkOct: return 2.0.squareRoot()
        case .warble: return 1.05
        case .sine, .pink: return 1
        }
    }

    /// Half the signal's width in octaves, for deciding when a fault becomes audible.
    public var halfWidthOctaves: Double {
        switch self {
        case .pinkOct: return 0.5
        case .pinkThird: return 1.0 / 6
        case .pinkSixth: return 1.0 / 12
        case .warble: return 0.035
        case .sine, .pink: return 0
        }
    }

    /// Broadband pink has no frequency: no stop point, no audition.
    public var hasFrequency: Bool { self != .pink }

    public static var auditionCases: [Signal] { allCases.filter(\.hasFrequency) }

    /// This signal if it has a frequency, else pink-third: what auditions and training play by default.
    public var withFrequency: Signal { hasFrequency ? self : .pinkThird }

    public var dsp: earq_signal {
        switch self {
        case .sine: return EARQ_SIG_SINE
        case .pinkThird: return EARQ_SIG_PINK_THIRD
        case .pinkOct: return EARQ_SIG_PINK_OCT
        case .pink: return EARQ_SIG_PINK
        case .warble: return EARQ_SIG_WARBLE
        case .pinkSixth: return EARQ_SIG_PINK_SIXTH
        }
    }

    /// Short label for the menubar.
    public var shortLabel: String {
        switch self {
        case .pinkThird: return "pink-1/3"
        case .pinkSixth: return "pink-1/6"
        case .pinkOct: return "pink-1/1"
        default: return rawValue
        }
    }
}

/// What a training fault (or the user's answer) is.
public enum FaultKind: String, Codable, CaseIterable, Sendable {
    case peak, dip, none
}

/// A hidden training fault: nothing (a catch trial) or a peaking band whose gain sign says peak or dip.
public enum Fault: Equatable, Sendable {
    case none
    case band(fcHz: Double, gainDb: Double, q: Double)

    public var kind: FaultKind {
        switch self {
        case .none: return .none
        case .band(_, let g, _): return g < 0 ? .dip : .peak
        }
    }
    public var fcHz: Double? { if case .band(let f, _, _) = self { return f } else { return nil } }
    public var gainDb: Double { if case .band(_, let g, _) = self { return g } else { return 0 } }
    public var q: Double { if case .band(_, _, let q) = self { return q } else { return 0 } }
}

public enum TrainingMode: String, Codable, CaseIterable, Sendable {
    case hunt  // blind sweep, press the stop key
    case quiz  // forced choice: was it a peak or a dip?
}

public enum TrialOutcome: String, Codable, CaseIterable, Sendable {
    case hit, miss
    case tooEarly = "too_early"
    case tooLate = "too_late"
    case falseAlarm = "false_alarm"
    case correctRejection = "correct_rejection"
}

public enum QuizOutcome: String, Codable, Sendable {
    case awaitingAnswer = "awaiting_answer"
    case correct, wrong
}

// MARK: tones

public enum ToneKind: String, Codable, Sendable { case sweep, audition }

public enum ToneChannel: String, Codable, CaseIterable, Sendable {
    case both, left, right
    case altLR = "alt-lr"  // auditions only: left, then right

    public static var sweepCases: [ToneChannel] { [.both, .left, .right] }

    public var dsp: earq_channel? {
        switch self {
        case .both: return EARQ_CH_BOTH
        case .left: return EARQ_CH_LEFT
        case .right: return EARQ_CH_RIGHT
        case .altLR: return nil
        }
    }
    public var auditionDsp: earq_audition_channel {
        switch self {
        case .both: return EARQ_AUD_CH_BOTH
        case .left: return EARQ_AUD_CH_LEFT
        case .right: return EARQ_AUD_CH_RIGHT
        case .altLR: return EARQ_AUD_CH_ALT_LR
        }
    }
}

public enum AuditionOrder: String, Codable, CaseIterable, Sendable {
    case ab, ba, abab
    public var dsp: earq_audition_order {
        switch self {
        case .ab: return EARQ_ORDER_AB
        case .ba: return EARQ_ORDER_BA
        case .abab: return EARQ_ORDER_ABAB
        }
    }
    public var comparisons: Int { self == .abab ? 4 : 2 }
}

/// Which EQ a tone plays through (`--on`); absent = whatever is playing now.
public enum ToneBase: String, Codable, CaseIterable, Sendable {
    case a, b, off
    public var dsp: earq_tone_base {
        switch self {
        case .a: return EARQ_TONE_BASE_A
        case .b: return EARQ_TONE_BASE_B
        case .off: return EARQ_TONE_BASE_OFF
        }
    }
}

public enum ToneStatusKind: String, Codable, Sendable {
    case idle, running
    case armedRequired = "armed_required"
}

// MARK: daemon state

/// System Audio Recording permission as earqd infers it (there is no public API to query it).
public enum TCCState: String, Codable, Sendable { case unknown, granted, denied }

/// `SMAppService.mainApp.status`, as text on the wire.
public enum LoginItemStatus: String, Codable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
}

/// The global stop hotkey, as reported by the menubar.
public enum HotkeyState: Equatable, Sendable {
    case idle
    case registered
    case failed(String)
    case unavailable(String)

    public var text: String {
        switch self {
        case .idle: return "idle"
        case .registered: return "registered"
        case .failed(let why): return "failed: \(why)"
        case .unavailable(let why): return "unavailable: \(why)"
        }
    }
}

/// `earq doctor` check result.
public enum CheckStatus: String, Codable, Sendable {
    case ok, warn, error
    case unknown  // could not be verified (e.g. the daemon is not running)
}

public enum LogLevel: String, Codable, CaseIterable, Sendable {
    case debug, info, warn, error

    /// Accepts "warning" as an alias for "warn".
    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let v = Self(rawValue: s == "warning" ? "warn" : s) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "log.level must be debug|info|warn|error"))
        }
        self = v
    }

    var rank: Int { Self.allCases.firstIndex(of: self)! }
    public func allows(_ other: LogLevel) -> Bool { other.rank >= rank }
}

/// What earqd taps: one app, by bundle ID, or every app except earqd itself.
public enum InputSource: Codable, Equatable, Sendable {
    case app(bundleID: String)
    case system

    public init(_ s: String) { self = s == "system" ? .system : .app(bundleID: s) }
    public var text: String {
        switch self {
        case .system: return "system"
        case .app(let id): return id
        }
    }
    public init(from decoder: Decoder) throws { self.init(try decoder.singleValueContainer().decode(String.self)) }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(text)
    }

    /// The menubar label.
    public var label: String {
        switch self {
        case .system: return "all apps"
        case .app(bundleID: "com.apple.Music"): return "Music"
        case .app(let id): return id
        }
    }
}

/// The menubar status item text: the headphone's short name (after the last "-", e.g. `ar5000`
/// for `aune-ar5000`), then the preset unless it is the default A, and ♪ while a tone plays.
public enum MenubarTitle {
    static let maxHeadphone = 16
    public static func text(state: EarqState, headphone: String?, toneRunning: Bool) -> String {
        let preset: String?
        switch state {
        case .a: preset = nil
        case .b: preset = "B"
        case .off: preset = "Off"
        case .detached: preset = "–"
        }
        var parts: [String] = []
        if let h = headphone, let last = h.split(separator: "-").last.map(String.init), !last.isEmpty {
            parts.append(last.count > maxHeadphone ? String(last.prefix(maxHeadphone - 1)) + "…" : last)
        }
        if let preset { parts.append(preset) }
        let t = parts.joined(separator: " · ")
        return toneRunning ? (t.isEmpty ? "♪" : t + " ♪") : t
    }
}

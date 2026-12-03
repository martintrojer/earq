import Foundation

// MARK: - Listener profile: what the tool learns about the person listening.
//
// Stored once per user (not per headphone) in `<support>/listener.json`. Every
// training trial is kept raw; all statistics and recommendations are derived on
// read, so the rules can improve without migrating data.

public struct Trial: Codable, Equatable, Sendable {
    public var runId: String
    public var date: String  // ISO 8601
    public var headphone: String?
    public var profile: String?
    public var signal: Signal
    public var pulse: Bool
    public var ops: Double  // sweep speed, octaves per second (0 for quiz rounds)
    public var fault: Fault
    public var fromHz: Double, toHz: Double
    public var detected: Bool  // the user pressed stop
    public var stopHz: Double?  // raw rendered frequency at the stop
    public var reactionMs: Double?  // time from the fault's audible onset to the stop (hits only)
    public var answer: FaultKind?  // what the user said it was; nil until they answer
    public var mode: TrainingMode
    public var outcome: TrialOutcome?  // hunt grade when recorded (stats always re-grade); nil for quiz rounds

    public init(
        runId: String, date: String, headphone: String?, profile: String?, signal: Signal, pulse: Bool,
        ops: Double, fault: Fault, fromHz: Double, toHz: Double, detected: Bool, stopHz: Double?,
        reactionMs: Double?, answer: FaultKind? = nil, mode: TrainingMode = .hunt, outcome: TrialOutcome? = nil
    ) {
        self.runId = runId; self.date = date; self.headphone = headphone; self.profile = profile
        self.signal = signal; self.pulse = pulse; self.ops = ops; self.fault = fault
        self.fromHz = fromHz; self.toHz = toHz; self.detected = detected
        self.stopHz = stopHz; self.reactionMs = reactionMs; self.answer = answer; self.mode = mode
        self.outcome = outcome
    }

    public var kind: FaultKind { fault.kind }
    public var fcHz: Double? { fault.fcHz }
    public var gainDb: Double { fault.gainDb }
    public var q: Double { fault.q }

    // The fault is stored flat (kind, fc_hz, gain_db, q) so listener.json stays readable and stable.
    enum CodingKeys: String, CodingKey {
        case date, headphone, profile, signal, pulse, ops, kind, q, detected, answer, mode, outcome
        case runId = "run_id"
        case gainDb = "gain_db"
        case fcHz = "fc_hz"
        case fromHz = "from_hz"
        case toHz = "to_hz"
        case stopHz = "stop_hz"
        case reactionMs = "reaction_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runId = try c.decode(String.self, forKey: .runId)
        date = try c.decode(String.self, forKey: .date)
        headphone = try c.decodeIfPresent(String.self, forKey: .headphone)
        profile = try c.decodeIfPresent(String.self, forKey: .profile)
        signal = try c.decode(Signal.self, forKey: .signal)
        pulse = try c.decode(Bool.self, forKey: .pulse)
        ops = try c.decode(Double.self, forKey: .ops)
        let kind = try c.decode(FaultKind.self, forKey: .kind)
        if kind == .none {
            fault = .none
        } else {
            let gain = try c.decode(Double.self, forKey: .gainDb)
            // the sign carries peak/dip; normalize records whose sign and kind disagree
            fault = .band(
                fcHz: try c.decode(Double.self, forKey: .fcHz), gainDb: kind == .dip ? -abs(gain) : abs(gain),
                q: try c.decode(Double.self, forKey: .q))
        }
        fromHz = try c.decode(Double.self, forKey: .fromHz)
        toHz = try c.decode(Double.self, forKey: .toHz)
        detected = try c.decode(Bool.self, forKey: .detected)
        stopHz = try c.decodeIfPresent(Double.self, forKey: .stopHz)
        reactionMs = try c.decodeIfPresent(Double.self, forKey: .reactionMs)
        answer = try c.decodeIfPresent(FaultKind.self, forKey: .answer)
        mode = try c.decodeIfPresent(TrainingMode.self, forKey: .mode) ?? .hunt  // early 0.3.0 files had no mode
        outcome = try c.decodeIfPresent(TrialOutcome.self, forKey: .outcome)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(runId, forKey: .runId)
        try c.encode(date, forKey: .date)
        try c.encodeIfPresent(headphone, forKey: .headphone)
        try c.encodeIfPresent(profile, forKey: .profile)
        try c.encode(signal, forKey: .signal)
        try c.encode(pulse, forKey: .pulse)
        try c.encode(ops, forKey: .ops)
        try c.encode(kind, forKey: .kind)
        try c.encode(gainDb, forKey: .gainDb)
        try c.encode(q, forKey: .q)
        try c.encodeIfPresent(fcHz, forKey: .fcHz)
        try c.encode(fromHz, forKey: .fromHz)
        try c.encode(toHz, forKey: .toHz)
        try c.encode(detected, forKey: .detected)
        try c.encodeIfPresent(stopHz, forKey: .stopHz)
        try c.encodeIfPresent(reactionMs, forKey: .reactionMs)
        try c.encodeIfPresent(answer, forKey: .answer)
        try c.encode(mode, forKey: .mode)
        try c.encodeIfPresent(outcome, forKey: .outcome)
    }

    public var isQuiz: Bool { mode == .quiz }
    /// Precise enough to learn reaction time and localization from (audible spread <= 0.2 octave).
    public var isPrecise: Bool { Self.spreadOctaves(signal: signal, q: q) <= 0.2 }
    /// A blind sweep whose fault was found in time.
    public var hit: Bool { !isQuiz && kind != .none && detected && reactionMs != nil }
    /// A quiz round the user named correctly.
    public var correct: Bool { isQuiz && answer != nil && answer == kind }
    public var quizOutcome: QuizOutcome? {
        guard isQuiz else { return nil }
        guard answer != nil else { return .awaitingAnswer }
        return correct ? .correct : .wrong
    }
    /// Stimulus key used to compare test-tone styles, e.g. "pink-third@0.12" or "warble+pulse@0.06".
    public var stimulus: String { Self.stimulusKey(signal: signal, pulse: pulse, ops: ops) }
    /// The one place stimulus keys are built (trials and the training curriculum must agree).
    public static func stimulusKey(signal: Signal, pulse: Bool, ops: Double) -> String {
        "\(signal.rawValue)\(pulse ? "+pulse" : "")@\(fmt(ops))"
    }

    /// Half-width in octaves of the region where the fault is audible in this signal: the
    /// fault's -3 dB half-bandwidth plus the signal's own half-width, halved (the edge of that
    /// overlap is barely audible). Capped at half an octave.
    public static func spreadOctaves(signal: Signal, q: Double) -> Double {
        let fault = q > 0 ? AutoEq.bandwidthOctaves(q: q) / 2 : 0
        return min(0.5, (signal.halfWidthOctaves + fault) / 2)
    }

    /// The same trial graded by the current rules from its raw data (fault, stop point, signal),
    /// so improved grading applies to old history too. Quiz rounds are graded by their answer.
    public func regraded() -> Trial {
        guard !isQuiz else { return self }
        var t = self
        let g = Self.grade(fault: fault, fromHz: fromHz, toHz: toHz, ops: ops, stopHz: stopHz, signal: signal)
        t.detected = g.detected; t.reactionMs = g.reactionMs; t.outcome = g.outcome
        return t
    }

    public var isDownward: Bool { fromHz > toHz }

    /// Where the fault becomes audible in the sweep's direction of travel.
    public var onsetHz: Double? {
        fcHz.map {
            let factor = pow(2, Self.spreadOctaves(signal: signal, q: q))
            return isDownward ? $0 * factor : $0 / factor
        }
    }

    /// Grades a finished training sweep (upward or downward).
    /// - A stop in the first `lead` seconds is `too_early` (people react to the sweep starting).
    /// - The fault counts from its audible onset (`spreadOctaves` before `fc` in the direction of
    ///   travel, so wide faults and broad signals are not penalised), and a hit must come 0.15 s
    ///   or more after the onset and within `tail` seconds after the fault's audible end.
    ///   Reaction time is measured from the onset.
    public static func grade(
        fault: Fault, fromHz: Double, toHz: Double? = nil, ops: Double, stopHz: Double?, signal: Signal = .sine,
        lead: Double = 1.5, tail: Double = 3
    ) -> (detected: Bool, reactionMs: Double?, outcome: TrialOutcome) {
        guard let stop = stopHz else { return (false, nil, fault == .none ? .correctRejection : .miss) }
        let dir: Double = (toHz ?? .infinity) < fromHz ? -1 : 1
        guard case .band(let fc, _, let q) = fault,
            dir * log2(fc / fromHz) > 0,
            toHz.map({ dir * log2($0 / fc) > 0 }) ?? true
        else { return (true, nil, .falseAlarm) }
        if dir * log2(stop / fromHz) / ops < lead { return (true, nil, .tooEarly) }
        let spread = spreadOctaves(signal: signal, q: q)
        let onset = fc * pow(2, -dir * spread), end = fc * pow(2, dir * spread)
        let fromOnset = dir * log2(stop / onset) / ops
        if fromOnset < 0.15 { return (true, nil, .tooEarly) }
        if dir * log2(stop / end) / ops > tail { return (true, nil, .tooLate) }
        return (true, fromOnset * 1000, .hit)
    }
}

public struct ListenerProfile: Codable, Equatable, Sendable {
    public var version: Int
    public var trials: [Trial]
    public init(version: Int = 1, trials: [Trial] = []) { self.version = version; self.trials = trials }
}

public struct ListenerStore: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func load() throws -> ListenerProfile {
        let data: Data
        do { data = try Data(contentsOf: url) } catch let e as CocoaError where e.code == .fileReadNoSuchFile {
            return ListenerProfile()
        } catch {
            throw EarqError("listener_invalid", "listener.json: \(error)")
        }
        do { return try JSONDecoder().decode(ListenerProfile.self, from: data) } catch {
            throw EarqError("listener_invalid", "listener.json: \(error)")
        }
    }

    /// Read-modify-write under an flock, so the daemon (grading) and CLI (answers, reset) never race.
    @discardableResult
    public func update(_ body: (inout ListenerProfile) throws -> Void) throws -> ListenerProfile {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent(".listener.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw EarqError("lock_failed", "cannot open listener lock") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw EarqError("lock_failed", "flock failed") }
        defer { flock(fd, LOCK_UN) }
        var p = try load()
        try body(&p)
        if p.trials.count > 2000 { p.trials.removeFirst(p.trials.count - 2000) }
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(p).write(to: url, options: .atomic)
        return p
    }
}

// MARK: - Statistics and recommendations

public enum ListenerStats {
    public struct Level: Sendable { public var gainDb: Double; public var trials: Int; public var hits: Int }
    public struct Stimulus: Sendable {
        public var key: String, signal: Signal, pulse: Bool, ops: Double
        public var trials: Int, hits: Int, meanErrorOct: Double?
        public var hitRate: Double { trials == 0 ? 0 : Double(hits) / Double(trials) }
    }
    public struct Summary: Sendable {
        public var trials: Int
        public var reactionMs: Double?  // median over hits, needs >= 3
        public var reactionSamples: Int
        public var falseAlarmRate: Double?  // stops on catch trials
        public var catchTrials: Int
        public var levels: [FaultKind: [Level]]  // kind -> per-gain hit counts (ascending |gain|)
        public var thresholdDb: [FaultKind: Double]  // kind -> smallest |gain| reliably heard
        public var identification: Double?  // share of answered hits named correctly
        public var stimuli: [Stimulus]
        public var best: Stimulus?
        public var quizTrials: Int  // answered quiz rounds
        public var quizLevels: [FaultKind: [Level]]  // kind -> per-gain correct counts (hits = correct)
        public var quizThresholdDb: [FaultKind: Double]  // kind -> smallest |gain| named correctly 2 of 3 times
    }

    static func median(_ xs: [Double]) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted(); let m = s.count / 2
        return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2
    }

    public static func summarize(_ p: ListenerProfile, defaultReactionMs: Double = 1500) -> Summary {
        let ts = p.trials.filter { !$0.isQuiz }.map { $0.regraded() }
        let quiz = p.trials.filter { $0.isQuiz && $0.answer != nil }
        let faults = ts.filter { $0.kind != .none }
        // Reaction time only from precise trials: a wide fault in a broad signal has a blurry onset.
        let reactions = faults.compactMap { $0.hit && $0.isPrecise ? $0.reactionMs : nil }
        let reaction = reactions.count >= 3 ? median(reactions) : nil
        let catches = ts.filter { $0.kind == .none }

        var levels: [FaultKind: [Level]] = [:], thresholds: [FaultKind: Double] = [:]
        for kind in [FaultKind.peak, .dip] {
            let byGain = Dictionary(grouping: faults.filter { $0.kind == kind }) { (abs($0.gainDb) * 2).rounded() / 2 }
            let ls = byGain.map { Level(gainDb: $0.key, trials: $0.value.count, hits: $0.value.filter(\.hit).count) }
                .sorted { $0.gainDb < $1.gainDb }
            if !ls.isEmpty { levels[kind] = ls }
            // smallest level heard at least 2 of 3 times (needs 2+ trials at that level)
            if let t = ls.first(where: { $0.trials >= 2 && Double($0.hits) / Double($0.trials) >= 2.0 / 3 }) {
                thresholds[kind] = t.gainDb
            }
        }

        var quizLevels: [FaultKind: [Level]] = [:], quizThresholds: [FaultKind: Double] = [:]
        for kind in [FaultKind.peak, .dip] {
            let byGain = Dictionary(grouping: quiz.filter { $0.kind == kind }) { (abs($0.gainDb) * 2).rounded() / 2 }
            let ls = byGain.map {
                Level(gainDb: $0.key, trials: $0.value.count, hits: $0.value.filter(\.correct).count)
            }
            .sorted { $0.gainDb < $1.gainDb }
            if !ls.isEmpty { quizLevels[kind] = ls }
            quizThresholds[kind] = quizStep(ls).threshold
        }

        let answered = faults.filter { $0.hit && $0.answer != nil }
        let ident =
            answered.isEmpty ? nil : Double(answered.filter { $0.answer == $0.kind }.count) / Double(answered.count)

        // Localization error after the user's own reaction correction.
        let r = (reaction ?? defaultReactionMs) / 1000
        let stimuli = Dictionary(grouping: faults, by: \.stimulus).map { key, group -> Stimulus in
            let errs = group.compactMap { t -> Double? in
                guard t.hit, t.isPrecise, let s = t.stopHz, let onset = t.onsetHz else { return nil }
                let dir = t.isDownward ? -1.0 : 1.0
                return abs(dir * log2(s / onset) - t.ops * r)
            }
            let g = group[0]
            return Stimulus(
                key: key, signal: g.signal, pulse: g.pulse, ops: g.ops, trials: group.count,
                hits: group.filter(\.hit).count,
                meanErrorOct: errs.isEmpty ? nil : errs.reduce(0, +) / Double(errs.count))
        }.sorted { $0.key < $1.key }
        let best = stimuli.filter { $0.trials >= 3 }.max { a, b in
            a.hitRate != b.hitRate ? a.hitRate < b.hitRate : (a.meanErrorOct ?? 9) > (b.meanErrorOct ?? 9)
        }
        return Summary(
            trials: ts.count, reactionMs: reaction, reactionSamples: reactions.count,
            falseAlarmRate: catches.isEmpty ? nil : Double(catches.filter(\.detected).count) / Double(catches.count),
            catchTrials: catches.count, levels: levels, thresholdDb: thresholds, identification: ident,
            stimuli: stimuli, best: best, quizTrials: quiz.count, quizLevels: quizLevels,
            quizThresholdDb: quizThresholds)
    }

    /// The reaction time to put in `sweep.reaction_ms`: the learned median on a 50 ms grid, bounded to
    /// what the config accepts (`listener show` and `listener apply` both use this).
    public static func recommendedReactionMs(_ s: Summary) -> Double? {
        let r = Config.Sweep.reactionMsRange
        return s.reactionMs.map { min(max(($0 / 50).rounded() * 50, r.lowerBound), r.upperBound) }
    }

    public struct Next: Equatable, Sendable {
        public var mode: TrainingMode
        public var kind: FaultKind
        public var gainDb: Double
        public var q: Double
        public var signal: Signal
        public var pulse: Bool
        public var direction: SweepDirection = .up
        public var quizThresholdDb: [FaultKind: Double] = [:]
    }

    private static let quizLadder: [Double] = [12, 8, 5, 3, 2, 1]

    private static func quizStep(_ levels: [Level]) -> (threshold: Double?, next: Double?) {
        let byGain = Dictionary(uniqueKeysWithValues: levels.map { ($0.gainDb, $0) })
        func passed(_ level: Double) -> Bool {
            guard let l = byGain[level] else { return false }
            return l.hits >= 2 && 3 * l.hits >= 2 * l.trials
        }
        func failed(_ level: Double) -> Bool {
            guard let l = byGain[level] else { return false }
            return l.trials - l.hits >= 2 && !passed(level)
        }
        // Historical/manual rounds may already have passed a lower rung. Keep that evidence.
        if let i = quizLadder.lastIndex(where: passed) {
            if i == quizLadder.count - 1 || failed(quizLadder[i + 1]) { return (quizLadder[i], nil) }
            return (nil, quizLadder[i + 1])
        }
        return (nil, quizLadder[0])
    }

    /// Fault sizes from obvious to subtle.
    public static let ladder: [Double] = [12, 8, 5, 3, 2]

    /// Staircase on `ladder`: down a rung after two successes in a row at the current rung,
    /// up a rung after a failure.
    static func rung(_ ts: [Trial], success: (Trial) -> Bool) -> Double {
        guard let last = ts.last else { return ladder[0] }
        let level = abs(last.gainDb)
        let i = ladder.firstIndex { $0 <= level + 1e-9 } ?? 0
        if !success(last) { return ladder[max(0, i - 1)] }
        let lastTwo = ts.suffix(2)
        if lastTwo.count == 2, lastTwo.allSatisfy(success), abs(lastTwo.first!.gainDb) == level {
            return ladder[min(ladder.count - 1, i + 1)]
        }
        return ladder[i]
    }

    /// Deterministic but unpredictable-looking peak/dip choice, so the user cannot learn the order.
    static func kind(for n: Int) -> FaultKind {
        var z = UInt64(n &+ 1) &* 0x9E37_79B9_7F4A_7C15  // splitmix64
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return (z >> 40) % 2 == 0 ? .peak : .dip
    }

    /// Next training step.
    /// - **Quiz** first (forced choice on an obvious, steady, wide fault: "was it a peak or a dip?"),
    ///   down to 1 dB, until both kinds are measured or the 24-round budget is exhausted.
    /// - Then **hunt** (blind sweeps): wide faults (Q 2) in pink-oct until a peak threshold exists,
    ///   then Q 4; stimuli rotate until each has 3 trials; every 5th hunt trial is a catch trial.
    public static func next(
        _ p: ListenerProfile, stimuli: [(signal: Signal, pulse: Bool)], ops: Double
    ) -> Next {
        let sum = summarize(p)
        let quiz = p.trials.filter { $0.isQuiz && $0.answer != nil }
        if quiz.count < 24 {
            let first = kind(for: quiz.count)
            for k in [first, first == .peak ? .dip : .peak] {
                guard let level = quizStep(sum.quizLevels[k] ?? []).next else { continue }
                return Next(
                    mode: .quiz, kind: k, gainDb: k == .dip ? -level : level, q: 2, signal: .pinkOct, pulse: false,
                    quizThresholdDb: sum.quizThresholdDb)
            }
        }

        let hunt = p.trials.filter { !$0.isQuiz }.map { $0.regraded() }
        let faults = hunt.filter { $0.kind != .none }
        let stim: (signal: Signal, pulse: Bool) = {
            for s in stimuli {
                let k = Trial.stimulusKey(signal: s.signal, pulse: s.pulse, ops: ops)
                if faults.filter({ $0.stimulus == k }).count < 3 { return s }
            }
            if let b = sum.best { return (b.signal, b.pulse) }
            return stimuli.first ?? (.pinkOct, false)
        }()
        // Catch trials use the phase's Q too: the sweep's placement depends on Q, so a different Q would
        // give catches a different start pitch and duration.
        let q = sum.thresholdDb[.peak] == nil ? 2.0 : 4.0
        let dir: SweepDirection = hunt.count % 2 == 1 ? .down : .up
        if hunt.count % 5 == 4 {
            return Next(
                mode: .hunt, kind: .none, gainDb: 0, q: q, signal: stim.signal, pulse: stim.pulse, direction: dir,
                quizThresholdDb: sum.quizThresholdDb)
        }
        let k =
            sum.thresholdDb[.peak] != nil || faults.filter { $0.kind == .peak }.count >= 6
            ? kind(for: hunt.count) : .peak
        let level = rung(faults.filter { $0.kind == k }, success: \.hit)
        return Next(
            mode: .hunt, kind: k, gainDb: k == .dip ? -level : level, q: q, signal: stim.signal, pulse: stim.pulse,
            direction: dir, quizThresholdDb: sum.quizThresholdDb)
    }

    static func byKind(_ d: [FaultKind: JSONValue]) -> [String: JSONValue] {
        Dictionary(uniqueKeysWithValues: d.map { ($0.key.rawValue, $0.value) })
    }

    public static func json(_ s: Summary) -> JSONValue {
        func o(_ d: Double?) -> JSONValue { d.map { .number($0) } ?? .null }
        let rec: JSONValue = .object([
            "reaction_ms": o(recommendedReactionMs(s)),
            "signal": s.best.map { .string($0.signal.rawValue) } ?? .null,
            "pulse": s.best.map { .bool($0.pulse) } ?? .null,
            "octaves_per_second": s.best.map { .number($0.ops) } ?? .null,
            "hunt_peaks_from_db": o(s.thresholdDb[.peak]),
            "hunt_dips_from_db": o(s.thresholdDb[.dip]),
        ])
        return .object([
            "trials": .number(Double(s.trials)),
            "reaction_ms": o(s.reactionMs), "reaction_samples": .number(Double(s.reactionSamples)),
            "false_alarm_rate": o(s.falseAlarmRate), "catch_trials": .number(Double(s.catchTrials)),
            "threshold_db": .object(byKind(s.thresholdDb.mapValues { .number($0) })),
            "levels": .object(
                byKind(
                    s.levels.mapValues {
                        .array(
                            $0.map {
                                .object([
                                    "gain_db": .number($0.gainDb), "trials": .number(Double($0.trials)),
                                    "hits": .number(Double($0.hits)),
                                ])
                            })
                    })),
            "identification": o(s.identification),
            "stimuli": .array(
                s.stimuli.map {
                    .object([
                        "key": .string($0.key), "signal": .string($0.signal.rawValue), "pulse": .bool($0.pulse),
                        "ops": .number($0.ops),
                        "trials": .number(Double($0.trials)), "hits": .number(Double($0.hits)),
                        "hit_rate": .number($0.hitRate),
                        "mean_error_oct": o($0.meanErrorOct),
                    ])
                }),
            "best_stimulus": s.best.map { .string($0.key) } ?? .null,
            "quiz": .object([
                "answered": .number(Double(s.quizTrials)),
                "threshold_db": .object(byKind(s.quizThresholdDb.mapValues { .number($0) })),
                "levels": .object(
                    byKind(
                        s.quizLevels.mapValues {
                            .array(
                                $0.map {
                                    .object([
                                        "gain_db": .number($0.gainDb), "trials": .number(Double($0.trials)),
                                        "correct": .number(Double($0.hits)),
                                    ])
                                })
                        })),
            ]),
            "recommendations": rec,
        ])
    }
}

// MARK: - Training windows: flat regions of a headphone's measurement

extension AutoEq {
    public struct TrainingWindow: Sendable { public var fromHz, toHz, centerHz, maxDeviationDb: Double }

    /// Regions (1.2 octaves wide) where the headphone's measured correction has no local bumps.
    /// Training plays with the EQ off, so that is every enabled correction: the profile's bands and the
    /// hints `--up-to` left out. The response of their local features (peaking filters with Q >= 1),
    /// after removing a straight-line trend over log-frequency, stays within `maxDb`. Broad shelves and
    /// tilts do not mask a narrow fault, so they are ignored. Avoids the 2.5-3.5 kHz ear-gain region and
    /// the top octave. A real fault of the headphone then cannot be mistaken for the injected training fault.
    public static func trainingWindows(_ p: Profile, maxDb: Double = 1.5, count: Int = 2) -> [TrainingWindow] {
        var picked: [TrainingWindow] = []
        for w in trainingWindowCandidates(p, maxDb: maxDb)
        where !picked.contains(where: { abs(log2($0.centerHz / w.centerHz)) < 1.2 }) {
            picked.append(w)
            if picked.count == count { break }
        }
        return picked.sorted { $0.centerHz < $1.centerHz }
    }

    private static let trainingMaxDeviationDb = 1.5

    static func trainingWindowCandidates(
        _ p: Profile, maxDb: Double = 1.5, minimumHz: Double = 700
    ) -> [TrainingWindow] {
        let local = trainingCorrections(p)
        let half = 0.6
        var cands: [TrainingWindow] = []
        var c = minimumHz < 700 ? minimumHz * pow(2, half) : 1000.0
        while c <= 8000 {
            let lo = c / pow(2, half), hi = c * pow(2, half)
            defer { c *= pow(2, 1.0 / 12) }
            guard lo >= minimumHz, hi <= 10_000, hi <= 2500 || lo >= 3500 else { continue }
            // Where a training fault can land (lead/tail at the default speed), widened by 1/4 octave:
            // no real local fault of 2 dB or more may sit there.
            let zoneLo = lo * pow(2, 0.12 * TrainingTiming.leadSeconds - 0.25),
                zoneHi = hi / pow(2, 0.12 * TrainingTiming.tailSeconds - 0.25)
            guard !local.contains(where: { abs($0.gainDb) >= 2 && $0.fcHz > zoneLo && $0.fcHz < zoneHi }) else {
                continue
            }
            let dev = trainingDeviation(local, from: lo, to: hi)
            if dev <= maxDb { cands.append(TrainingWindow(fromHz: lo, toHz: hi, centerHz: c, maxDeviationDb: dev)) }
        }
        return cands.sorted { $0.maxDeviationDb < $1.maxDeviationDb }
    }

    private static func trainingCorrections(_ p: Profile) -> [Band] {
        (p.bands + (p.hints ?? [])).filter { $0.enabled && $0.type == .peak && $0.q >= 1 }
    }

    private static func trainingDeviation(_ local: [Band], from lo: Double, to hi: Double) -> Double {
        let fs = EQMath.logGrid(from: lo, to: hi, points: 60)
        let xs = fs.map { log2($0) }
        let n = Double(xs.count), mx = xs.reduce(0, +) / n
        let sxx = xs.reduce(0) { $0 + ($1 - mx) * ($1 - mx) }
        // Fit each ear's log-frequency contour separately; opposite corrections must not cancel.
        return [BandChannel.left, .right].map { ear -> Double in
            let bands = local.filter { $0.channel == .both || $0.channel == ear }
            let ys = fs.map { f in bands.reduce(0.0) { $0 + EQMath.bandDb($1, at: f) } }
            let my = ys.reduce(0, +) / n
            let slope = zip(xs, ys).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) } / sxx
            return zip(xs, ys).map { abs($0.1 - (my + slope * ($0.0 - mx))) }.max() ?? 0
        }.max() ?? 0
    }

    /// Fit and score the entire played sweep, including any padding outside the fault window.
    static func trainingPlacement(
        _ p: Profile, window w: TrainingWindow, signal: Signal, q: Double, ops: Double, downward: Bool = false
    ) -> TrainingTiming.Placement? {
        let local = trainingCorrections(p)
        let low = w.fromHz >= 3500 ? 3500.0 : 20.0
        let high = w.toHz <= 2500 ? 2500.0 : 20_000.0
        let margin = pow(2, 0.25)
        // Split the playable region around known corrections, even if a narrow feature would
        // fall between samples. Work in signal-edge frequencies before converting to sweep centres.
        let centers = local.filter { abs($0.gainDb) >= 2 }.map(\.fcHz).sorted()
        var lo = low
        for fc in centers + [high * margin] {
            let hi = min(high, fc / margin)
            let from = lo * signal.edgeRatio, to = hi / signal.edgeRatio
            defer { lo = max(lo, fc * margin) }
            guard from < to,
                let place = TrainingTiming.placement(
                    fromHz: w.fromHz, toHz: w.toHz, signal: signal, q: q, ops: ops, limits: from...to,
                    downward: downward
                ),
                trainingDeviation(
                    local, from: min(place.fromHz, place.toHz) / signal.edgeRatio,
                    to: max(place.fromHz, place.toHz) * signal.edgeRatio)
                    <= trainingMaxDeviationDb
            else { continue }
            return place
        }
        return nil
    }
}

/// Where hunt faults may land inside a training sweep.
public enum TrainingTiming {
    /// Seconds of sweep before the fault may start: people react to the sweep starting.
    public static let leadSeconds = 4.0
    /// Seconds after the fault so the user can still react within the sweep.
    public static let tailSeconds = 3.0
    /// Least range (octaves) the fault centre may move over, so its position stays unpredictable.
    public static let minTravelOctaves = 0.3

    public struct Placement: Equatable, Sendable {
        public var fromHz, toHz: Double  // the sweep
        public var fcRange: ClosedRange<Double>  // where the fault centre may land
    }

    /// Sweep range and fault positions for a training window, using the grader's audible-spread model:
    /// the fault's audible onset (`fc / 2^spread`) comes `leadSeconds` or more after the sweep starts, its
    /// audible end leaves `tailSeconds`, and the audible fault stays inside the window. When the window is
    /// too narrow for that plus `minTravelOctaves` of travel, lead/tail may extend outside the window.
    /// `limits` constrains sweep centres, and may clip the usable part of the window. Returns nil if it cannot fit.
    /// The sweep range does not depend on the fault position or kind.
    public static func placement(
        fromHz wf: Double, toHz wt: Double, signal: Signal, q: Double, ops: Double,
        limits: ClosedRange<Double> = 20...20_000, downward: Bool = false
    ) -> Placement? {
        guard wf > 0, wt > wf, ops > 0 else { return nil }
        let lower = max(20, limits.lowerBound), upper = min(20_000, limits.upperBound)
        let spread = Trial.spreadOctaves(signal: signal, q: q)
        let lead = ops * leadSeconds, tail = ops * tailSeconds
        let lowPad = downward ? tail : lead, highPad = downward ? lead : tail
        let wf = max(wf, lower), wt = min(wt, upper)
        guard wf < wt else { return nil }
        let spare = log2(wt / wf) - 2 * spread - lowPad - highPad - minTravelOctaves
        var below = 0.0, above = 0.0
        if spare < 0 {
            // Shift padding to the side with room, without shrinking the range of possible fault positions.
            let need = -spare
            let maxBelow = min(lowPad, log2(wf / lower))
            let maxAbove = min(highPad, log2(upper / wt))
            guard maxBelow + maxAbove >= need else { return nil }
            below = min(maxBelow, need * lowPad / (lowPad + highPad))
            above = min(maxAbove, need - below)
            below = min(maxBelow, need - above)
        }
        let low = max(lower, wf / pow(2, below)), high = min(upper, wt * pow(2, above))
        let lo = max(wf, low * pow(2, lowPad)) * pow(2, spread)
        let hi = min(wt, high / pow(2, highPad)) / pow(2, spread)
        guard log2(hi / lo) >= minTravelOctaves - 1e-12 else { return nil }
        return Placement(fromHz: downward ? high : low, toHz: downward ? low : high, fcRange: lo...hi)
    }
}

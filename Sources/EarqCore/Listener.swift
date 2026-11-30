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
    public var signal: String
    public var pulse: Bool
    public var ops: Double  // sweep speed, octaves per second
    public var kind: String  // peak | dip | none (catch trial)
    public var gainDb: Double
    public var q: Double
    public var fcHz: Double?  // nil for catch trials
    public var fromHz: Double, toHz: Double
    public var detected: Bool  // the user pressed stop
    public var stopHz: Double?  // raw rendered frequency at the stop
    public var reactionMs: Double?  // time from passing fc to the stop (hits only)
    public var answer: String?  // what the user said it was: peak | dip | none
    public var mode: String?  // "quiz" (forced choice: was it a peak or a dip?) or nil/"hunt" (blind sweep)
    public var outcome: String?  // hunt: hit | miss | too_early | too_late | false_alarm | correct_rejection

    public init(
        runId: String, date: String, headphone: String?, profile: String?, signal: String, pulse: Bool,
        ops: Double, kind: String, gainDb: Double, q: Double, fcHz: Double?, fromHz: Double, toHz: Double,
        detected: Bool, stopHz: Double?, reactionMs: Double?, answer: String? = nil, mode: String? = nil,
        outcome: String? = nil
    ) {
        self.runId = runId; self.date = date; self.headphone = headphone; self.profile = profile
        self.signal = signal; self.pulse = pulse; self.ops = ops; self.kind = kind; self.gainDb = gainDb
        self.q = q; self.fcHz = fcHz; self.fromHz = fromHz; self.toHz = toHz; self.detected = detected
        self.stopHz = stopHz; self.reactionMs = reactionMs; self.answer = answer; self.mode = mode
        self.outcome = outcome
    }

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

    public var isQuiz: Bool { mode == "quiz" }
    /// Precise enough to learn reaction time and localization from (audible spread <= 0.2 octave).
    public var isPrecise: Bool { Self.spreadOctaves(signal: signal, q: q) <= 0.2 }
    /// A blind sweep whose fault was found in time.
    public var hit: Bool { !isQuiz && kind != "none" && detected && reactionMs != nil }
    /// A quiz round the user named correctly.
    public var correct: Bool { isQuiz && answer != nil && answer == kind }
    /// Stimulus key used to compare test-tone styles, e.g. "pink-third@0.12" or "warble+pulse@0.06".
    public var stimulus: String { "\(signal)\(pulse ? "+pulse" : "")@\(fmt(ops))" }

    /// Half-width in octaves of the region where the fault is audible in this signal: the
    /// fault's -3 dB half-bandwidth plus the signal's own half-width, halved (the edge of that
    /// overlap is barely audible). Capped at half an octave.
    public static func spreadOctaves(signal: String, q: Double) -> Double {
        let widths: [String: Double] = [
            "pink-oct": 0.5, "pink-third": 1.0 / 6, "pink-sixth": 1.0 / 12, "warble": 0.035,
        ]
        let sig = widths[signal] ?? 0
        let fault = q > 0 ? AutoEq.bandwidthOctaves(q: q) / 2 : 0
        return min(0.5, (sig + fault) / 2)
    }

    /// The same trial graded by the current rules from its raw data (fault, stop point, signal),
    /// so improved grading applies to old history too. Quiz rounds are graded by their answer.
    public func regraded() -> Trial {
        guard !isQuiz else { return self }
        var t = self
        let g = Self.grade(kind: kind, fcHz: fcHz, fromHz: fromHz, ops: ops, stopHz: stopHz, signal: signal, q: q)
        t.detected = g.detected; t.reactionMs = g.reactionMs; t.outcome = g.outcome
        return t
    }

    /// Where the fault becomes audible on an upward sweep.
    public var onsetHz: Double? { fcHz.map { $0 / pow(2, Self.spreadOctaves(signal: signal, q: q)) } }

    /// Grades a finished training sweep.
    /// - A stop in the first `lead` seconds is `too_early` (people react to the sweep starting).
    /// - The fault counts from its audible onset (`spreadOctaves` before `fc`, so wide faults and
    ///   broad signals are not penalised), and a hit must come 0.15 s or more after the onset and
    ///   within `tail` seconds after the fault's audible end. Reaction time is measured from the onset.
    public static func grade(
        kind: String, fcHz: Double?, fromHz: Double, ops: Double, stopHz: Double?,
        signal: String = "sine", q: Double = 4, lead: Double = 1.5, tail: Double = 3
    ) -> (detected: Bool, reactionMs: Double?, outcome: String) {
        guard let stop = stopHz else { return (false, nil, kind == "none" ? "correct_rejection" : "miss") }
        guard kind != "none", let fc = fcHz, fromHz < fc else { return (true, nil, "false_alarm") }
        if log2(stop / fromHz) / ops < lead { return (true, nil, "too_early") }
        let spread = spreadOctaves(signal: signal, q: q)
        let onset = fc / pow(2, spread), end = fc * pow(2, spread)
        let fromOnset = log2(stop / onset) / ops
        if fromOnset < 0.15 { return (true, nil, "too_early") }
        if log2(stop / end) / ops > tail { return (true, nil, "too_late") }
        return (true, fromOnset * 1000, "hit")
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
        guard let data = try? Data(contentsOf: url) else { return ListenerProfile() }
        do { return try JSONDecoder().decode(ListenerProfile.self, from: data) } catch {
            throw EarqError("listener_invalid", "listener.json: \(error)")
        }
    }

    /// Read-modify-write under an flock, so the daemon (grading) and CLI (answers, reset) never race.
    @discardableResult
    public func update(_ body: (inout ListenerProfile) throws -> Void) throws -> ListenerProfile {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent(".listener.lock").path, O_CREAT | O_RDWR, 0o644)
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
        public var key: String, signal: String, pulse: Bool, ops: Double
        public var trials: Int, hits: Int, meanErrorOct: Double?
        public var hitRate: Double { trials == 0 ? 0 : Double(hits) / Double(trials) }
    }
    public struct Summary: Sendable {
        public var trials: Int
        public var reactionMs: Double?  // median over hits, needs >= 3
        public var reactionSamples: Int
        public var falseAlarmRate: Double?  // stops on catch trials
        public var catchTrials: Int
        public var levels: [String: [Level]]  // kind -> per-gain hit counts (ascending |gain|)
        public var thresholdDb: [String: Double]  // kind -> smallest |gain| reliably heard
        public var identification: Double?  // share of answered hits named correctly
        public var stimuli: [Stimulus]
        public var best: Stimulus?
        public var quizTrials: Int  // answered quiz rounds
        public var quizLevels: [String: [Level]]  // kind -> per-gain correct counts (hits = correct)
        public var quizThresholdDb: [String: Double]  // kind -> smallest |gain| named correctly 2 of 3 times
    }

    static func median(_ xs: [Double]) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted(); let m = s.count / 2
        return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2
    }

    public static func summarize(_ p: ListenerProfile, defaultReactionMs: Double = 1500) -> Summary {
        let ts = p.trials.filter { !$0.isQuiz }.map { $0.regraded() }
        let quiz = p.trials.filter { $0.isQuiz && $0.answer != nil }
        let faults = ts.filter { $0.kind != "none" }
        // Reaction time only from precise trials: a wide fault in a broad signal has a blurry onset.
        let reactions = faults.compactMap { $0.hit && $0.isPrecise ? $0.reactionMs : nil }
        let reaction = reactions.count >= 3 ? median(reactions) : nil
        let catches = ts.filter { $0.kind == "none" }

        var levels: [String: [Level]] = [:], thresholds: [String: Double] = [:]
        for kind in ["peak", "dip"] {
            let byGain = Dictionary(grouping: faults.filter { $0.kind == kind }) { (abs($0.gainDb) * 2).rounded() / 2 }
            let ls = byGain.map { Level(gainDb: $0.key, trials: $0.value.count, hits: $0.value.filter(\.hit).count) }
                .sorted { $0.gainDb < $1.gainDb }
            if !ls.isEmpty { levels[kind] = ls }
            // smallest level heard at least 2 of 3 times (needs 2+ trials at that level)
            if let t = ls.first(where: { $0.trials >= 2 && Double($0.hits) / Double($0.trials) >= 2.0 / 3 }) {
                thresholds[kind] = t.gainDb
            }
        }

        var quizLevels: [String: [Level]] = [:], quizThresholds: [String: Double] = [:]
        for kind in ["peak", "dip"] {
            let byGain = Dictionary(grouping: quiz.filter { $0.kind == kind }) { (abs($0.gainDb) * 2).rounded() / 2 }
            let ls = byGain.map {
                Level(gainDb: $0.key, trials: $0.value.count, hits: $0.value.filter(\.correct).count)
            }
            .sorted { $0.gainDb < $1.gainDb }
            if !ls.isEmpty { quizLevels[kind] = ls }
            if let t = ls.first(where: { $0.trials >= 2 && Double($0.hits) / Double($0.trials) >= 2.0 / 3 }) {
                quizThresholds[kind] = t.gainDb
            }
        }

        let answered = faults.filter { $0.hit && $0.answer != nil }
        let ident =
            answered.isEmpty ? nil : Double(answered.filter { $0.answer == $0.kind }.count) / Double(answered.count)

        // Localization error after the user's own reaction correction.
        let r = (reaction ?? defaultReactionMs) / 1000
        let stimuli = Dictionary(grouping: faults, by: \.stimulus).map { key, group -> Stimulus in
            let errs = group.compactMap { t -> Double? in
                guard t.hit, t.isPrecise, let s = t.stopHz, let onset = t.onsetHz else { return nil }
                return abs(log2(s / onset) - t.ops * r)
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

    public struct Next: Equatable, Sendable {
        public var mode: String  // quiz | hunt
        public var kind: String  // peak | dip | none
        public var gainDb: Double
        public var q: Double
        public var signal: String
        public var pulse: Bool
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
    static func kind(for n: Int) -> String {
        var z = UInt64(n &+ 1) &* 0x9E37_79B9_7F4A_7C15  // splitmix64
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return (z >> 40) % 2 == 0 ? "peak" : "dip"
    }

    /// Next training step.
    /// - **Quiz** first (forced choice on an obvious, steady, wide fault: "was it a peak or a dip?"),
    ///   down the ladder, until both kinds are named correctly at 8 dB or below, or 12 rounds ran.
    /// - Then **hunt** (blind sweeps): wide faults (Q 2) in pink-oct until a peak threshold exists,
    ///   then Q 4; stimuli rotate until each has 3 trials; every 5th hunt trial is a catch trial.
    public static func next(
        _ p: ListenerProfile, stimuli: [(signal: String, pulse: Bool)], ops: Double
    ) -> Next {
        let sum = summarize(p)
        let quiz = p.trials.filter { $0.isQuiz && $0.answer != nil }
        let quizDone =
            quiz.count >= 12
            || (quiz.count >= 6 && (sum.quizThresholdDb["peak"] ?? 99) <= 8 && (sum.quizThresholdDb["dip"] ?? 99) <= 8)
        if !quizDone {
            let k = kind(for: quiz.count)
            let level = rung(quiz.filter { $0.kind == k }, success: \.correct)
            return Next(
                mode: "quiz", kind: k, gainDb: k == "dip" ? -level : level, q: 2, signal: "pink-oct", pulse: false)
        }

        let hunt = p.trials.filter { !$0.isQuiz }.map { $0.regraded() }
        let faults = hunt.filter { $0.kind != "none" }
        let stim: (signal: String, pulse: Bool) = {
            for s in stimuli {
                let k = "\(s.signal)\(s.pulse ? "+pulse" : "")@\(fmt(ops))"
                if faults.filter({ $0.stimulus == k }).count < 3 { return s }
            }
            if let b = sum.best { return (b.signal, b.pulse) }
            return stimuli.first ?? ("pink-oct", false)
        }()
        if hunt.count % 5 == 4 {
            return Next(mode: "hunt", kind: "none", gainDb: 0, q: 2, signal: stim.signal, pulse: stim.pulse)
        }
        let k =
            sum.thresholdDb["peak"] != nil || faults.filter { $0.kind == "peak" }.count >= 6
            ? kind(for: hunt.count) : "peak"
        let level = rung(faults.filter { $0.kind == k }, success: \.hit)
        let q = sum.thresholdDb["peak"] == nil ? 2.0 : 4.0
        return Next(
            mode: "hunt", kind: k, gainDb: k == "dip" ? -level : level, q: q, signal: stim.signal, pulse: stim.pulse)
    }

    public static func json(_ s: Summary) -> JSONValue {
        func o(_ d: Double?) -> JSONValue { d.map { .number($0) } ?? .null }
        let rec: JSONValue = .object([
            "reaction_ms": o(s.reactionMs.map { ($0 / 50).rounded() * 50 }),
            "signal": s.best.map { .string($0.signal) } ?? .null,
            "pulse": s.best.map { .bool($0.pulse) } ?? .null,
            "octaves_per_second": s.best.map { .number($0.ops) } ?? .null,
            "hunt_peaks_from_db": o(s.thresholdDb["peak"]),
            "hunt_dips_from_db": o(s.thresholdDb["dip"]),
        ])
        return .object([
            "trials": .number(Double(s.trials)),
            "reaction_ms": o(s.reactionMs), "reaction_samples": .number(Double(s.reactionSamples)),
            "false_alarm_rate": o(s.falseAlarmRate), "catch_trials": .number(Double(s.catchTrials)),
            "threshold_db": .object(s.thresholdDb.mapValues { .number($0) }),
            "levels": .object(
                s.levels.mapValues {
                    .array(
                        $0.map {
                            .object([
                                "gain_db": .number($0.gainDb), "trials": .number(Double($0.trials)),
                                "hits": .number(Double($0.hits)),
                            ])
                        })
                }),
            "identification": o(s.identification),
            "stimuli": .array(
                s.stimuli.map {
                    .object([
                        "key": .string($0.key), "signal": .string($0.signal), "pulse": .bool($0.pulse),
                        "ops": .number($0.ops),
                        "trials": .number(Double($0.trials)), "hits": .number(Double($0.hits)),
                        "hit_rate": .number($0.hitRate),
                        "mean_error_oct": o($0.meanErrorOct),
                    ])
                }),
            "best_stimulus": s.best.map { .string($0.key) } ?? .null,
            "quiz": .object([
                "answered": .number(Double(s.quizTrials)),
                "threshold_db": .object(s.quizThresholdDb.mapValues { .number($0) }),
                "levels": .object(
                    s.quizLevels.mapValues {
                        .array(
                            $0.map {
                                .object([
                                    "gain_db": .number($0.gainDb), "trials": .number(Double($0.trials)),
                                    "correct": .number(Double($0.hits)),
                                ])
                            })
                    }),
            ]),
            "recommendations": rec,
        ])
    }
}

// MARK: - Training windows: flat regions of a headphone's measurement

extension AutoEq {
    public struct TrainingWindow: Sendable { public var fromHz, toHz, centerHz, maxDeviationDb: Double }

    /// Regions (1.2 octaves wide) where the measured correction this profile does not apply has no
    /// local bumps: the response of its local features (peaking filters with Q >= 1), after removing a
    /// straight-line trend over log-frequency, stays within `maxDb`. Broad shelves and tilts do not mask
    /// a narrow fault, so they are ignored. Avoids the 2.5-3.5 kHz ear-gain region and the top octave.
    /// A real fault of the headphone then cannot be mistaken for the injected training fault.
    public static func trainingWindows(_ p: Profile, maxDb: Double = 1.5, count: Int = 2) -> [TrainingWindow] {
        let local = (p.hints ?? []).filter { $0.type == .peak && $0.q >= 1 }
        let half = 0.6
        var cands: [TrainingWindow] = []
        var c = 1000.0
        while c <= 8000 {
            let lo = c / pow(2, half), hi = c * pow(2, half)
            defer { c *= pow(2, 1.0 / 12) }
            guard lo >= 700, hi <= 10_000, hi <= 2500 || lo >= 3500 else { continue }
            // Where a training fault can land (lead/tail at the default speed), widened by 1/4 octave:
            // no real local fault of 2 dB or more may sit there.
            let zoneLo = lo * pow(2, 0.12 * TrainingTiming.leadSeconds - 0.25),
                zoneHi = hi / pow(2, 0.12 * TrainingTiming.tailSeconds - 0.25)
            guard !local.contains(where: { abs($0.gainDb) >= 2 && $0.fcHz > zoneLo && $0.fcHz < zoneHi }) else {
                continue
            }
            let fs = EQMath.logGrid(from: lo, to: hi, points: 60)
            let xs = fs.map { log2($0) }
            let ys = fs.map { f in local.reduce(0.0) { $0 + EQMath.bandDb($1, at: f) } }
            // least-squares line in log-frequency; deviation = largest residual
            let n = Double(xs.count), mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
            let sxx = zip(xs, xs).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - mx) }
            let slope = zip(xs, ys).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) } / sxx
            let dev = zip(xs, ys).map { abs($0.1 - (my + slope * ($0.0 - mx))) }.max() ?? 0
            if dev <= maxDb { cands.append(TrainingWindow(fromHz: lo, toHz: hi, centerHz: c, maxDeviationDb: dev)) }
        }
        var picked: [TrainingWindow] = []
        for w in cands.sorted(by: { $0.maxDeviationDb < $1.maxDeviationDb })
        where !picked.contains(where: { abs(log2($0.centerHz / w.centerHz)) < 2 * half }) {
            picked.append(w)
            if picked.count == count { break }
        }
        return picked.sorted { $0.centerHz < $1.centerHz }
    }
}

/// Where hunt faults may land inside a training sweep.
public enum TrainingTiming {
    /// Seconds of sweep before the fault may start: people react to the sweep starting.
    public static let leadSeconds = 4.0
    /// Seconds after the fault so the user can still react within the sweep.
    public static let tailSeconds = 3.0
}

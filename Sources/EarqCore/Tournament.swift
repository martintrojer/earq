import Foundation

struct TournamentPlan: Codable {
    struct Round: Codable, Equatable {
        let signal: Signal
        let kind: FaultKind
        var runId: String?
        enum CodingKeys: String, CodingKey { case signal, kind; case runId = "run_id" }
    }

    let id: String
    let profile: String
    let profileRev: String
    let signals: [Signal]
    let gain: Double
    let q: Double
    let speed: Double
    var rounds: [Round]

    static func schedule<R: RandomNumberGenerator>(signals: [Signal], trials: Int, rng: inout R) -> [Round] {
        // --trials counts fault presentations. Add one catch for about every four faults,
        // equally for each signal. With odd counts, alternate the extra peak/dip between signals.
        let catchCount = max(1, Int((Double(trials) / 4).rounded()))
        let first = Bool.random(using: &rng)
        var rounds: [Round] = []
        for (index, signal) in signals.enumerated() {
            for n in 0..<trials {
                rounds.append(Round(signal: signal, kind: ((n + index).isMultiple(of: 2) == first) ? .peak : .dip))
            }
            rounds += Array(repeating: Round(signal: signal, kind: .none), count: catchCount)
        }
        rounds.shuffle(using: &rng)
        return rounds
    }

    var next: Int? { rounds.firstIndex { $0.runId == nil } }
    func token(_ index: Int) -> String { "\(id):\(index + 1)" }

    var progress: [String: JSONValue] {
        [
            "plan_id": .string(id), "size": .number(Double(rounds.count)),
            "finished": .number(Double(rounds.count { $0.runId != nil })), "done": .bool(next == nil),
        ]
    }

    struct Score: Encodable {
        let signal: Signal
        let trials: Int, hits: Int, catchTrials: Int, falseAlarms: Int, namedTrials: Int
        let hitRate: Double?, falseAlarmRate: Double?, namedCorrectRate: Double?, medianReactionMs: Double?

        enum CodingKeys: String, CodingKey {
            case signal, trials, hits
            case catchTrials = "catch_trials", falseAlarms = "false_alarms", namedTrials = "named_trials"
            case hitRate = "hit_rate", falseAlarmRate = "false_alarm_rate", namedCorrectRate = "named_correct_rate"
            case medianReactionMs = "median_reaction_ms"
        }
    }

    func scores(_ history: ListenerProfile) -> [Score] {
        let ids = Set(rounds.compactMap(\.runId))
        // A stop commits detection, not the named answer. Don't leak a pending answer via
        // a change to the per-signal totals. An uninterrupted sweep is a committed no-stop.
        let finished = history.trials.filter { ids.contains($0.runId) && ($0.stopHz == nil || $0.answer != nil) }
        let groups = Dictionary(grouping: finished.map { $0.regraded() }, by: \.signal)
        func rate(_ n: Int, _ d: Int) -> Double? { d > 0 ? Double(n) / Double(d) : nil }
        return signals.compactMap { signal in
            guard let group = groups[signal] else { return nil }
            let faults = group.filter { $0.kind != .none }, catches = group.filter { $0.kind == .none }
            let hits = faults.filter(\.hit), falseAlarms = catches.filter(\.detected).count
            let answered = hits.filter { $0.answer != nil }
            return Score(
                signal: signal, trials: group.count, hits: hits.count,
                catchTrials: catches.count, falseAlarms: falseAlarms, namedTrials: answered.count,
                hitRate: rate(hits.count, faults.count), falseAlarmRate: rate(falseAlarms, catches.count),
                namedCorrectRate: rate(answered.filter { $0.answer == $0.kind }.count, answered.count),
                medianReactionMs: ListenerStats.median(hits.compactMap(\.reactionMs)))
        }
    }

    static func recommend(_ scores: [Score]) -> Signal? {
        scores.filter { $0.hitRate != nil }.sorted { a, b in
            if a.hitRate != b.hitRate { return (a.hitRate ?? 0) > (b.hitRate ?? 0) }
            if a.namedCorrectRate != b.namedCorrectRate {
                return (a.namedCorrectRate ?? -1) > (b.namedCorrectRate ?? -1)
            }
            if a.medianReactionMs != b.medianReactionMs {
                return (a.medianReactionMs ?? .infinity) < (b.medianReactionMs ?? .infinity)
            }
            return a.signal.rawValue < b.signal.rawValue
        }.first?.signal
    }
}

struct TournamentStore {
    let dir: URL
    private var url: URL { dir.appendingPathComponent("tournament.json") }

    func load() throws -> TournamentPlan? {
        do { return try JSONDecoder().decode(TournamentPlan.self, from: Data(contentsOf: url)) } catch let e
            as CocoaError where e.code == .fileReadNoSuchFile
        { return nil } catch { throw EarqError("tournament_invalid", "tournament.json: \(error)") }
    }

    func requirePlan() throws -> TournamentPlan {
        guard let plan = try load() else {
            throw EarqError("no_tournament", "start a plan with earq train tournament start")
        }
        return plan
    }

    func save(_ plan: TournamentPlan) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(plan).write(to: url, options: .atomic)
    }

    func abort() throws -> Bool {
        do { try FileManager.default.removeItem(at: url); return true } catch let e as CocoaError
            where e.code == .fileNoSuchFile
        { return false }
    }

    /// A concurrent command cannot play the same round twice. Read-only commands use the
    /// atomically replaced snapshot; mutations fail fast while a waited round is in progress.
    func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent(".tournament.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw EarqError("lock_failed", "cannot open tournament lock") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw EarqError("tournament_busy", "a tournament command is running; wait for the round to finish")
        }
        return try body()
    }
}

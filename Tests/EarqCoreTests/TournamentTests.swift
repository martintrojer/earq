import Foundation
import Testing

@testable import EarqCore

@Test func tournamentScheduleBalancesFaultKindsAndCatchesWithSeededOrder() {
    let signals: [Signal] = [.sine, .warble, .pinkThird]
    func schedule(_ seed: UInt64) -> [TournamentPlan.Round] {
        var rng = SeededRNG(seed: seed)
        return TournamentPlan.schedule(signals: signals, trials: 4, rng: &rng)
    }
    let plan = schedule(42)
    #expect(plan == schedule(42))
    #expect(plan != schedule(91))
    for signal in signals {
        let rounds = plan.filter { $0.signal == signal }
        #expect(rounds.filter { $0.kind == .peak }.count == 2)
        #expect(rounds.filter { $0.kind == .dip }.count == 2)
        #expect(rounds.filter { $0.kind == .none }.count == 1)
    }
}

@Test func tournamentScoresIgnoreUnlinkedHistoryAndBreakTiesByNameThenReaction() throws {
    func trial(_ id: String, signal: Signal, stop: Double?, answer: FaultKind?, kind: FaultKind = .peak) -> Trial {
        Trial(
            runId: id, date: "", headphone: nil, profile: "p", signal: signal, pulse: false, ops: 0.12,
            fault: kind == .none ? .none : .band(fcHz: 2000, gainDb: 6, q: 20), fromHz: 1000, toHz: 4000,
            detected: stop != nil, stopHz: stop, reactionMs: nil, answer: answer)
    }
    var history = ListenerProfile(trials: [
        trial("s1", signal: .sine, stop: 2230, answer: .peak),
        trial("s2", signal: .sine, stop: 1300, answer: nil, kind: .none),
        trial("w1", signal: .warble, stop: 2070, answer: .dip),
        trial("w2", signal: .warble, stop: nil, answer: nil),  // not linked to this tournament
        trial("p1", signal: .pinkThird, stop: 2000, answer: .peak),
    ])
    var plan = TournamentPlan(
        id: "id", profile: "p", profileRev: "rev", signals: [.sine, .warble, .pinkThird],
        gain: 6, q: 20, speed: 0.12,
        rounds: [
            .init(signal: .sine, kind: .peak, runId: "s1"), .init(signal: .sine, kind: .none, runId: "s2"),
            .init(signal: .warble, kind: .peak, runId: "w1"), .init(signal: .warble, kind: .dip),
            .init(signal: .pinkThird, kind: .peak),
        ])
    let beforeAnswer = plan.scores(history)
    #expect(beforeAnswer.first { $0.signal == .sine }?.trials == 1)
    #expect(beforeAnswer.first { $0.signal == .sine }?.catchTrials == 0)
    history.trials[1].answer = FaultKind.none
    let scores = plan.scores(history)
    let sine = try #require(scores.first { $0.signal == .sine })
    let warble = try #require(scores.first { $0.signal == .warble })
    #expect(scores.count == 2)
    #expect(sine.trials == 2 && sine.hitRate == 1 && sine.namedCorrectRate == 1)
    #expect(sine.falseAlarms == 1 && sine.falseAlarmRate == 1)
    #expect(warble.trials == 1 && warble.hitRate == 1 && warble.namedCorrectRate == 0)
    #expect(try #require(sine.medianReactionMs) > (try #require(warble.medianReactionMs)))
    #expect(TournamentPlan.recommend(scores) == .sine)
    plan.rounds[4].runId = "p1"
    #expect(TournamentPlan.recommend(plan.scores(history)) == .pinkThird)
}

@Test func tournamentQueuesAnOpaqueCommandAndCanAbortAndRestart() throws {
    let dir = tmpDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    _ = cli(["profile", "apply", "p", "{}"], dir)
    let prefix = ["train", "tournament"]
    let start = prefix + ["start", "p", "--signals", "sine,warble,pink-third"]
    let first = cli(start, dir)
    #expect(first.exit == 0, "\(first.raw)")
    #expect(first.obj["size"] as? Int == 15)
    let next = cli(prefix + ["next"], dir)
    let command = try #require(next.obj["command"] as? String)
    #expect(command.hasPrefix("earq train trial ") && command.hasSuffix(" --wait"))
    #expect(!next.raw.contains("peak") && !next.raw.contains("dip") && !next.raw.contains("catch"))
    #expect(cli(prefix + ["next"], dir).obj["command"] as? String == command)
    #expect((cli(prefix + ["status"], dir).obj["signals"] as? [[String: Any]])?.isEmpty == true)
    #expect(cli(start, dir).obj["error"] as? String == "tournament_in_progress")
    #expect(cli(prefix + ["abort"], dir).exit == 0)
    let second = cli(start, dir)
    #expect(second.exit == 0 && second.obj["plan_id"] as? String != first.obj["plan_id"] as? String)
    #expect(cli(Array(command.split(separator: " ").dropFirst()).map(String.init), dir).exit == 1)
}

import EarqCore
import Foundation
import Testing

@Suite("preset loudness match")
struct LevelMatchTests {
    @Test func matchingTrimsAllPathsAndCanBeDisabled() throws {
        let d = try Daemon()
        _ = try d.store.apply(name: "quiet", json: Data(#"{"preamp_db":-8,"bands":[]}"#.utf8))
        _ = try d.store.apply(name: "loud", json: Data(#"{"preamp_db":-2,"bands":[]}"#.utf8))
        d.cli(["config", "output.device", "sim-dac"])
        d.cli(["slots", "--a", "quiet", "--b", "loud"])
        try d.call("debug.render", ["manual": .bool(true)])
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        #expect(d.cli(["config", "switch.level_match"])["value"].bool == false)
        d.cli(["config", "switch.level_match", "true"])

        func peakDb(_ state: String) throws -> Double {
            #expect(d.cli(["use", state])["effective_state"].string == state)
            _ = try d.call("debug.render", ["frames": .number(4096)])  // settle beyond the crossfade
            let block = try d.call("debug.render", ["frames": .number(4096)])
            return 20 * log10(try #require(block["peak"].number) / 0.01)
        }

        let slots = d.cli(["status"])["slots"]
        for (state, loudness, trim) in [("a", -8.0, 0.0), ("b", -2, -6), ("off", 0, -8)] {
            let estimated = try #require(slots[state]["loudness_db"].number)
            let applied = try #require(slots[state]["trim_db"].number)
            #expect(abs(estimated - loudness) < 0.1)
            #expect(applied <= 0 && abs(applied - trim) < 0.1)
            #expect(abs(estimated + applied + 8) < 0.1)
            #expect(abs(try peakDb(state) + 8) < 0.1)
        }

        // A live profile change must recompute the trim even while listening to Off.
        let rev = try d.store.apply(name: "quiet", json: Data(#"{"preamp_db":-5,"bands":[]}"#.utf8)).profile.rev
        try d.call("profile.reload", ["name": .string("quiet"), "rev": .string(rev)])
        #expect(abs(try peakDb("off") + 5) < 0.1)

        d.cli(["config", "switch.level_match", "false"])
        #expect(abs(try peakDb("a") + 5) < 0.1)
        #expect(abs(try peakDb("b") + 2) < 0.1)
        #expect(abs(try peakDb("off") + 2) < 0.1)  // legacy Off keeps B's preamp
        let restored = d.cli(["status"])["slots"]["off"]
        #expect(restored["trim_db"].number == 0)
        #expect(abs((try #require(restored["loudness_db"].number)) + 2) < 0.1)
    }
}

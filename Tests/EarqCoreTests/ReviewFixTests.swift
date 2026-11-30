import Foundation
import Testing

@testable import EarqCore

// Regression tests for the 2026-11 review findings (CLI and domain logic).

/// A support dir with a flat `h/main` profile in slot A, so training commands get past profile lookup.
private func trainingSupport(_ cfg: [String: Any] = [:]) throws -> URL {
    let dir = tmpDir()
    var c = cfg
    c["slots"] = ["a": "h/main"]
    try JSONSerialization.data(withJSONObject: c).write(to: dir.appendingPathComponent("config.json"))
    _ = try ProfileStore(dir: dir.appendingPathComponent("profiles")).apply(
        name: "h/main", json: Data(#"{"bands":[]}"#.utf8))
    return dir
}

// MARK: 1. integer options are checked before conversion

@Test func integerOptionsAreCheckedNotTrapped() throws {
    let dir = try trainingSupport()
    for args in [
        ["profile", "hints", "h/main", "--max", "1e30"],
        ["profile", "hints", "h/main", "--max", "-1e30"],
        ["profile", "hints", "h/main", "--max", "2.5"],
        ["profile", "hints", "h/main", "--max", "0"],
        ["train", "trial", "--window", "1e30"],
        ["train", "trial", "--window", "-1e30"],
        ["train", "trial", "--window", "0.5"],
        ["train", "trial", "--seed", "1e30"],
        ["train", "trial", "--seed", "1.5"],
        ["tone", "sweep", "--from", "1k", "--to", "2k", "--loops", "1e30"],
        ["tone", "sweep", "--from", "1k", "--to", "2k", "--loops", "1.9"],
        ["tone", "sweep", "--from", "1k", "--to", "2k", "--loops", "9"],
    ] {
        let r = cli(args, dir)
        #expect(r.exit == 2 && r.obj["error"] as? String == "usage", "\(args): \(r.raw)")
    }
    // valid integers still parse (and reach the daemon, which is not running here)
    #expect(cli(["profile", "hints", "h/main", "--max", "2"], dir).exit == 0)
    #expect(cli(["train", "trial", "--window", "1", "--seed", "7"], dir).obj["error"] as? String == "daemon_not_running")
    #expect(
        cli(["tone", "sweep", "--from", "1k", "--to", "2k", "--loops", "8"], dir).obj["error"] as? String
            == "daemon_not_running")
}

@Test func argsIntRejectsNonIntegers() throws {
    let a = try Args(["--n", "3", "--big", "1e300", "--frac", "1.5", "--nan", "nan"], opts: ["n", "big", "frac", "nan"])
    #expect(try a.int("n", range: 1...8) == 3)
    #expect(try a.int("missing", range: 1...8) == nil)
    for k in ["big", "frac", "nan"] {
        #expect(throws: EarqError.self) { try a.int(k, range: Int.min...Int.max) }
    }
    #expect(throws: EarqError.self) { try a.int("n", range: 4...8) }
}

import Foundation
import Testing

@testable import EarqCore

@Test(arguments: ["0.12", "0.06"]) func ar5000FitsWideSignalHunts(speed: String) throws {
    let rec = Recorder()
    try rec.setUp([:])
    let parsed = try AutoEq.parse(fixture("aune-ar5000-kr0mka"))
    let p = AutoEq.makeProfile(name: "ar5000/main", parsed: parsed, source: "fixture", upTo: 1000).profile
    _ = try ProfileStore(dir: rec.dir.appendingPathComponent("profiles")).create(p, overwrite: false)
    let args = ["train", "trial", "ar5000/main", "--gain", "6", "--q", "2", "--signal", "pink-oct", "--speed", speed]
    let r = cli(args + ["--kind", "peak", "--seed", "1"], rec.dir)
    #expect(r.exit == 0, "\(r.raw)")
    let catchRun = cli(args + ["--kind", "none"], rec.dir)
    #expect(catchRun.exit == 0, "\(catchRun.raw)")
    #expect(r.obj["sweep"] as? [String: Double] == catchRun.obj["sweep"] as? [String: Double])
}

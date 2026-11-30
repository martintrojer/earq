import Foundation
import Testing

@testable import EarqCore

@Test func simplifyFitsTheDogfoodPairAndKeepsTheDryRunReadOnly() throws {
    let dir = tmpDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(dir: dir.appendingPathComponent("profiles"))
    let body =
        #"{"bands":[{"type":"peak","fc_hz":7000,"gain_db":-3,"q":4},{"type":"peak","fc_hz":8400,"gain_db":-3,"q":4}]}"#
    let original = try store.apply(name: "p", json: Data(body.utf8)).profile
    let preview = cli(["profile", "simplify", "p", "--dry-run", "--if-rev", original.rev], dir)
    #expect(preview.exit == 0, "\(preview.raw)")
    #expect(preview.obj["saved"] as? Bool == false)
    #expect((preview.obj["merges"] as? [[String: Any]])?.count == 1)
    #expect(try store.load("p") == original)
    let saved = cli(["profile", "simplify", "p", "--if-rev", original.rev], dir)
    #expect(saved.exit == 0 && saved.obj["saved"] as? Bool == true, "\(saved.raw)")
    let simplified = try store.load("p")
    #expect(simplified.bands.count == 1)
    let hz = EQMath.logGrid(from: 20, to: 20_000, points: 5001)
    let worst =
        hz.map { f in
            abs(
                original.bands.reduce(0) { $0 + EQMath.bandDb($1, at: f) }
                    - simplified.bands.reduce(0) { $0 + EQMath.bandDb($1, at: f) })
        }.max() ?? .infinity
    #expect(worst <= 0.5)
    #expect(cli(["profile", "simplify", "p", "--if-rev", original.rev], dir).obj["error"] as? String == "rev_mismatch")
}

@Test func simplifyNeverCombinesDifferentChannelsTypesOrDisabledBands() {
    let dir = tmpDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let body = #"""
        {"bands":[
          {"type":"peak","channel":"left","fc_hz":1000,"gain_db":-3,"q":2},
          {"type":"peak","channel":"both","fc_hz":1001,"gain_db":-3,"q":2},
          {"type":"lowshelf","channel":"both","fc_hz":1002,"gain_db":-3,"q":2},
          {"type":"lowshelf","channel":"both","fc_hz":1003,"gain_db":-3,"q":2,"enabled":false}
        ]}
        """#
    let original = cli(["profile", "apply", "p", body], dir)
    let r = cli(["profile", "simplify", "p", "--max-error-db", "50"], dir)
    #expect(r.exit == 0 && r.obj["rev"] as? String == original.obj["rev"] as? String)
    #expect((r.obj["merges"] as? [[String: Any]])?.isEmpty == true)
    #expect(r.obj["saved"] as? Bool == false)
}

@Test func simplifyRejectsAnUnfittablePairAndDoesNotWriteLockedProfiles() throws {
    let dir = tmpDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let body =
        #"{"bands":[{"type":"peak","fc_hz":7000,"gain_db":-9,"q":40},{"type":"peak","fc_hz":8100,"gain_db":-9,"q":40}]}"#
    let p = cli(["profile", "apply", "p", body], dir)
    let r = cli(["profile", "simplify", "p"], dir)
    #expect(r.exit == 0 && r.obj["rev"] as? String == p.obj["rev"] as? String, "\(r.raw)")
    #expect((r.obj["merges"] as? [[String: Any]])?.isEmpty == true)
    _ = cli(["profile", "apply", "p", #"{"locked":true}"#], dir)
    #expect(cli(["profile", "simplify", "p"], dir).obj["error"] as? String == "locked")
}

import Foundation
import Testing

@testable import EarqCore

@Suite("earqd file watching")
struct WatcherTests {
    /// Simulates an editor / `git checkout`: write a temp file in the directory, then rename over.
    func atomicReplace(_ url: URL, _ text: String) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).swp")
        try text.write(to: tmp, atomically: false, encoding: .utf8)
        guard rename(tmp.path, url.path) == 0 else { throw EarqError("rename", "rename failed") }
    }

    @Test func atomicRenameReloadsAndInvalidJSONKeepsLastGood() throws {
        let d = try Daemon()
        let rev1 = try d.profile("p1")
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        try d.call("slots", ["a": .string("p1")])
        try d.call("use", ["state": .string("a")])
        #expect(try d.status()["slots"]["a"]["rev"].string == rev1)

        // hand edit via atomic rename (no IPC notification)
        let url = d.store.dir.appendingPathComponent("p1.json")
        var p = try d.store.load("p1")
        p.bands[0].gainDb = -7
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try atomicReplace(url, String(decoding: try e.encode(p), as: UTF8.self))
        let rev2 = try d.store.load("p1").rev
        #expect(rev2 != rev1)
        #expect(eventually { (try? d.status())?["slots"]["a"]["rev"].string == rev2 })

        // broken JSON: keep last good chain/rev, flag the error
        try atomicReplace(url, "{ this is not json")
        #expect(eventually { (try? d.status())?["slots"]["a"]["error"].string != nil })
        let s = try d.status()
        #expect(s["slots"]["a"]["rev"].string == rev2)
        #expect(s["slots"]["a"]["loaded"].bool == true)
        #expect(s["effective_state"].string == "a")
        #expect(s["slots"]["a"]["error"].string?.contains("last good") == true)

        // fixed again: error clears
        p.bands[0].gainDb = -2
        try atomicReplace(url, String(decoding: try e.encode(p), as: UTF8.self))
        let rev3 = try d.store.load("p1").rev
        #expect(eventually { (try? d.status())?["slots"]["a"]["rev"].string == rev3 })
        #expect(try d.status()["slots"]["a"]["error"].isNull)
    }

    @Test func inPlaceEditIsPickedUp() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        let url = d.store.dir.appendingPathComponent("p1.json")
        var p = try d.store.load("p1")
        p.preampDb = -9
        let h = try FileHandle(forWritingTo: url)
        try h.truncate(atOffset: 0)
        try h.write(contentsOf: try JSONEncoder().encode(p))
        try h.close()
        let rev = try d.store.load("p1").rev
        #expect(eventually { (try? d.status())?["slots"]["a"]["rev"].string == rev })
    }

    @Test func configHandEditsApplyAndInvalidKeepsLastGood() throws {
        let d = try Daemon()
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        // valid hand edit (atomic rename)
        var c = try EarqPaths(supportDir: d.dir).loadConfig()
        c.switch.crossfadeMs = 42
        c.output.device = "sim-speakers"
        try atomicReplace(d.paths.configURL, String(decoding: try JSONEncoder().encode(c), as: UTF8.self))
        #expect(eventually { (try? d.status())?["config"]["switch"]["crossfade_ms"].number == 42 })
        #expect(try d.status()["output"]["device"].string == "sim-speakers")

        // invalid hand edit: last good stays, status line says so, writes are refused
        try atomicReplace(d.paths.configURL, #"{"state": "sideways"}"#)
        #expect(eventually { (try? d.status())?["config_error"].string != nil })
        let s = try d.status()
        #expect(s["config"]["switch"]["crossfade_ms"].number == 42)
        #expect(s["status_line"].string?.hasPrefix("config error") == true)
        #expect(d.error("config", ["key": .string("log.level"), "value": .string("debug")]) == "config_invalid")
        #expect(try String(contentsOf: d.paths.configURL, encoding: .utf8).contains("sideways"))  // never clobbered

        // repaired: applied again
        c.switch.crossfadeMs = 7
        try atomicReplace(d.paths.configURL, String(decoding: try JSONEncoder().encode(c), as: UTF8.self))
        #expect(eventually { (try? d.status())?["config"]["switch"]["crossfade_ms"].number == 7 })
        #expect(try d.status()["config_error"].isNull)
    }

    @Test func profilesDirChangeRewatches() throws {
        let d = try Daemon()
        let alt = d.dir.appendingPathComponent("alt-profiles")
        let altStore = ProfileStore(dir: alt)
        _ = try altStore.apply(name: "x", json: Data(#"{"bands":[]}"#.utf8))
        try d.call("config", ["key": .string("profiles.dir"), "value": .string(alt.path)])
        try d.call("slots", ["a": .string("x")])
        let rev = try altStore.apply(name: "x", json: Data(#"{"preamp_db":-2,"bands":[]}"#.utf8)).profile.rev
        #expect(eventually { (try? d.status())?["slots"]["a"]["rev"].string == rev })
    }
}

extension WatcherTests {
    @Test func rapidProfilesDirChangesEndWatchingTheLastDir() throws {
        let d = try Daemon()
        let alt = d.dir.appendingPathComponent("alt-profiles")
        let altStore = ProfileStore(dir: alt)
        _ = try altStore.apply(name: "x", json: Data(#"{"bands":[]}"#.utf8))
        for i in 0..<40 {
            try d.call("config", ["key": .string("profiles.dir"), "value": i % 2 == 0 ? .string(alt.path) : .null])
        }
        try d.call("config", ["key": .string("profiles.dir"), "value": .string(alt.path)])
        try d.call("slots", ["a": .string("x")])
        let rev = try altStore.apply(name: "x", json: Data(#"{"preamp_db":-2,"bands":[]}"#.utf8)).profile.rev
        #expect(eventually { (try? d.status())?["slots"]["a"]["rev"].string == rev })
        #expect(try d.call("ping")["pong"].bool == true)
    }
}

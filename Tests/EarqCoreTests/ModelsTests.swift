import Foundation
import Testing

@testable import EarqCore

@Test func configDefaults() throws {
    let c = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
    #expect(c.state == .detached)
    #expect(c.output.device == nil)
    #expect(c.headroom.mode == .profile)
    #expect(c.switch.crossfadeMs == 10)
    #expect(c.input.source == .app(bundleID: "com.apple.Music"))
    #expect(c.sweep.levelDbfs == -45)
    #expect(c.sweep.octavesPerSecond == 0.12)
    #expect(c.launchAtLogin)
}

@Test func profileRoundTripSnakeCase() throws {
    let p = Profile(
        name: "t", preampDb: -3, tilt: Tilt(db: 1, excludeMid: true),
        bands: [Band(id: "b1", type: .lowshelf, fcHz: 105, gainDb: 5.5, q: 0.7)])
    let data = try JSONEncoder().encode(p)
    let s = String(decoding: data, as: UTF8.self)
    #expect(s.contains("preamp_db") && s.contains("fc_hz") && s.contains("exclude_mid"))
    #expect(try JSONDecoder().decode(Profile.self, from: data) == p)
}

@Test func ipcRoundTrip() throws {
    let r = IPCRequest(id: "1", method: "use", params: ["state": .string("a")])
    #expect(try JSONDecoder().decode(IPCRequest.self, from: JSONEncoder().encode(r)) == r)
    let e = IPCResponse.failure(id: "1", code: "daemon_not_running", message: "x")
    #expect(try JSONDecoder().decode(IPCResponse.self, from: JSONEncoder().encode(e)) == e)
}

@Test func fixturesPresent() throws {
    for (n, pre) in [("arya-organic-kr0mka", "-4.9"), ("aune-ar5000-kr0mka", "-3.9")] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/\(n).txt")
        let t = try String(contentsOf: url, encoding: .utf8)
        #expect(t.hasPrefix("Preamp: \(pre) dB"))
        #expect(t.split(separator: "\n").filter { $0.hasPrefix("Filter") }.count == 10)
    }
}

@Test func partialNestedConfigUsesDefaults() throws {
    let c = try JSONDecoder().decode(
        Config.self,
        from: Data(
            #"{"sweep":{"level_dbfs":-50},"autoeq":{"form_factor":"over-ear"},"switch":{},"slots":{"a":"arya"}}"#.utf8))
    #expect(c.sweep.levelDbfs == -50)
    #expect(c.sweep.signal == .pinkThird)
    #expect(c.sweep.octavesPerSecond == 0.12)
    #expect(c.sweep.stopHotkey == "cmd+'")
    #expect(c.autoeq.formFactor == "over-ear")
    #expect(c.autoeq.cacheDir == nil && c.profiles.dir == nil)  // nil: under the support dir
    #expect(c.switch.crossfadeMs == 10)
    #expect(c.slots.a == "arya" && c.slots.b == nil)
}

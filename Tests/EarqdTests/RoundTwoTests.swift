import Foundation
import Testing

@testable import EarqCore

// Regression tests for the second review round (daemon side).

@Suite("IPC integer validation")
struct IPCIntegerTests {
    @Test func nonIntegralOrHugeLoopsAreUsageErrorsAndTheDaemonSurvives() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let base: [String: JSONValue] = ["from_hz": .number(1000), "to_hz": .number(2000)]
        for bad: JSONValue in [.number(1.9), .number(1e30), .string("1e30"), .number(-1), .number(9)] {
            #expect(d.error("tone.sweep", base.merging(["loops": bad]) { $1 }) == "usage", "\(bad)")
        }
        #expect(try d.call("ping")["pong"].bool == true)
        #expect(try d.call("tone.status")["status"].string == "idle")  // nothing started
        let ok = try d.call("tone.sweep", base.merging(["loops": .number(2)]) { $1 })
        #expect(ok["loops"].number == 2)
        try d.call("tone.stop")
    }

    @Test func hugeArmingGenerationIsRejectedNotATrap() throws {
        let d = try Daemon()
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        #expect(d.error("debug.arm", ["route": .string("sim-dac"), "generation": .number(1e30)]) == "usage")
        #expect(d.error("debug.arm", ["route": .string("sim-dac"), "generation": .number(1.5)]) == "usage")
        #expect(try d.call("ping")["pong"].bool == true)
    }
}

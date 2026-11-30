import EarqCore
import Testing

@Suite("cold IO watchdog")
struct ColdStartTests {
    @Test func slowFirstCallbackDoesNotAbandonToneButALaterStallDoes() throws {
        let d = try Daemon(env: Daemon.fastWatchdog)
        try d.setUpPresetA()
        try d.arm()
        try d.call("debug.render", ["manual": .bool(true)])
        try d.call("debug.first_callback")
        try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(1000)])

        let cold = try d.call("debug.watchdog", ["advance_ms": .number(3000)])
        try #require(cold["tone"]["run"]["outcome"].string == "running")
        #expect(cold["io"]["stalled"].bool == false)
        #expect(d.error("debug.render", ["frames": .number(512)]) == "callback_held")
        try d.call("debug.first_callback", ["held": .bool(false)])
        let block = try d.call("debug.render", ["frames": .number(4096)])
        #expect((block["peak"].number ?? 0) > 0)
        try d.call("debug.watchdog")
        let stuck = try d.call("debug.watchdog", ["advance_ms": .number(501)])
        #expect(stuck["io"]["stalled"].bool == true)
        #expect(stuck["tone"]["run"]["outcome"].string == "aborted: stall")
    }

    @Test func aMissingFirstCallbackStillDetaches() throws {
        let d = try Daemon(env: Daemon.fastWatchdog)
        try d.setUpPresetA()
        try d.arm()
        try d.call("debug.render", ["manual": .bool(true)])
        try d.call("debug.first_callback")
        try d.call("tone.sweep", ["from_hz": .number(1000), "to_hz": .number(1000)])
        let stuck = try d.call("debug.watchdog", ["advance_ms": .number(10_100)])
        #expect(stuck["io"]["stalled"].bool == true)
        #expect(stuck["tone"]["run"]["outcome"].string == "aborted: stall")
    }
}

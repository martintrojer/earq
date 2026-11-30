import EarqCore
import Testing

@Suite("preset switching hotkeys")
struct SwitchHotkeyTests {
    @Test func oldConfigsDecodeAndSwitchChordsRoundTripAndRejectConflicts() throws {
        let d = try Daemon(config: #"{"switch":{"crossfade_ms":50}}"#)
        #expect(try d.status()["config_error"].isNull)
        #expect(d.cli(["config", "switch.toggle_hotkey"])["value"].isNull)
        #expect(d.cli(["config", "switch.cycle_hotkey"])["value"].isNull)
        d.cli(["config", "switch.toggle_hotkey", "ctrl+opt+1"])
        d.cli(["config", "switch.cycle_hotkey", "shift+cmd+f13"])
        try d.restart()
        #expect(d.cli(["config", "switch.toggle_hotkey"])["value"].string == "ctrl+opt+1")
        let sw = d.cli(["status"])["switch"]
        #expect(sw["cycle_hotkey"].string == "shift+cmd+f13")
        #expect(sw["toggle_hotkey_state"].string?.hasPrefix("unavailable:") == true)
        #expect(sw["cycle_hotkey_state"].string?.hasPrefix("unavailable:") == true)

        for (key, chord) in [
            ("switch.cycle_hotkey", "bogus"),
            ("switch.cycle_hotkey", "OPTION+control+1"),
            ("switch.cycle_hotkey", "command+quote"),
            ("switch.cycle_hotkey", "command+semicolon"),
            ("sweep.stop_hotkey", "cmd+shift+F13"),
        ] {
            #expect(d.cli(["config", key, chord], exit: 1)["error"].string == "invalid_value")
        }
        #expect(d.cli(["config", "switch.cycle_hotkey"])["value"].string == "shift+cmd+f13")
        #expect(d.cli(["config", "switch.cycle_hotkey", "null"])["value"].isNull)
    }

    /// Switch keys stay registered in every app, so a bare key would be swallowed everywhere.
    @Test func switchHotkeysNeedAModifier() throws {
        let d = try Daemon()
        for k in ["switch.toggle_hotkey", "switch.cycle_hotkey"] {
            let r = d.cli(["config", k, "x"], exit: 1)
            #expect(r["error"].string == "invalid_value")
            #expect(r["message"].string?.contains("modifier") == true, "\(r)")
        }
        #expect(d.cli(["config", "sweep.stop_hotkey", "escape"])["saved"].bool == true)  // sweep-only: bare is fine
    }

    @Test func simulatedHotkeyUsesTheNormalUsePath() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        d.cli(["config", "switch.toggle_hotkey", "ctrl+opt+1"])
        d.cli(["config", "switch.cycle_hotkey", "ctrl+opt+2"])
        func press(_ action: String) throws -> JSONValue {
            try d.call("debug.hotkey", ["action": .string(action)])
        }
        #expect(d.error("debug.hotkey", ["action": .string("toggle")]) == "no_slot")
        #expect(d.cli(["status"])["desired_state"].string == "a")
        try d.profile("p2")
        d.cli(["slots", "--b", "p2"])
        d.cli(["use", "off"])
        for (action, state) in [
            ("toggle", "a"), ("toggle", "b"), ("toggle", "a"), ("cycle", "b"), ("cycle", "off"), ("cycle", "a"),
        ] {
            #expect(try press(action)["effective_state"].string == state)
            #expect(d.cli(["status"])["desired_state"].string == state)
        }
        try d.restart()
        #expect(d.cli(["status"])["desired_state"].string == "a")
        d.cli(["config", "switch.toggle_hotkey", "null"])
        #expect(d.error("debug.hotkey", ["action": .string("toggle")]) == "hotkey_unavailable")
    }
}

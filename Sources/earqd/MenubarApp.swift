import AppKit
import Carbon.HIToolbox
import EarqCore
import Foundation
import ServiceManagement

// MARK: - Hotkey spec ("ctrl+opt+cmd+p")

struct HotKeySpec: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32  // Carbon modifier mask
    var display: String

    private static let keys: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "space": kVK_Space, "escape": kVK_Escape, "esc": kVK_Escape,
        "'": kVK_ANSI_Quote, "quote": kVK_ANSI_Quote, ";": kVK_ANSI_Semicolon, "semicolon": kVK_ANSI_Semicolon,
        "\\": kVK_ANSI_Backslash, "backslash": kVK_ANSI_Backslash, "/": kVK_ANSI_Slash, "slash": kVK_ANSI_Slash,
        ",": kVK_ANSI_Comma, "comma": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "period": kVK_ANSI_Period,
        "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal,
        "f13": kVK_F13, "f14": kVK_F14, "f15": kVK_F15, "f16": kVK_F16, "f17": kVK_F17, "f18": kVK_F18, "f19": kVK_F19,
    ]
    private static let names: [Int: String] = [
        kVK_Escape: "Esc", kVK_Space: "Space", kVK_ANSI_Quote: "'", kVK_ANSI_Semicolon: ";", kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Slash: "/", kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_LeftBracket: "[",
        kVK_ANSI_RightBracket: "]", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=",
    ]

    static func == (a: Self, b: Self) -> Bool { a.keyCode == b.keyCode && a.modifiers == b.modifiers }

    init?(_ s: String) {
        let parts = s.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        // Bare keys (e.g. "escape") are allowed, useful for the sweep stop key.
        guard let key = parts.last, let code = Self.keys[key] else { return nil }
        var mods: UInt32 = 0
        var disp = ""
        for m in parts.dropLast() {
            switch m {
            case "ctrl", "control": mods |= UInt32(controlKey); disp += "⌃"
            case "opt", "option", "alt": mods |= UInt32(optionKey); disp += "⌥"
            case "shift": mods |= UInt32(shiftKey); disp += "⇧"
            case "cmd", "command": mods |= UInt32(cmdKey); disp += "⌘"
            default: return nil
            }
        }
        keyCode = UInt32(code); modifiers = mods
        display = disp + (Self.names[code] ?? key.uppercased())
    }
}

// MARK: - Carbon global hotkeys

final class HotKeyCenter {
    enum Action: CaseIterable {
        case stop, toggle, cycle

        func configured(in c: Config) -> String? {
            switch self {
            case .stop: return c.sweep.stopHotkey
            case .toggle: return c.switch.toggleHotkey
            case .cycle: return c.switch.cycleHotkey
            }
        }
    }
    private var refs: [Action: (ref: EventHotKeyRef, id: UInt32)] = [:]
    private var nextID: UInt32 = 0
    private var requested: [Action: HotKeySpec] = [:]
    private var states: [Action: HotkeyState] = [:]
    private var handler: EventHandlerRef?
    private let signature: OSType = 0x6561_7271  // 'earq'
    var onPress: ((Action, HotKeySpec) -> Void)?

    private func installHandler() -> OSStatus {
        guard handler == nil else { return noErr }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let cb: EventHandlerUPP = { _, event, user in
            guard let event, let user else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let s = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard s == noErr else { return s }
            let me = Unmanaged<HotKeyCenter>.fromOpaque(user).takeUnretainedValue()
            guard id.signature == me.signature, let a = me.refs.first(where: { $0.value.id == id.id })?.key,
                let key = me.requested[a]
            else { return OSStatus(eventNotHandledErr) }
            me.onPress?(a, key)
            return noErr
        }
        return InstallEventHandler(
            GetApplicationEventTarget(), cb, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    /// Leave unchanged registrations alone when the sweep stop chord comes and goes.
    /// Release changed chords first so a config reload can swap two actions' keys.
    func sync(_ keys: [Action: HotKeySpec]) -> [Action: HotkeyState] {
        let changed = Action.allCases.filter { keys[$0] != requested[$0] }
        for a in changed {
            if let entry = refs.removeValue(forKey: a) { UnregisterEventHotKey(entry.ref) }
            states[a] = nil
        }
        requested = keys
        for a in changed {
            guard let k = keys[a] else { continue }
            var ref: EventHotKeyRef?
            nextID &+= 1  // events queued for a removed registration cannot trigger its replacement
            let installed = installHandler()
            let s =
                installed != noErr
                ? installed
                : RegisterEventHotKey(
                    k.keyCode, k.modifiers, EventHotKeyID(signature: signature, id: nextID),
                    GetApplicationEventTarget(), 0, &ref)
            if s == noErr, let ref {
                refs[a] = (ref, nextID)
                states[a] = .registered
            } else {
                states[a] = .failed("\(k.display) unavailable (OSStatus \(s)); use the menubar")
            }
        }
        return states
    }

    func unregister() {
        _ = sync([:])
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}

// MARK: - Launch at login

enum LoginItem {
    static func status() -> LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    /// Only meaningful from a signed .app bundle; failures are logged, never fatal.
    static func sync(enabled: Bool) {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }
        let svc = SMAppService.mainApp
        do {
            if enabled, svc.status == .notRegistered || svc.status == .notFound { try svc.register() }
            if !enabled, svc.status == .enabled || svc.status == .requiresApproval { try svc.unregister() }
        } catch {
            FileHandle.standardError.write(Data("earqd [warn] SMAppService: \(error)\n".utf8))
        }
    }
}

// MARK: - Menubar

@MainActor
final class MenubarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let daemon: EarqdDaemon
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private let hotkeys = HotKeyCenter()
    private var model = MenuModel()
    private var sweepItem: NSMenuItem?
    private var liveTimer: Timer?
    private var requestedKeys: [HotKeyCenter.Action: HotKeySpec]?
    private lazy var statusIcon: NSImage = Self.makeMenubarIcon()

    /// Crisp 18x18pt template icon (outlined ear + DSP waveform pulse).
    private static func makeMenubarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let r = rect.insetBy(dx: 0.5, dy: 0.5)
            let w = r.width, h = r.height, ox = r.minX, oy = r.minY
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * w, y: oy + y * h) }

            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setLineWidth(1.45)

            // Upper ear helix (open on right for pulse)
            let upper = CGMutablePath()
            upper.move(to: p(0.20, 0.55))
            upper.addCurve(to: p(0.48, 0.89), control1: p(0.16, 0.80), control2: p(0.31, 0.90))
            upper.addCurve(to: p(0.75, 0.64), control1: p(0.67, 0.88), control2: p(0.77, 0.77))
            ctx.addPath(upper)
            ctx.strokePath()

            // Lower lobe
            let lower = CGMutablePath()
            lower.move(to: p(0.69, 0.34))
            lower.addCurve(to: p(0.43, 0.11), control1: p(0.64, 0.19), control2: p(0.56, 0.10))
            lower.addCurve(to: p(0.27, 0.24), control1: p(0.33, 0.12), control2: p(0.28, 0.17))
            ctx.addPath(lower)
            ctx.strokePath()

            // DSP waveform pulse entering the ear canal
            ctx.setLineWidth(1.35)
            let pulse = CGMutablePath()
            let pts: [(CGFloat, CGFloat)] = [
                (0.30, 0.49), (0.39, 0.49), (0.47, 0.69), (0.56, 0.30),
                (0.65, 0.63), (0.73, 0.43), (0.79, 0.49), (0.91, 0.49),
            ]
            for (i, pt) in pts.enumerated() {
                if i == 0 { pulse.move(to: p(pt.0, pt.1)) } else { pulse.addLine(to: p(pt.0, pt.1)) }
            }
            ctx.addPath(pulse)
            ctx.strokePath()
            return true
        }
        img.isTemplate = true
        return img
    }

    init(daemon: EarqdDaemon) {
        self.daemon = daemon
        super.init()
    }

    func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = self
        app.run()
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        hotkeys.onPress = { [weak self] action, chord in
            guard let self else { return }
            self.report(self.daemon.performHotkey(action, chord: chord))
        }
        daemon.setOnChange { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        LoginItem.sync(enabled: daemon.menuModel().config.launchAtLogin)
        refresh()
    }

    func applicationWillTerminate(_ n: Notification) {
        hotkeys.unregister()
        daemon.shutdown()
    }

    private func refresh() {
        model = daemon.menuModel()
        let t: String
        switch model.effective {
        case .a: t = "A"
        case .b: t = "B"
        case .off: t = "Off"
        case .detached: t = "–"
        }
        item.button?.image = statusIcon
        item.button?.imagePosition = .imageLeading
        item.button?.title = model.toneRunning ? " \(t) ♪" : " \(t)"
        item.button?.toolTip = "earq: \(model.statusLine)"
        syncHotkeys()
        syncLiveTimer()
        rebuild()
    }

    private func syncHotkeys() {
        var keys: [HotKeyCenter.Action: HotKeySpec] = [:]
        for a in HotKeyCenter.Action.allCases where a != .stop || model.sweeping {
            keys[a] = a.configured(in: model.config).flatMap(HotKeySpec.init)
        }
        guard keys != requestedKeys else { return }
        let states = hotkeys.sync(keys)
        for (a, state) in states where keys[a] != requestedKeys?[a] {
            if case .failed(let reason) = state { daemon.log(.warn, "hotkey \(reason)") }
        }
        requestedKeys = keys
        daemon.setHotkeyStates(keys, states)
    }

    /// Tone completion is sample-counted in earq_dsp; poll so the menu (and hotkeys) follow it,
    /// including during menu tracking (common run loop modes).
    private func syncLiveTimer() {
        if model.toneRunning, liveTimer == nil {
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.liveUpdate() }
            }
            RunLoop.main.add(t, forMode: .common)
            liveTimer = t
        } else if !model.toneRunning, let t = liveTimer {
            t.invalidate(); liveTimer = nil
        }
    }

    private func liveUpdate() {
        let m = daemon.menuModel()
        if m.toneRunning != model.toneRunning { refresh(); return }
        model = m
        sweepItem?.title = sweepTitle()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        model = daemon.menuModel()
        rebuild()
    }

    // MARK: building

    private func add(
        _ m: NSMenu, _ title: String, _ action: Selector? = nil, rep: Any? = nil, on: Bool = false,
        enabled: Bool = true, tip: String? = nil, key: String = ""
    ) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = action == nil ? nil : self
        i.representedObject = rep
        i.state = on ? .on : .off
        i.isEnabled = enabled
        i.toolTip = tip
        m.addItem(i)
        return i
    }

    /// Ghosted: disabled, shows the value, tooltip names the CLI command.
    private func ghost(_ m: NSMenu, _ title: String, _ key: String) {
        _ = add(m, title, enabled: false, tip: "earq config \(key) <value>")
    }

    private func submenu(_ parent: NSMenu, _ title: String) -> NSMenu {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu(title: title)
        sub.autoenablesItems = false
        i.submenu = sub
        i.isEnabled = true  // parents stay enabled so ghosted children can be inspected
        parent.addItem(i)
        return sub
    }

    private static func hz(_ f: Double) -> String {
        f >= 1000 ? "\(fmt((f / 100).rounded() / 10)) kHz" : "\(Int(f.rounded())) Hz"
    }

    private func sweepTitle() -> String {
        let sig =
            model.toneSignal?.shortLabel ?? ""
        let f = model.toneHz > 0 ? Self.hz(model.toneHz) : "…"
        return "\(model.toneKind == .audition ? "Audition" : "Sweep"): \(f) (\(sig))"
    }

    private func rebuild() {
        menu.removeAllItems()
        let m = model
        let c = m.config
        let note = m.effective != m.desired ? " — \(m.reason ?? "inactive")" : ""
        let disp: (String?) -> String = { n in
            guard let n else { return "(empty)" }
            if let h = m.headphone, n.hasPrefix("\(h)/") { return String(n.dropFirst(h.count + 1)) }
            return n
        }
        let toggle = c.switch.toggleHotkey.flatMap(HotKeySpec.init).map { " · \($0.display) Toggle" } ?? ""
        let cycle = c.switch.cycleHotkey.flatMap(HotKeySpec.init).map { " · \($0.display) Cycle" } ?? ""
        // Chord labels (not local AppKit key equivalents): these actions are relative to the current preset.
        func level(_ i: Int) -> String {
            guard let db = m.loudness[i] else { return "" }
            return " — \(fmt(db)) dB est., \(fmt(m.trims[i])) dB trim"
        }
        _ = add(
            menu, "Preset A: \(disp(m.slotNames[0]))" + level(0) + toggle + cycle + (m.desired == .a ? note : ""),
            #selector(useState(_:)), rep: "a", on: m.desired == .a, enabled: m.slotNames[0] != nil)
        _ = add(
            menu, "Preset B: \(disp(m.slotNames[1]))" + level(1) + toggle + cycle + (m.desired == .b ? note : ""),
            #selector(useState(_:)), rep: "b", on: m.desired == .b, enabled: m.slotNames[1] != nil)
        _ = add(
            menu, "Off (bypass)" + level(2) + cycle + (m.desired == .off ? note : ""), #selector(useState(_:)),
            rep: "off",
            on: m.desired == .off)
        menu.addItem(.separator())

        let hpMenu = submenu(menu, "Headphone: \(m.headphone ?? "none")")
        if m.headphones.isEmpty { _ = add(hpMenu, "No headphones yet", enabled: false) }
        for h in m.headphones {
            _ = add(hpMenu, h, #selector(selectHeadphone(_:)), rep: HeadphoneChoice(name: h), on: m.headphone == h)
        }
        hpMenu.addItem(.separator())
        _ = add(
            hpMenu, "None (all profiles)", #selector(selectHeadphone(_:)), rep: HeadphoneChoice(name: nil),
            on: m.headphone == nil)

        for (i, label) in [(0, "Slot A profile"), (1, "Slot B profile")] {
            let sub = submenu(menu, label + (m.slotErrors[i] != nil ? " ⚠︎" : ""))
            if m.profiles.isEmpty { _ = add(sub, "No profiles in \(m.profilesDir)", enabled: false) }
            for p in m.profiles {
                _ = add(
                    sub, disp(p), #selector(assignSlot(_:)), rep: SlotChoice(slot: i == 0 ? "a" : "b", profile: p),
                    on: m.slotNames[i] == p)
            }
            sub.addItem(.separator())
            _ = add(
                sub, "None", #selector(assignSlot(_:)), rep: SlotChoice(slot: i == 0 ? "a" : "b", profile: nil),
                on: m.slotNames[i] == nil)
            if let e = m.slotErrors[i] { _ = add(sub, "Error: \(e)", enabled: false) }
        }
        let out = submenu(menu, "Output: \(m.outputName ?? m.outputUID ?? "not set")")
        for d in m.outputs {
            _ = add(
                out, "\(d.name) (\(Self.hz(d.rate)))", #selector(selectOutput(_:)), rep: d.uid,
                on: d.uid == m.outputUID,
                tip: d.uid)
        }
        if let uid = m.outputUID, !m.outputs.contains(where: { $0.uid == uid }) {
            _ = add(out, "\(uid) (not connected)", enabled: false)
        }
        let routeName = m.outputName ?? m.route ?? "output"
        _ = add(
            menu, m.route == nil ? "Allow Test Tones (no output connected)" : "Allow Test Tones on \(routeName)",
            #selector(toggleArming(_:)), on: m.armed, enabled: m.route != nil,
            tip: "Local arming: agent tone/sweep commands are refused until you allow them for this output route")
        menu.addItem(.separator())

        if m.toneRunning {
            sweepItem = add(menu, sweepTitle(), enabled: false)
            _ = add(
                menu, "Stop (\(HotKeySpec(c.sweep.stopHotkey)?.display ?? c.sweep.stopHotkey))", #selector(stopTone))
            menu.addItem(.separator())
        } else {
            sweepItem = nil
        }

        ghost(menu, "Input: \(c.input.source.label)", "input.source")
        ghost(menu, "Sample rate: \(Self.hz(m.sampleRate))", "(read-only: set the DAC rate in Audio MIDI Setup)")
        ghost(menu, "Headroom: \(c.headroom.mode == .profile ? "profile preamp" : "auto")", "headroom.mode")
        ghost(menu, "Crossfade: \(fmt(c.switch.crossfadeMs)) ms", "switch.crossfade_ms")
        ghost(menu, "Preset level match: \(c.switch.levelMatch ? "on" : "off")", "switch.level_match")
        ghost(menu, "Profiles: \(m.profilesDir)", "profiles.dir")
        let aeq = submenu(menu, "AutoEq")
        ghost(aeq, "Source: \(c.autoeq.source)", "autoeq.source")
        ghost(
            aeq,
            "Measurers: \(c.autoeq.measurers.isEmpty ? "no preference" : c.autoeq.measurers.joined(separator: ", "))",
            "autoeq.measurers")
        ghost(aeq, "Form factor: \(c.autoeq.formFactor ?? "any")", "autoeq.form_factor")
        ghost(aeq, "Cache: \(c.autoeq.cacheDir ?? "default (in the earq support folder)")", "autoeq.cache_dir")
        let sw = submenu(menu, "Sweep")
        ghost(sw, "Signal: \(c.sweep.signal.rawValue)", "sweep.signal")
        ghost(sw, "Speed: \(fmt(c.sweep.octavesPerSecond)) oct/s", "sweep.octaves_per_second")
        ghost(sw, "Reaction: \(fmt(c.sweep.reactionMs)) ms", "sweep.reaction_ms")
        ghost(sw, "Audition width: \(fmt(c.sweep.auditionWidthOctaves)) oct", "sweep.audition_width_octaves")
        ghost(sw, "Level: \(fmt(c.sweep.levelDbfs)) dBFS (ceiling −20 dBFS)", "sweep.level_dbfs")
        ghost(sw, "Stop hotkey: \(c.sweep.stopHotkey)", "sweep.stop_hotkey")
        ghost(menu, "Launch at login: \(c.launchAtLogin ? "on" : "off") (\(m.smStatus.rawValue))", "launch_at_login")
        ghost(menu, "Log level: \(c.log.level.rawValue)", "log.level")
        _ = add(menu, "Status: \(m.statusLine)", enabled: false, tip: "earq status")
        menu.addItem(.separator())
        _ = add(
            menu, "Detach audio tap (global off)", #selector(useState(_:)), rep: "detached", on: m.desired == .detached)
        _ = add(menu, "Open Config Folder", #selector(openConfigFolder))
        _ = add(menu, "earq \(EarqVersion.current)", enabled: false, tip: "earq version")
        _ = add(menu, "Quit", #selector(quit), key: "q")
    }

    // MARK: actions

    @objc private func useState(_ s: NSMenuItem) {
        guard let st = s.representedObject as? String else { return }
        report(daemon.perform("use", ["state": .string(st)]))
    }
    /// Menu payloads: nil means "None" and is sent as JSON null.
    private struct HeadphoneChoice { var name: String? }
    private struct SlotChoice { var slot: String; var profile: String? }

    @objc private func selectHeadphone(_ s: NSMenuItem) {
        guard let c = s.representedObject as? HeadphoneChoice else { return }
        report(daemon.perform("headphone", ["name": c.name.map { .string($0) } ?? .null]))
    }
    @objc private func assignSlot(_ s: NSMenuItem) {
        guard let c = s.representedObject as? SlotChoice else { return }
        report(daemon.perform("slots", [c.slot: c.profile.map { .string($0) } ?? .null]))
    }
    @objc private func selectOutput(_ s: NSMenuItem) {
        guard let uid = s.representedObject as? String else { return }
        report(daemon.perform("config", ["key": .string("output.device"), "value": .string(uid)]))
    }
    @objc private func toggleArming(_ s: NSMenuItem) {
        if model.armed { daemon.uiDisarm(); return }
        // Capture the exact route instance shown; the daemon re-checks it on the control queue.
        guard let token = model.routeToken else { return }
        let shown = model.outputName ?? token.route
        let a = NSAlert()
        a.messageText = "Allow test tones on \(shown)?"
        a.informativeText =
            "The agent can then play sweeps and audition bursts on \(shown) (\(token.route)); ceiling −20 dBFS, Music's volume does not apply. Changing the output, unplugging it, sleep or restarting earqd disarms."
        a.addButton(withTitle: "Allow"); a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        report(daemon.uiConfirmArming(token).map { .null })
    }
    @objc private func stopTone() { daemon.perform("tone.stop") }
    @objc private func openConfigFolder() {
        NSWorkspace.shared.open(
            daemon.paths.supportDir)
    }
    @objc private func quit() { NSApp.terminate(nil) }

    private func report(_ r: Result<JSONValue, EarqError>) {
        if case .failure(let e) = r {
            let a = NSAlert()
            a.messageText = "earq: \(e.code)"
            a.informativeText = e.message
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
        refresh()
    }
}

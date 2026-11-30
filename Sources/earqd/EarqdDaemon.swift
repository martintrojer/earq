import AppKit
import EarqCore
import Foundation

// MARK: - Options

struct DaemonOptions {
    var headless = false
    var simulate = false
    var supportDir: URL?
    var watchdogTimeout: TimeInterval = 2.0
    var tccZeroWindow: TimeInterval = 3.0
    var tickInterval: TimeInterval = 0.1

    static let usage = """
        earqd [--headless] [--simulate] [--support-dir <dir>]
          --headless     no menubar (NSStatusItem); IPC, watchers and audio only
          --simulate     simulated audio devices instead of Core Audio (tests / smoke runs); enables debug.* IPC
          --support-dir  override ~/Library/Application Support/earq (also EARQ_SUPPORT_DIR)
        env: EARQD_WATCHDOG_MS, EARQD_TCC_ZERO_MS
        """

    static func parse(_ args: [String], env: [String: String] = ProcessInfo.processInfo.environment) throws
        -> DaemonOptions
    {
        var o = DaemonOptions()
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--headless": o.headless = true
            case "--simulate": o.simulate = true
            case "--support-dir":
                guard i + 1 < args.count else { throw EarqError("usage", "--support-dir requires a value") }
                o.supportDir = URL(fileURLWithPath: EarqPaths.expand(args[i + 1])); i += 1
            default:
                // Ignore launchd/Finder noise such as -psn_0_12345 and -NSDocumentRevisionsDebugMode.
                if !args[i].hasPrefix("-psn") && !args[i].hasPrefix("-NS") && !args[i].hasPrefix("-Apple") {
                    throw EarqError("usage", "unknown argument \(args[i])\n\(usage)")
                }
                if args[i].hasPrefix("-NS") || args[i].hasPrefix("-Apple") { i += 1 }
            }
            i += 1
        }
        if env["EARQD_HEADLESS"] == "1" { o.headless = true }
        if let ms = env["EARQD_WATCHDOG_MS"].flatMap(Double.init), ms > 0 { o.watchdogTimeout = ms / 1000 }
        if let ms = env["EARQD_TCC_ZERO_MS"].flatMap(Double.init), ms > 0 { o.tccZeroWindow = ms / 1000 }
        return o
    }
}

// MARK: - JSON helpers

func str(_ v: JSONValue?) -> String? { if case .string(let s)? = v { return s }; return nil }
func num(_ v: JSONValue?) -> Double? {
    switch v {
    case .number(let d)?: return d
    case .string(let s)?: return Double(s)
    default: return nil
    }
}
func bool(_ v: JSONValue?) -> Bool? {
    switch v {
    case .bool(let b)?: return b
    case .string(let s)?:
        return ["true", "on", "1", "yes"].contains(s) ? true : ["false", "off", "0", "no"].contains(s) ? false : nil
    default: return nil
    }
}
func opt(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
func opt(_ d: Double?) -> JSONValue { d.map { .number($0) } ?? .null }

// MARK: - Menu model (read by the menubar on the main thread)

struct MenuModel {
    var desired: EarqState = .detached
    var effective: EarqState = .detached
    var reason: String?
    var headphone: String?
    var headphones: [String] = []
    var slotNames: [String?] = [nil, nil]
    var slotErrors: [String?] = [nil, nil]
    var profiles: [String] = []
    var outputs: [OutputDevice] = []
    var outputUID: String?
    var outputPresent = false
    var outputName: String?
    var armed = false
    var route: String?
    var routeToken: RouteArming.Token?
    var toneRunning = false
    var toneKind: String?
    var toneSignal: String?
    var toneHz: Double = 0
    var sweeping: Bool { toneRunning && toneKind == "sweep" }
    var config = Config()
    var sampleRate: Double = 0
    var statusLine = ""
    var smStatus = "notFound"
    var supportDir = ""
    var profilesDir = ""
}

// MARK: - Daemon

/// Owns runtime state, the earq_dsp engine and the audio backend. Every mutation runs on `queue`
/// (the single serialized control context required by earq_dsp); IPC, watchers, Core Audio
/// listeners and the menubar all funnel into it.
final class EarqdDaemon: AudioBackendDelegate {
    let options: DaemonOptions
    let paths: EarqPaths
    let queue = DispatchQueue(label: "earqd.control", qos: .userInitiated)
    let backend: AudioBackend
    private let engine: OpaquePointer
    static let maxFrames: UInt32 = 4096
    static let version = EarqVersion.current

    private(set) var config = Config() {
        didSet { logLock.lock(); logLevel = config.log.level; logLock.unlock() }
    }
    private let logLock = NSLock()
    private var logLevel = "info"  // readable from any thread (menubar, IPC)
    private(set) var configError: String?
    private var lastWrittenConfig: Data?
    private var engineRate: Double = 48000
    private var rateError: String?

    struct Slot {
        var name: String?
        var profile: Profile?
        var error: String?
        var mtime: Date?
        var chainLoaded = false
    }
    private var slots = [Slot(), Slot()]

    struct ToneRun {
        var id: UInt64
        var runId: String
        var kind: String  // sweep | audition
        var signal: String
        var channel: String
        var fromHz: Double, toHz: Double
        var ops: Double
        var reactionMs: Double
        var levelDbfs: Double
        var hold: Bool
        var started: Date
        var durationS: Double
        var outcome: String?  // nil while running
        var trial: TrialSpec? = nil  // training sweep: graded and recorded when it ends
    }
    struct TrialSpec {
        var kind: String  // peak | dip | none
        var band: earq_band?  // the hidden fault (nil for catch trials)
        var headphone: String?, profile: String?
        var pulse: Bool
    }
    private var tone: ToneRun?
    private var nextRun: UInt64 = 0
    private var outcomes: [String: String] = [:]
    private var marks: [Mark] = []
    private var holdSilence = false
    private var ioGraceUntil = Date.distantPast

    private var arming = RouteArming()
    private(set) var stalled = false
    private var sleeping = false
    private var lastBeat: UInt64 = 0
    private var lastBeatAt = Date()
    private var tcc = "unknown"
    private var zeroSince: Date?
    private var lastLive: UInt64 = 0
    private var clipped = false
    private var recentPeak: Double = 0
    private var peakWindow: [Double] = []
    private var lastSlotPoll = Date()

    private var server: IPCServer?
    private var profileWatcher: DirectoryWatcher?
    private var configWatcher: DirectoryWatcher?
    private var tickTimer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []

    /// Called on `queue` after user-visible changes; the menubar hops to main.
    var onChange: (() -> Void)?
    var smAppServiceStatus: () -> String = { "notFound" }
    var launchAtLoginChanged: ((Bool) -> Void)?

    init(options: DaemonOptions) {
        self.options = options
        paths = EarqPaths(supportDir: options.supportDir)
        guard let e = earq_engine_create(48000, Self.maxFrames) else { fatalError("earq_engine_create failed") }
        engine = e
        if options.simulate {
            backend = SimulatedBackend(engine: e, maxFrames: Self.maxFrames)
        } else if #available(macOS 14.4, *) {
            backend = CoreAudioBackend(engine: e, maxFrames: Self.maxFrames)
        } else {
            fatalError("earqd requires macOS 14.4 or later for Core Audio process taps")
        }
    }

    private var store: ProfileStore { ProfileStore(dir: paths.profilesDir(config)) }

    // MARK: lifecycle

    private var ownerLock: Int32 = -1

    /// Exclusive ownership of the support dir (config writer, socket, audio) for this process's
    /// lifetime. Taken before any config/backend initialization; it also serializes stale-socket
    /// cleanup, so a concurrent launch can never unlink a live owner's socket.
    private func acquireOwnership() throws {
        let path = paths.supportDir.appendingPathComponent("earqd.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw EarqError("lock_failed", "cannot open \(path): \(String(cString: strerror(errno)))")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw EarqError("already_running", "another earqd owns \(paths.supportDir.path)")
        }
        let pid = "\(getpid())\n"
        ftruncate(fd, 0); _ = pid.withCString { write(fd, $0, strlen($0)) }
        ownerLock = fd  // released by the kernel when the process exits
    }

    func start() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.supportDir, withIntermediateDirectories: true)
        try acquireOwnership()
        try queue.sync {
            loadConfigFromDisk()
            if !fm.fileExists(atPath: paths.configURL.path) && configError == nil {
                let d = try encodeConfig(config)
                try AtomicFile.write(d, to: paths.configURL); lastWrittenConfig = d
            }
            try? fm.createDirectory(at: store.dir, withIntermediateDirectories: true)
            backend.delegate = self
            backend.start(queue: queue)
            reloadSlots(force: true)
            applyEngineState(fade: 0)
            reconcile()
        }
        let srv = IPCServer(path: paths.socketURL.path) { [unowned self] in self.handle($0) }
        do { try srv.start() } catch {
            queue.sync { backend.shutdown() }
            throw error
        }
        server = srv
        startWatchers()
        startTick()
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(
            nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.sync { self?.handleSleep() }
            })
        observers.append(
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { self?.handleWake(delay: 1.0) }
            })
        log(
            "info",
            "earqd \(Self.version) listening on \(paths.socketURL.path) (\(options.simulate ? "simulated" : "Core Audio"), \(options.headless ? "headless" : "menubar"))"
        )
    }

    /// Detach completely (tap and aggregate released) and stop serving.
    func shutdown() {
        tickTimer?.cancel(); tickTimer = nil
        profileWatcher?.stop(); configWatcher?.stop()
        server?.stop(); server = nil
        queue.sync {
            earq_tone_stop(engine)
            backend.shutdown()
        }
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        observers.removeAll()
    }

    private func startWatchers() {
        profileWatcher?.stop()
        let pw = DirectoryWatcher(path: queue.sync { store.dir.path }) { [weak self] in
            self?.queue.async { self?.profilesChanged() }
        }
        profileWatcher = pw; pw.start()
        if configWatcher == nil {
            let cw = DirectoryWatcher(path: paths.supportDir.path) { [weak self] in
                self?.queue.async { self?.configFileChanged() }
            }
            configWatcher = cw; cw.start()
        }
    }

    private func startTick() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + options.tickInterval, repeating: options.tickInterval)
        t.setEventHandler { [weak self] in self?.tick() }
        tickTimer = t; t.resume()
    }

    func log(_ level: String, _ msg: String) {
        let order = ["debug": 0, "info": 1, "warn": 2, "warning": 2, "error": 3]
        logLock.lock(); let current = logLevel; logLock.unlock()
        guard (order[level] ?? 1) >= (order[current] ?? 1) else { return }
        FileHandle.standardError.write(Data("earqd [\(level)] \(msg)\n".utf8))
    }

    private func notify() { onChange?() }

    // MARK: config

    private func encodeConfig(_ c: Config) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var d = try e.encode(c); d.append(0x0A)
        return d
    }

    private func loadConfigFromDisk() {
        guard let data = try? Data(contentsOf: paths.configURL) else { return }
        do {
            let c = try JSONDecoder().decode(Config.self, from: data)
            try Self.validate(c)
            config = c; configError = nil; lastWrittenConfig = data
            configStamp = configFileStamp()
        } catch {
            configStamp = configFileStamp()
            configError = Self.describe(error)
            log("error", "config.json invalid, keeping last good config: \(configError!)")
        }
    }

    private var configStamp: [String]?

    /// (inode, size, mtime) of config.json; in-place edits keep the directory vnode untouched.
    private func configFileStamp() -> [String]? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: paths.configURL.path) else { return nil }
        return [
            "\(a[.systemFileNumber] ?? "")", "\(a[.size] ?? "")",
            "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)",
        ]
    }

    private func configFileChanged() {
        configStamp = configFileStamp()
        guard let data = try? Data(contentsOf: paths.configURL) else {
            // removed: the running (last good) config stays; the next change rewrites the file
            if configError != nil {
                configError = nil
                log("info", "config.json removed; keeping the running config, writes allowed again")
                notify()
            }
            return
        }
        if data == lastWrittenConfig {
            // exact revert to the last good bytes clears a pending error
            if configError != nil { configError = nil; log("info", "config.json restored"); notify() }
            return
        }
        do {
            let c = try JSONDecoder().decode(Config.self, from: data)
            try Self.validate(c)
            configError = nil; lastWrittenConfig = data
            log("info", "config.json changed on disk; applying")
            adopt(c)
        } catch {
            configError = Self.describe(error)
            log("error", "config.json invalid, keeping last good config: \(configError!)")
            notify()
        }
    }

    static func describe(_ e: Error) -> String {
        if let e = e as? EarqError { return e.message }
        if let e = e as? DecodingError {
            switch e {
            case .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c), .dataCorrupted(let c):
                let path = c.codingPath.map(\.stringValue).joined(separator: ".")
                return path.isEmpty ? c.debugDescription : "\(path): \(c.debugDescription)"
            @unknown default: return "\(e)"
            }
        }
        return "\(e)"
    }

    static let signals = ["pink-third", "pink-sixth", "pink-oct", "sine", "warble", "pink"]

    static func validate(_ c: Config) throws {
        func bad(_ k: String, _ m: String) -> EarqError { EarqError("invalid_value", "\(k): \(m)") }
        guard c.switch.crossfadeMs.isFinite, (0...10000).contains(c.switch.crossfadeMs) else {
            throw bad("switch.crossfade_ms", "must be 0…10000")
        }
        guard signals.contains(c.sweep.signal) else {
            throw bad("sweep.signal", "must be one of \(signals.joined(separator: "|"))")
        }
        guard c.sweep.octavesPerSecond.isFinite, c.sweep.octavesPerSecond > 0, c.sweep.octavesPerSecond <= 20 else {
            throw bad("sweep.octaves_per_second", "must be in (0, 20]")
        }
        guard c.sweep.reactionMs.isFinite, (0...10000).contains(c.sweep.reactionMs) else {
            throw bad("sweep.reaction_ms", "must be 0…10000")
        }
        guard c.sweep.auditionWidthOctaves.isFinite, (0...8).contains(c.sweep.auditionWidthOctaves) else {
            throw bad("sweep.audition_width_octaves", "must be 0…8")
        }
        guard c.sweep.levelDbfs.isFinite, c.sweep.levelDbfs <= 0, c.sweep.levelDbfs >= -120 else {
            throw bad("sweep.level_dbfs", "must be in [-120, 0] (the -20 dBFS post-DSP ceiling still applies)")
        }
        for (k, v) in [("sweep.stop_hotkey", c.sweep.stopHotkey)] {
            guard HotKeySpec(v) != nil else { throw bad(k, "unparseable hotkey \(v) (expected e.g. escape or ctrl+x)") }
        }
        guard ["debug", "info", "warn", "warning", "error"].contains(c.log.level) else {
            throw bad("log.level", "must be debug|info|warn|error")
        }
        guard !c.input.source.isEmpty else { throw bad("input.source", "must be a bundle ID or system") }
        if let h = c.headphone, !ProfileStore.validSegment(h) { throw bad("headphone", "invalid headphone name \(h)") }
        for (h, s) in c.headphones {
            guard ProfileStore.validSegment(h) else { throw bad("headphones.\(h)", "invalid headphone name") }
            for (k, v) in [("a", s.a), ("b", s.b)] {
                if let v, !ProfileStore.validName(v) { throw bad("headphones.\(h).\(k)", "invalid profile name \(v)") }
            }
        }
        for (k, v) in [("slots.a", c.slots.a), ("slots.b", c.slots.b)] {
            if let v, !ProfileStore.validName(v) { throw bad(k, "invalid profile name \(v)") }
        }
        if let d = c.output.device, d.isEmpty { throw bad("output.device", "must be a device UID") }
        guard !c.profiles.dir.isEmpty else { throw bad("profiles.dir", "must not be empty") }
    }

    /// Leaf keys of the config tree, with a sample of their JSON type.
    static let configKeys: [String: JSONValue] = {
        var full = Config()
        full.headphone = "x"
        full.slots = .init(a: "x", b: "x"); full.output.device = "x"; full.autoeq.formFactor = "x"
        var out: [String: JSONValue] = [:]
        func walk(_ v: JSONValue, _ prefix: String) {
            if case .object(let o) = v {
                for (k, x) in o { walk(x, prefix.isEmpty ? k : "\(prefix).\(k)") }
            } else {
                out[prefix] = v
            }
        }
        walk(jsonValue(full), "")
        return out
    }()
    static let nullableKeys: Set<String> = ["headphone", "slots.a", "slots.b", "output.device", "autoeq.form_factor"]

    private func configValue(_ key: String) -> JSONValue {
        var v = jsonValue(config)
        for part in key.split(separator: ".") {
            guard case .object(let o) = v, let n = o[String(part)] else { return .null }
            v = n
        }
        return v
    }

    private static func coerce(_ v: JSONValue, like sample: JSONValue) -> JSONValue {
        switch (sample, v) {
        case (.string, .number(let d)): return .string(d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d))
        case (.string, .bool(let b)): return .string(b ? "true" : "false")
        case (.number, .string(let s)): return Double(s).map { .number($0) } ?? v
        case (.bool, .string): return bool(v).map { .bool($0) } ?? v
        case (.array, .string(let s)):
            return .array(s.split(separator: ",").map { .string($0.trimmingCharacters(in: .whitespaces)) })
        default: return v
        }
    }

    private func setting(_ key: String, to raw: JSONValue) throws -> Config {
        guard let sample = Self.configKeys[key] else {
            throw EarqError(
                "unknown_key",
                "unknown config key \(key); known: \(Self.configKeys.keys.sorted().joined(separator: ", "))")
        }
        let value = Self.coerce(raw, like: sample)
        if value == .null && !Self.nullableKeys.contains(key) {
            throw EarqError("invalid_value", "\(key) cannot be null")
        }
        guard case .object(var tree) = jsonValue(config) else { throw EarqError("internal", "config encode failed") }
        func put(_ t: inout [String: JSONValue], _ parts: ArraySlice<Substring>) {
            let k = String(parts.first!)
            if parts.count == 1 {
                if value == .null { t[k] = nil } else { t[k] = value }
                return
            }
            var sub: [String: JSONValue] = [:]
            if case .object(let o)? = t[k] { sub = o }
            put(&sub, parts.dropFirst())
            t[k] = .object(sub)
        }
        put(&tree, ArraySlice(key.split(separator: ".")))
        do {
            let c = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(JSONValue.object(tree)))
            try Self.validate(c)
            return c
        } catch let e as EarqError { throw e } catch {
            throw EarqError("invalid_value", "\(key): \(Self.describe(error))")
        }
    }

    /// Single writer: validate, atomic write-then-rename, then apply at runtime.
    private func commit(_ new: Config) throws {
        if let e = configError {
            throw EarqError(
                "config_invalid", "config.json on disk is invalid (\(e)); fix or remove it before changing settings")
        }
        try Self.validate(new)
        let data = try encodeConfig(new)
        try AtomicFile.write(data, to: paths.configURL)
        lastWrittenConfig = data
        configStamp = configFileStamp()
        adopt(new)
    }

    private func adopt(_ new: Config) {
        let old = config
        config = new
        if old.output.device != new.output.device || old.input.source != new.input.source || old.state != new.state {
            stalled = false
        }
        let dirChanged = paths.profilesDir(old) != paths.profilesDir(new)
        if dirChanged { DispatchQueue.global().async { [weak self] in self?.startWatchers() } }
        reloadSlots(force: dirChanged || old.headroom != new.headroom)
        if old.state != new.state || old.switch != new.switch { applyEngineState() }
        reconcile()
        if old.launchAtLogin != new.launchAtLogin { launchAtLoginChanged?(new.launchAtLogin) }
        notify()
    }

    // MARK: profiles / chains

    private func profilesChanged() {
        reloadSlots(force: false)
        notify()
    }

    private func slotName(_ i: Int) -> String? { i == 0 ? config.slots.a : config.slots.b }
    private static func letter(_ i: Int) -> String { i == 0 ? "a" : "b" }

    private func mtime(_ name: String) -> Date? {
        let u = store.dir.appendingPathComponent("\(name).json")
        return (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date
    }

    private func reloadSlots(force: Bool) {
        for i in 0..<2 { loadSlot(i, force: force) }
    }

    private func loadSlot(_ i: Int, force: Bool) {
        guard let name = slotName(i) else {
            if slots[i].chainLoaded { earq_engine_publish(engine, UInt32(i), nil) }
            slots[i] = Slot()
            return
        }
        let mt = mtime(name)
        do {
            let p = try store.load(name)
            if !force, slots[i].name == name, slots[i].profile?.rev == p.rev, slots[i].chainLoaded {
                slots[i].error = nil; slots[i].mtime = mt
                return
            }
            let chain = try makeChain(p)
            guard earq_engine_publish(engine, UInt32(i), chain) == EARQ_OK else {
                earq_chain_destroy(chain)
                throw EarqError("engine_error", "earq_engine_publish rejected the chain")
            }
            if slots[i].profile?.rev != p.rev || slots[i].name != name {
                log("info", "slot \(Self.letter(i)): \(name) rev \(p.rev) active")
            }
            slots[i] = Slot(name: name, profile: p, error: nil, mtime: mt, chainLoaded: true)
        } catch {
            let msg = Self.describe(error)
            if slots[i].name == name && slots[i].chainLoaded {
                // keep the last good chain, flag the status line
                slots[i].error = "\(msg) (keeping last good rev \(slots[i].profile?.rev ?? "?"))"
            } else {
                if slots[i].chainLoaded { earq_engine_publish(engine, UInt32(i), nil) }
                slots[i] = Slot(name: name, profile: nil, error: msg, mtime: nil, chainLoaded: false)
            }
            slots[i].mtime = mt
            log("warn", "slot \(Self.letter(i)) profile \(name): \(msg)")
        }
    }

    static func cBand(_ type: BandType, _ ch: BandChannel, fc: Double, gain: Double, q: Double, enabled: Bool = true)
        -> earq_band
    {
        let t: earq_band_type =
            type == .peak ? EARQ_BAND_PEAK : type == .lowshelf ? EARQ_BAND_LOWSHELF : EARQ_BAND_HIGHSHELF
        let c: earq_channel = ch == .both ? EARQ_CH_BOTH : ch == .left ? EARQ_CH_LEFT : EARQ_CH_RIGHT
        return earq_band(type: t, channel: c, fc_hz: fc, gain_db: gain, q: q, enabled: enabled)
    }

    func chainDesc(_ p: Profile) throws -> earq_chain_desc {
        guard p.bands.count <= Int(EARQ_MAX_BANDS) else {
            throw EarqError("profile_invalid", "\(p.name): too many bands")
        }
        var d = earq_chain_desc()
        d.preamp_db =
            config.headroom.mode == .auto ? EQMath.steadyStatePreamp(bands: p.bands, tilt: p.tilt) : p.preampDb
        d.tilt_db = p.tilt.db
        d.tilt_exclude_mid = p.tilt.excludeMid
        d.band_count = UInt32(p.bands.count)
        withUnsafeMutableBytes(of: &d.bands) { raw in
            let b = raw.bindMemory(to: earq_band.self)
            for (i, x) in p.bands.enumerated() {
                b[i] = Self.cBand(x.type, x.channel, fc: x.fcHz, gain: x.gainDb, q: x.q, enabled: x.enabled)
            }
        }
        return d
    }

    private func makeChain(_ p: Profile) throws -> OpaquePointer {
        var d = try chainDesc(p)
        guard earq_chain_validate(&d, engineRate) == EARQ_OK else {
            throw EarqError(
                "profile_invalid",
                "\(p.name) is not valid at \(fmt(engineRate)) Hz (band above Nyquist, Q or gain out of range, or >64 bands per channel)"
            )
        }
        guard let c = earq_chain_create(&d, engineRate) else {
            throw EarqError("engine_error", "earq_chain_create failed")
        }
        return c
    }

    private static func engineIndex(_ s: EarqState) -> UInt32 { s == .a ? 0 : s == .b ? 1 : 2 }

    private func applyEngineState(fade: Double? = nil) {
        earq_engine_set_state(engine, Self.engineIndex(config.state), fade ?? config.switch.crossfadeMs)
    }

    // MARK: audio reconciliation (desired → effective)

    private func reconcile() {
        let wantOutput = sleeping ? nil : config.output.device
        let wantTap = (!sleeping && !stalled && config.state != .detached) ? config.input.source : nil
        backend.configure(outputUID: wantOutput, tapSource: wantTap)
        let s = backend.snapshot
        let route = s.outputPresent && s.aggregateReady ? config.output.device : nil
        let before = arming.currentRoute
        if arming.update(route: route) {
            abortTone("route_change")
            log("info", "output route \(before ?? "none") → \(route ?? "none"); tones disarmed")
        }
        if s.aggregateReady, s.sampleRate > 0, s.sampleRate != engineRate {
            backend.setIO(false)
            applyRate(s.sampleRate)
        }
        updateIO()
    }

    /// Coefficients follow the aggregate IOProc's nominal rate; IO is quiesced by the caller.
    private func applyRate(_ r: Double) {
        abortTone("format_change")
        for i in 0..<2 where slots[i].chainLoaded {
            earq_engine_publish(engine, UInt32(i), nil); slots[i].chainLoaded = false
        }
        _ = earq_engine_reclaim(engine)
        if earq_engine_set_sample_rate(engine, r) == EARQ_OK {
            log("info", "sample rate \(fmt(engineRate)) → \(fmt(r)) Hz; coefficients recomputed")
            engineRate = r; rateError = nil
        } else {
            rateError = "engine rejected sample rate \(fmt(r)) Hz"
        }
        reloadSlots(force: true)
        applyEngineState(fade: 0)
    }

    private var toneBusy: Bool { tone != nil && tone?.outcome == nil }

    /// Idle-sleep gating: IO runs only while the source plays or a tone/hold is active.
    private func updateIO() {
        let s = backend.snapshot
        let want =
            s.aggregateReady && s.formatError == nil
            && ((s.tapAttached && s.sourceRunningOutput) || toneBusy || holdSilence || Date() < ioGraceUntil)
        if want != s.ioRunning {
            backend.setIO(want)
            if backend.snapshot.ioRunning {
                lastBeat = ioStats(backend.io).heartbeat; lastBeatAt = Date()
            }
            log("debug", "IO \(backend.snapshot.ioRunning ? "started" : "stopped")")
            notify()
        }
    }

    func backendDevicesChanged() { reconcile(); notify() }
    func backendProcessesChanged() { reconcile(); notify() }
    func backendFormatChanged() {
        backend.revalidateFormat()  // quiesced: IO stopped, maps rebuilt
        let s = backend.snapshot
        if s.aggregateReady, s.sampleRate > 0, s.sampleRate != engineRate { applyRate(s.sampleRate) }
        reconcile()
        notify()
    }

    private func handleSleep() {
        log("info", "system sleeping: aborting tones, releasing audio")
        sleeping = true
        abortTone("sleep")
        arming.disarm()
        backend.setIO(false)
        reconcile()
        notify()
    }

    private func handleWake(delay: TimeInterval) {
        sleeping = false
        stalled = false
        let work = { [weak self] in
            guard let self, !self.sleeping else { return }
            self.log("info", "system woke: rebuilding aggregate and tap")
            self.reconcile(); self.notify()
        }
        if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: work) } else { work() }
    }

    private func handleStall() {
        log("error", "watchdog: IOProc heartbeat stalled for \(fmt(options.watchdogTimeout)) s; detaching tap")
        stalled = true
        abortTone("stall")
        backend.setIO(false)
        reconcile()
        notify()
    }

    private func tick() {
        let now = Date()
        let s = backend.snapshot
        if let t = tone, t.outcome == nil {
            if !earq_tone_active(engine) {
                finish("completed")
            } else if !s.ioRunning && now.timeIntervalSince(t.started) > 2 {
                abortTone("io_unavailable")
            }
        }
        // watchdog (atomic counters published by the C11 IOProc)
        let stats = ioStats(backend.io)
        if s.ioRunning {
            let hb = stats.heartbeat
            if hb != lastBeat {
                lastBeat = hb; lastBeatAt = now
            } else if now.timeIntervalSince(lastBeatAt) > options.watchdogTimeout {
                handleStall()
            }
        }
        // TCC heuristic: only zeros while the source reports IsRunningOutput == 1
        if s.ioRunning && s.tapAttached && s.sourceRunningOutput {
            let live = stats.live_input_cycles
            if live != lastLive {
                lastLive = live; zeroSince = nil
                if tcc != "granted" { tcc = "granted"; notify() }
            } else {
                zeroSince = zeroSince ?? now
                if now.timeIntervalSince(zeroSince!) > options.tccZeroWindow, tcc != "denied" {
                    tcc = "denied"
                    log(
                        "error",
                        "tap delivers only zeros while the source plays: System Audio Recording permission likely denied"
                    )
                    notify()
                }
            }
        } else {
            zeroSince = nil
        }
        // post-DSP peak monitor
        let pk = earq_engine_read_peak(engine)
        peakWindow.append(pk)
        if peakWindow.count > Int(1 / options.tickInterval) { peakWindow.removeFirst() }
        recentPeak = peakWindow.max() ?? 0
        if pk > 1, !clipped { log("warn", "post-DSP peak above 0 dBFS (\(fmt(20 * log10(pk))) dBFS)") }
        if earq_engine_clipped(engine) || pk > 1 {
            if !clipped { clipped = true; notify() }
        }
        _ = earq_engine_reclaim(engine)
        // in-place edits do not touch the directory vnode: poll slot and config stamps too
        if now.timeIntervalSince(lastSlotPoll) > 1 {
            lastSlotPoll = now
            if configError != nil || configFileStamp() != configStamp { configFileChanged() }
            for i in 0..<2 {
                if let n = slotName(i), mtime(n) != slots[i].mtime { loadSlot(i, force: false); notify() }
            }
        }
        updateIO()
    }

    // MARK: tones

    private func requireArmed() throws {
        guard arming.currentRoute != nil else {
            throw EarqError("no_output", "no output route: output.device is not set or not connected")
        }
        guard arming.isArmed else {
            throw EarqError(
                "not_armed",
                "tones are not armed for output \(arming.currentRoute!); arm the route locally from the earq menubar (Allow Test Tones)"
            )
        }
    }

    private func newRunID() -> (UInt64, String) {
        nextRun += 1
        return (nextRun, "run-\(nextRun)")
    }

    private func begin(_ r: ToneRun) {
        if toneBusy { finishCurrent("replaced") }
        tone = r
        holdSilence = r.hold
        log(
            "info",
            "tone \(r.runId): \(r.kind) \(fmt(r.fromHz))–\(fmt(r.toHz)) Hz \(r.signal) \(r.channel) at \(fmt(r.levelDbfs)) dBFS"
        )
        updateIO()
        notify()
    }

    private func finishCurrent(_ outcome: String) {
        guard var t = tone, t.outcome == nil else { return }
        t.outcome = outcome; tone = t
        if let spec = t.trial, outcome == "completed" || outcome == "stopped" {
            recordTrial(t, spec, stopped: outcome == "stopped")
        }
        outcomes[t.runId] = outcome
        if outcomes.count > 256, let k = outcomes.keys.min(by: { $0.count == $1.count ? $0 < $1 : $0.count < $1.count })
        {
            outcomes[k] = nil
        }
        ioGraceUntil = Date().addingTimeInterval(0.2)  // let the 50 ms fade-out render
    }

    /// Grades a training sweep against its hidden fault and appends it to listener.json.
    private func recordTrial(_ t: ToneRun, _ spec: TrialSpec, stopped: Bool) {
        let stop = stopped ? marks.last(where: { $0.runId == t.runId && $0.kind == .stop })?.rawHz : nil
        let fc = spec.band.map(\.fc_hz)
        let g = Trial.grade(
            kind: spec.kind, fcHz: fc, fromHz: t.fromHz, ops: t.ops, stopHz: stop, signal: t.signal,
            q: spec.band?.q ?? 0)
        let trial = Trial(
            runId: t.runId, date: ISO8601DateFormatter().string(from: Date()), headphone: spec.headphone,
            profile: spec.profile, signal: t.signal, pulse: spec.pulse, ops: t.ops, kind: spec.kind,
            gainDb: spec.band?.gain_db ?? 0, q: spec.band?.q ?? 0, fcHz: fc, fromHz: t.fromHz, toHz: t.toHz,
            detected: g.detected, stopHz: stop, reactionMs: g.reactionMs, mode: "hunt", outcome: g.outcome)
        do { try ListenerStore(url: paths.listenerURL).update { $0.trials.append(trial) } } catch {
            log("warn", "could not record training trial \(t.runId): \(error)")
        }
        log("info", "training \(t.runId): \(spec.kind) \(g.detected ? "stopped" : "not stopped")")
    }

    private func finish(_ outcome: String) {
        finishCurrent(outcome)
        if outcome != "completed" { holdSilence = false }
        notify()
    }

    private func abortTone(_ reason: String) {
        guard toneBusy || holdSilence else { return }
        earq_tone_stop(engine)
        if toneBusy { log("warn", "tone \(tone!.runId) aborted: \(reason)") }
        finishCurrent("aborted: \(reason)")
        holdSilence = false
        notify()
    }

    private static func signal(_ s: String) -> earq_signal? {
        switch s {
        case "sine": return EARQ_SIG_SINE
        case "pink-third": return EARQ_SIG_PINK_THIRD
        case "pink-oct": return EARQ_SIG_PINK_OCT
        case "pink": return EARQ_SIG_PINK
        case "warble": return EARQ_SIG_WARBLE
        case "pink-sixth": return EARQ_SIG_PINK_SIXTH
        default: return nil
        }
    }
    private static func edgeRatio(_ s: String) -> Double {
        switch s {
        case "pink-third": return pow(2, 1.0 / 6)
        case "pink-sixth": return pow(2, 1.0 / 12)
        case "pink-oct": return 2.0.squareRoot()
        case "warble": return 1.05
        default: return 1
        }
    }

    private func toneBase(_ p: [String: JSONValue]) throws -> earq_tone_base {
        switch str(p["on"]) {
        case nil: return EARQ_TONE_BASE_CURRENT
        case "off": return EARQ_TONE_BASE_OFF
        case "a", "b":
            let i = str(p["on"]) == "a" ? 0 : 1
            guard slots[i].chainLoaded else {
                throw EarqError("no_slot", "slot \(Self.letter(i)) has no loaded profile")
            }
            return i == 0 ? EARQ_TONE_BASE_A : EARQ_TONE_BASE_B
        case let x?: throw EarqError("usage", "on must be a|b|off, got \(x)")
        }
    }

    private func level(_ p: [String: JSONValue]) throws -> Double {
        let l = num(p["level_dbfs"]) ?? config.sweep.levelDbfs
        guard l.isFinite else { throw EarqError("usage", "level_dbfs must be finite") }
        return min(l, -20)  // compiled post-DSP ceiling is local-only
    }

    /// `--wait` must finish inside the CLI's socket timeout (330 s in EarqCore/CLI.swift) with
    /// margin, covering the full 300 s DSP sweep cap.
    static let maxWaitSeconds = 310.0

    private func checkWait(_ p: [String: JSONValue], duration: Double) throws {
        guard bool(p["wait"]) == true, duration > Self.maxWaitSeconds else { return }
        throw EarqError(
            "wait_too_long",
            "run would last \(fmt(duration)) s, longer than --wait supports (\(fmt(Self.maxWaitSeconds)) s); start it without --wait and poll earq tone status"
        )
    }

    private func startSweep(_ p: [String: JSONValue]) throws -> JSONValue {
        try requireArmed()
        guard let from = num(p["from_hz"]), let to = num(p["to_hz"]), from.isFinite, to.isFinite, from > 0, to > 0
        else {
            throw EarqError("usage", "tone.sweep requires positive from_hz and to_hz")
        }
        let sigName = str(p["signal"]) ?? config.sweep.signal
        guard let sig = Self.signal(sigName) else {
            throw EarqError("usage", "signal must be \(Self.signals.joined(separator: "|"))")
        }
        let chName = str(p["channel"]) ?? "both"
        let ch: earq_channel
        switch chName {
        case "both": ch = EARQ_CH_BOTH
        case "left": ch = EARQ_CH_LEFT
        case "right": ch = EARQ_CH_RIGHT
        default: throw EarqError("usage", "channel must be both|left|right")
        }
        let lvl = try level(p)
        let hold = bool(p["hold_silence"]) ?? false
        let base = try toneBase(p)
        let ops = num(p["octaves_per_second"]) ?? config.sweep.octavesPerSecond
        guard ops.isFinite, ops > 0, ops <= 20 else {
            throw EarqError("usage", "octaves_per_second must be in (0, 20]")
        }
        let pulse = bool(p["pulse"]) ?? config.sweep.pulse
        var inject: earq_band?
        if case .object? = p["inject"] {
            guard let b = try parseBand(p["inject"], defaultFc: nil, inherit: nil) else {
                throw EarqError("usage", "inject must be a band")
            }
            guard b.fc_hz > min(from, to), b.fc_hz < max(from, to) else {
                throw EarqError("usage", "inject.fc_hz must lie inside the sweep range")
            }
            inject = b
        }
        var trial: TrialSpec?
        if case .object(let tr)? = p["trial"] {
            let kind = str(tr["kind"]) ?? (inject == nil ? "none" : (inject!.gain_db < 0 ? "dip" : "peak"))
            guard ["peak", "dip", "none"].contains(kind), (kind == "none") == (inject == nil) else {
                throw EarqError("usage", "trial.kind must match inject (peak/dip need inject, none must not have it)")
            }
            guard from < to else { throw EarqError("usage", "training sweeps must go upward (from_hz < to_hz)") }
            trial = TrialSpec(
                kind: kind, band: inject, headphone: str(tr["headphone"]), profile: str(tr["profile"]), pulse: pulse)
        }
        let loops = num(p["loops"]).map { Int($0) } ?? 1
        guard (1...8).contains(loops) else { throw EarqError("usage", "loops must be 1…8") }
        let once = from == to ? 2.5 : abs(log2(to / from)) / ops
        let dur = once * Double(loops) + Double(loops - 1)
        guard dur <= 300 else {
            throw EarqError(
                "invalid_tone",
                "sweep would last \(fmt(dur)) s (max 300 s); narrow the range, use fewer loops or raise sweep.octaves_per_second"
            )
        }
        guard max(from, to) * Self.edgeRatio(sigName) < engineRate / 2 else {
            throw EarqError(
                "invalid_tone",
                "\(sigName) band edge above \(fmt(max(from, to))) Hz reaches Nyquist at \(fmt(engineRate)) Hz")
        }
        try checkWait(p, duration: dur)
        var sp = earq_sweep_params(
            signal: sig, channel: ch, from_hz: from, to_hz: to, octaves_per_second: ops,
            level_dbfs: lvl, hold_silence: hold, base: base, pulsed: pulse,
            loops: UInt32(loops), has_inject: inject != nil, inject: inject ?? earq_band())
        let (id, runId) = newRunID()
        let st = earq_tone_start_sweep(engine, &sp, id)
        guard st == EARQ_OK else {
            throw EarqError("invalid_tone", "earq_dsp rejected the sweep (status \(st.rawValue))")
        }
        begin(
            ToneRun(
                id: id, runId: runId, kind: "sweep", signal: sigName, channel: chName, fromHz: from, toHz: to,
                ops: ops, reactionMs: config.sweep.reactionMs, levelDbfs: lvl, hold: hold, started: Date(),
                durationS: dur, outcome: nil, trial: trial))
        return .object([
            "run_id": .string(runId), "status": .string("running"), "kind": .string("sweep"),
            "from_hz": .number(from), "to_hz": .number(to), "signal": .string(sigName),
            "channel": .string(chName), "level_dbfs": .number(lvl), "duration_s": .number(dur),
            "loops": .number(Double(loops)), "pulse": .bool(pulse), "octaves_per_second": .number(ops),
            "training": .bool(trial != nil),
            "hold_silence": .bool(hold), "route": opt(arming.currentRoute),
        ])
    }

    private func parseBand(_ v: JSONValue?, defaultFc: Double?, inherit: earq_band?) throws -> earq_band? {
        guard let v else { return nil }
        guard case .object(let o) = v else { throw EarqError("usage", "band must be a JSON object") }
        let type: BandType
        if let t = str(o["type"]) {
            guard let bt = BandType(rawValue: t) else {
                throw EarqError("usage", "band type must be peak|lowshelf|highshelf")
            }
            type = bt
        } else if let i = inherit {
            type = i.type == EARQ_BAND_LOWSHELF ? .lowshelf : i.type == EARQ_BAND_HIGHSHELF ? .highshelf : .peak
        } else {
            type = .peak
        }
        let channel: BandChannel
        if let c = str(o["channel"]) {
            guard let bc = BandChannel(rawValue: c) else {
                throw EarqError("usage", "band channel must be both|left|right")
            }
            channel = bc
        } else if let i = inherit {
            channel = i.channel == EARQ_CH_LEFT ? .left : i.channel == EARQ_CH_RIGHT ? .right : .both
        } else {
            channel = .both
        }
        guard let fc = num(o["fc_hz"]) ?? inherit?.fc_hz ?? defaultFc else {
            throw EarqError("usage", "band needs fc_hz (or --at)")
        }
        let gain = num(o["gain_db"]) ?? inherit?.gain_db ?? -3
        let q = num(o["q"]) ?? inherit?.q ?? 4
        guard fc.isFinite, fc > 0, fc < engineRate / 2 else {
            throw EarqError("invalid_tone", "band fc_hz must be in (0, Nyquist)")
        }
        guard gain.isFinite, abs(gain) <= 60 else { throw EarqError("invalid_tone", "band gain_db must be within ±60") }
        guard q.isFinite, q >= 0.01, q <= 50 else { throw EarqError("invalid_tone", "band q must be in [0.01, 50]") }
        return Self.cBand(type, channel, fc: fc, gain: gain, q: q, enabled: bool(o["enabled"]) ?? true)
    }

    private func startAudition(_ p: [String: JSONValue]) throws -> JSONValue {
        try requireArmed()
        let at = num(p["at_hz"])
        if let at { guard at.isFinite, at > 0 else { throw EarqError("usage", "at_hz must be positive") } }
        let a = try parseBand(p["band"], defaultFc: at, inherit: nil)
        let b = try parseBand(p["vs"], defaultFc: at, inherit: a)
        if b != nil && a == nil { throw EarqError("usage", "vs requires band") }
        guard let center = at ?? a?.fc_hz else { throw EarqError("usage", "tone.audition needs at_hz and/or band") }
        let sigName = str(p["signal"]) ?? (config.sweep.signal == "pink" ? "pink-third" : config.sweep.signal)
        guard let audSig = Self.signal(sigName), sigName != "pink" else {
            throw EarqError(
                "usage", "audition signal must be \(Self.signals.filter { $0 != "pink" }.joined(separator: "|"))")
        }
        let chName = str(p["channel"]) ?? "both"
        let ch: earq_audition_channel
        switch chName {
        case "both": ch = EARQ_AUD_CH_BOTH
        case "left": ch = EARQ_AUD_CH_LEFT
        case "right": ch = EARQ_AUD_CH_RIGHT
        case "alt-lr": ch = EARQ_AUD_CH_ALT_LR
        default: throw EarqError("usage", "channel must be both|left|right|alt-lr")
        }
        let orderName = str(p["order"]) ?? "ab"
        let order: earq_audition_order
        switch orderName {
        case "ab": order = EARQ_ORDER_AB
        case "ba": order = EARQ_ORDER_BA
        case "abab": order = EARQ_ORDER_ABAB
        default: throw EarqError("usage", "order must be ab|ba|abab")
        }
        let width = num(p["width_octaves"]) ?? config.sweep.auditionWidthOctaves
        guard width.isFinite, width >= 0, width <= 8 else { throw EarqError("usage", "width_octaves must be 0…8") }
        let ratio = pow(2, width / 2)
        guard center * ratio * Self.edgeRatio(sigName) < engineRate / 2 else {
            throw EarqError(
                "invalid_tone",
                "audition around \(fmt(center)) Hz (±\(fmt(width / 2)) oct) reaches Nyquist at \(fmt(engineRate)) Hz")
        }
        let lvl = try level(p)
        let hold = bool(p["hold_silence"]) ?? false
        let alt = chName == "alt-lr"
        let comparisons = a == nil ? 1 : orderName == "abab" ? 4 : 2
        let segs = Double(comparisons * (alt ? 2 : 1))
        let burst = num(p["burst_seconds"]) ?? 0
        guard burst == 0 || (burst >= 0.5 && burst <= 6) else {
            throw EarqError("usage", "burst_seconds must be 0.5…6")
        }
        let dur = segs * (burst > 0 ? burst : alt ? 1.5 : 2.5) + (segs - 1) * (alt ? 0.3 : 0.4)
        try checkWait(p, duration: dur)
        var ap = earq_audition_params()
        ap.at_hz = center
        if let a { ap.has_band_a = true; ap.band_a = a }
        if let b { ap.has_band_b = true; ap.band_b = b }
        ap.order = order; ap.channel = ch
        ap.signal = audSig
        ap.pulsed = bool(p["pulse"]) ?? config.sweep.pulse
        ap.burst_seconds = burst
        ap.width_octaves = width; ap.level_dbfs = lvl; ap.hold_silence = hold
        ap.base = try toneBase(p)
        let (id, runId) = newRunID()
        let st = earq_tone_start_audition(engine, &ap, id)
        guard st == EARQ_OK else {
            throw EarqError("invalid_tone", "earq_dsp rejected the audition (status \(st.rawValue))")
        }
        begin(
            ToneRun(
                id: id, runId: runId, kind: "audition", signal: sigName, channel: chName,
                fromHz: center / ratio, toHz: center * ratio, ops: 0, reactionMs: 0, levelDbfs: lvl,
                hold: hold, started: Date(), durationS: dur, outcome: nil))
        return .object([
            "run_id": .string(runId), "status": .string("running"), "kind": .string("audition"),
            "at_hz": .number(center), "order": .string(orderName), "signal": .string(sigName),
            "channel": .string(chName), "width_octaves": .number(width), "level_dbfs": .number(lvl),
            "duration_s": .number(dur), "hold_silence": .bool(hold), "has_band": .bool(a != nil),
            "has_vs": .bool(b != nil), "route": opt(arming.currentRoute),
        ])
    }

    /// Reaction-delay correction: the user hears a feature ~reaction_ms before they tap.
    static func adjustedHz(raw: Double, from: Double, to: Double, ops: Double, reactionMs: Double) -> Double {
        guard from != to else { return raw }
        let dir: Double = to > from ? 1 : -1
        let adj = raw * pow(2, -dir * ops * reactionMs / 1000)
        return min(max(adj, min(from, to)), max(from, to))
    }

    /// Records the reaction-adjusted position of a running sweep (called when the user stops it).
    @discardableResult
    private func recordStopPoint() -> Mark? {
        guard let t = tone, t.outcome == nil, t.kind == "sweep", t.signal != "pink", earq_tone_active(engine) else {
            return nil
        }
        var m = earq_mark()
        guard earq_tone_mark_at(engine, false, &m) == EARQ_OK else { return nil }
        let mk = Mark(
            runId: t.runId, kind: .stop, rawHz: m.raw_hz,
            adjustedHz: Self.adjustedHz(
                raw: m.raw_hz, from: t.fromHz, to: t.toHz, ops: t.ops, reactionMs: t.reactionMs),
            timestampMs: m.timestamp_ms)
        marks.append(mk)
        if marks.count > 1000 { marks.removeFirst(marks.count - 1000) }
        log("info", "stopped at \(fmt(mk.rawHz)) Hz (adjusted \(fmt(mk.adjustedHz)) Hz) on \(t.runId)")
        return mk
    }

    func stopTone() -> JSONValue {
        let point = recordStopPoint()
        earq_tone_stop(engine)
        let running = toneBusy
        let released = holdSilence
        let id = tone?.runId
        if running { finishCurrent("stopped") }
        holdSilence = false
        ioGraceUntil = Date().addingTimeInterval(0.2)
        notify()
        return .object([
            "stopped": .bool(running), "released_hold": .bool(released), "run_id": opt(id),
            "stopped_at": point.map { jsonValue($0) } ?? .null,
        ])
    }

    private func toneJSON() -> JSONValue {
        let running = toneBusy
        var o: [String: JSONValue] = [
            "status": .string(running ? "running" : arming.isArmed ? "idle" : "armed_required"),
            "run_id": opt(tone?.runId),
            "hold_silence": .bool(holdSilence),
            "stop_hotkey": .string(config.sweep.stopHotkey),
            "hotkey": .string(hotkeyState),
            "stops": .array(marks.map { jsonValue($0) }),
            "armed": .bool(arming.isArmed),
            "route": opt(arming.currentRoute),
            "route_generation": .number(Double(arming.generation)),
        ]
        let hz = running ? earq_tone_current_hz(engine) : 0
        o["current_hz"] = hz > 0 ? .number(hz) : .null
        if let t = tone {
            o["run"] = .object([
                "run_id": .string(t.runId), "kind": .string(t.kind), "signal": .string(t.signal),
                "channel": .string(t.channel), "from_hz": .number(t.fromHz), "to_hz": .number(t.toHz),
                "level_dbfs": .number(t.levelDbfs), "duration_s": .number(t.durationS),
                "elapsed_s": .number(Date().timeIntervalSince(t.started)), "outcome": .string(t.outcome ?? "running"),
            ])
        }
        return .object(o)
    }

    // MARK: arming (local only: menubar, or debug.arm under --simulate)

    /// Accepts a local confirmation for exactly the route instance that was displayed.
    func confirmArming(_ t: RouteArming.Token) throws {
        guard arming.arm(confirmed: t) else {
            notify()
            throw EarqError(
                "route_changed",
                "output changed while confirming (confirmed \(t.route) #\(t.generation), now \(arming.currentRoute ?? "none") #\(arming.generation)); not armed"
            )
        }
        log("info", "tones armed for \(t.route) (route #\(t.generation))")
        notify()
    }

    func disarmTones() {
        arming.disarm()
        abortTone("disarmed")
        notify()
    }

    // MARK: state

    func effective() -> (EarqState, String?) {
        let s = backend.snapshot
        if config.state == .detached { return (.detached, "detached (earq use a|b|off to attach)") }
        guard let uid = config.output.device else {
            return (.detached, "output.device is not set (earq config output.device <uid>)")
        }
        if sleeping { return (.detached, "system is asleep") }
        if !s.outputPresent { return (.detached, "output device \(uid) is not connected") }
        if stalled {
            return (.detached, "watchdog: audio IO stalled, tap released (earq use \(config.state.rawValue) to retry)")
        }
        if let e = s.aggregateError { return (.detached, e) }
        if let e = s.formatError ?? rateError { return (.detached, "format: \(e)") }
        if config.state == .a || config.state == .b {
            let i = config.state == .a ? 0 : 1
            if !slots[i].chainLoaded {
                return (
                    .off,
                    slotName(i) == nil
                        ? "slot \(Self.letter(i)) is empty" : "slot \(Self.letter(i)) has no loaded profile"
                )
            }
        }
        return (config.state, nil)
    }

    private func tapState(_ eff: EarqState) -> String {
        let s = backend.snapshot
        if s.tapAttached { return "attached" }
        if s.tapError != nil { return "error" }
        if eff != .detached && !s.sourcePresent { return "waiting_for_source" }
        return "detached"
    }

    private func statusLine(_ eff: EarqState, _ reason: String?) -> String {
        if let e = configError { return "config error: \(e)" }
        if tcc == "denied" { return "needs permission (System Audio Recording)" }
        if let r = reason, eff == .detached || eff != config.state { return r }
        if let e = slots.compactMap(\.error).first { return "profile error: \(e)" }
        if clipped { return "running (clipping detected)" }
        return toneBusy ? "running (tone)" : "running"
    }

    private func slotJSON(_ i: Int) -> JSONValue {
        let s = slots[i]
        return .object([
            "name": opt(slotName(i)), "rev": opt(s.profile?.rev), "loaded": .bool(s.chainLoaded), "error": opt(s.error),
        ])
    }

    func statusJSON() -> JSONValue {
        let s = backend.snapshot
        let (eff, reason) = effective()
        let pk = recentPeak > 0 ? 20 * log10(recentPeak) : nil
        return .object([
            "desired_state": .string(config.state.rawValue),
            "effective_state": .string(eff.rawValue),
            "state_reason": opt(reason),
            "status_line": .string(statusLine(eff, reason)),
            "headphone": opt(config.headphone),
            "headphones": jsonValue(config.headphones),
            "slots": .object(["a": slotJSON(0), "b": slotJSON(1)]),
            "output": .object([
                "device": opt(config.output.device), "present": .bool(s.outputPresent), "name": opt(s.outputName),
                "aggregate": .string(s.aggregateReady ? "ready" : s.aggregateError != nil ? "error" : "absent"),
                "error": opt(s.aggregateError),
            ]),
            "input": .object([
                "source": .string(config.input.source), "tap": .string(tapState(eff)),
                "processes": .array(s.tapPIDs.map { .number(Double($0)) }),
                "running_output": .bool(s.sourceRunningOutput), "error": opt(s.tapError),
            ]),
            "io": .object([
                "running": .bool(s.ioRunning), "sample_rate": .number(engineRate),
                "format_generation": .number(Double(s.formatGeneration)),
                "format_error": opt(s.formatError ?? rateError),
                "stalled": .bool(stalled), "watchdog_timeout_s": .number(options.watchdogTimeout),
            ]),
            "clipping": .object(["clipped": .bool(clipped), "peak_dbfs": opt(pk)]),
            "tone": toneJSON(),
            "tcc": .string(tcc),
            "smappservice": .string(smAppServiceStatus()),
            "sleeping": .bool(sleeping),
            "config": jsonValue(config),
            "config_error": opt(configError),
            "pid": .number(Double(getpid())),
            "version": .string(Self.version),
            "dsp_version": .string(String(cString: earq_dsp_version())),
            "mode": .object(["headless": .bool(options.headless), "simulated": .bool(options.simulate)]),
            "support_dir": .string(paths.supportDir.path),
        ])
    }

    func menuModel() -> MenuModel {
        queue.sync {
            let (eff, reason) = effective()
            var m = MenuModel()
            m.desired = config.state; m.effective = eff; m.reason = reason
            m.headphone = config.headphone
            m.headphones = Array(Set(store.listHeadphones() + Array(config.headphones.keys))).sorted()
            m.slotNames = [config.slots.a, config.slots.b]
            m.slotErrors = slots.map(\.error)
            if let h = config.headphone {
                let scoped = ((try? store.list(headphone: h)) ?? []).map(\.name)
                m.profiles = scoped.isEmpty ? ((try? store.list()) ?? []).map(\.name) : scoped
            } else {
                m.profiles = ((try? store.list()) ?? []).map(\.name)
            }
            m.outputs = backend.outputDevices()
            m.outputUID = config.output.device
            m.outputPresent = backend.snapshot.outputPresent
            m.outputName = backend.snapshot.outputName
            m.armed = arming.isArmed; m.route = arming.currentRoute; m.routeToken = arming.token
            m.toneRunning = toneBusy; m.toneKind = tone?.kind; m.toneSignal = tone?.signal
            m.toneHz = toneBusy ? earq_tone_current_hz(engine) : 0
            m.config = config
            m.sampleRate = engineRate
            m.statusLine = statusLine(eff, reason)
            m.smStatus = smAppServiceStatus()
            m.supportDir = paths.supportDir.path
            m.profilesDir = store.dir.path
            return m
        }
    }

    // MARK: menubar actions (main thread → control queue)

    @discardableResult
    func perform(_ method: String, _ params: [String: JSONValue] = [:]) -> Result<JSONValue, EarqError> {
        do { return .success(try queue.sync { try dispatch(method, params) }) } catch let e as EarqError {
            log("warn", "\(method): \(e.message)"); return .failure(e)
        } catch { return .failure(EarqError("internal", "\(error)")) }
    }
    func uiConfirmArming(_ t: RouteArming.Token) -> Result<Void, EarqError> {
        queue.sync {
            do { try confirmArming(t); return .success(()) } catch let e as EarqError { return .failure(e) } catch {
                return .failure(EarqError("internal", "\(error)"))
            }
        }
    }
    func uiDisarm() { queue.sync { disarmTones() } }

    /// The menubar reports whether the stop hotkey is live ("registered", "idle", "failed: ...").
    /// Headless daemons never register one.
    private var hotkeyState = "unavailable: headless (no menubar)"
    func setHotkeyState(_ s: String) { queue.async { self.hotkeyState = s } }

    // MARK: IPC

    func handle(_ req: IPCRequest) -> IPCResponse {
        do {
            var result = try queue.sync { try dispatch(req.method, req.params) }
            if req.method == "tone.sweep" || req.method == "tone.audition", bool(req.params["wait"]) == true,
                case .object(let o) = result, let rid = str(o["run_id"])
            {
                result = try waitFor(rid, duration: num(o["duration_s"]) ?? Self.maxWaitSeconds)
            }
            return .success(id: req.id, result)
        } catch let e as EarqError {
            return .failure(id: req.id, code: e.code, message: e.message)
        } catch {
            return .failure(id: req.id, code: "internal", message: "\(error)")
        }
    }

    /// `--wait`: block this connection (never the control queue) until the run ends.
    /// Never reports success while the run is still active.
    private func waitFor(_ runId: String, duration: Double) throws -> JSONValue {
        let deadline = Date().addingTimeInterval(min(duration, Self.maxWaitSeconds) + 5)
        while Date() < deadline {
            if let r = queue.sync(execute: { () -> JSONValue? in
                guard let o = outcomes[runId] else { return nil }
                return .object([
                    "run_id": .string(runId), "status": .string(o),
                    "stops": .array(marks.filter { $0.runId == runId }.map { jsonValue($0) }),
                ])
            }) {
                return r
            }
            usleep(50_000)
        }
        throw EarqError("wait_timeout", "\(runId) is still running after \(fmt(duration + 5)) s; poll earq tone status")
    }

    private func dispatch(_ method: String, _ p: [String: JSONValue]) throws -> JSONValue {
        switch method {
        case "ping": return .object(["pong": .bool(true), "version": .string(Self.version)])
        case "status": return statusJSON()
        case "devices": return devicesJSON()
        case "use": return try use(p)
        case "headphone": return try headphoneCmd(p)
        case "slots": return try slotsCmd(p)
        case "config", "config.get", "config.set": return try configCmd(p, method: method)
        case "profile.reload": return profileReload(p)
        case "tone.sweep": return try startSweep(p)
        case "tone.audition": return try startAudition(p)
        case "tone.stop": return stopTone()
        case "tone.status": return toneJSON()
        default:
            if method.hasPrefix("debug."), options.simulate { return try debug(method, p) }
            throw EarqError("unknown_method", "unknown IPC method \(method)")
        }
    }

    private func devicesJSON() -> JSONValue {
        .object([
            "outputs": .array(
                backend.outputDevices().map {
                    .object([
                        "uid": .string($0.uid), "name": .string($0.name), "rate": .number($0.rate),
                        "selected": .bool($0.uid == config.output.device),
                    ])
                }),
            "apps": .array(
                backend.apps().map {
                    .object([
                        "bundle_id": .string($0.bundleID), "name": .string($0.name), "pid": .number(Double($0.pid)),
                        "running_output": .bool($0.runningOutput),
                    ])
                }),
        ])
    }

    private func stateSummary() -> JSONValue {
        let (eff, reason) = effective()
        return .object([
            "desired_state": .string(config.state.rawValue), "effective_state": .string(eff.rawValue),
            "state_reason": opt(reason),
        ])
    }

    private func use(_ p: [String: JSONValue]) throws -> JSONValue {
        guard var s = str(p["state"]) else { throw EarqError("usage", "use requires state a|b|off|detached") }
        if s == "detach" { s = "detached" }
        guard let st = EarqState(rawValue: s) else { throw EarqError("usage", "state must be a|b|off|detached") }
        if st == .a && config.slots.a == nil {
            throw EarqError("no_slot", "slot a is empty (earq slots --a <profile>)")
        }
        if st == .b && config.slots.b == nil {
            throw EarqError("no_slot", "slot b is empty (earq slots --b <profile>)")
        }
        stalled = false  // an explicit use retries after a watchdog detach
        var c = config; c.state = st
        if c == config { reconcile(); notify() } else { try commit(c) }
        return stateSummary()
    }

    private func checkProfile(_ name: String) throws {
        let p = try store.load(name)
        let chain = try makeChain(p)
        earq_chain_destroy(chain)
    }

    private func headphoneCmd(_ p: [String: JSONValue]) throws -> JSONValue {
        guard let v = p["name"] else {
            return .object([
                "headphone": opt(config.headphone),
                "headphones": jsonValue(config.headphones),
                "available": .array(store.listHeadphones().map { .string($0) }),
                "slots": .object(["a": opt(config.slots.a), "b": opt(config.slots.b)]),
            ])
        }
        var c = config
        switch v {
        case .null:
            c.headphone = nil
        case .string(let s) where s.isEmpty || s == "none":
            c.headphone = nil
        case .string(let s):
            guard ProfileStore.validSegment(s) else { throw EarqError("invalid_name", "invalid headphone name: \(s)") }
            if let prev = c.headphone { c.headphones[prev] = c.slots }
            c.headphone = s
            if let remembered = c.headphones[s] {
                c.slots = remembered
            } else {
                let avail = ((try? store.list(headphone: s)) ?? []).map(\.name)
                c.slots = Config.Slots(a: avail.first, b: avail.count > 1 ? avail[1] : nil)
                c.headphones[s] = c.slots
            }
        default:
            throw EarqError("usage", "headphone name must be a string")
        }
        if c != config { try commit(c) }
        return .object([
            "headphone": opt(config.headphone),
            "headphones": jsonValue(config.headphones),
            "available": .array(store.listHeadphones().map { .string($0) }),
            "slots": .object(["a": opt(config.slots.a), "b": opt(config.slots.b)]),
            "loaded": .object(["a": slotJSON(0), "b": slotJSON(1)]),
        ])
    }

    private func slotsCmd(_ p: [String: JSONValue]) throws -> JSONValue {
        var c = config
        for (k, i) in [("a", 0), ("b", 1)] {
            guard let v = p[k] else { continue }
            var name: String?
            switch v {
            case .null: name = nil
            case .string(let s) where s.isEmpty || s == "none": name = nil
            case .string(let s):
                let resolved = store.resolve(s, activeHeadphone: c.headphone)
                try checkProfile(resolved)
                name = resolved
            default: throw EarqError("usage", "slot \(k) must be a profile name")
            }
            if i == 0 { c.slots.a = name } else { c.slots.b = name }
        }
        if let h = c.headphone { c.headphones[h] = c.slots }
        if c != config { try commit(c) }
        return .object([
            "headphone": opt(config.headphone),
            "slots": .object(["a": opt(config.slots.a), "b": opt(config.slots.b)]),
            "loaded": .object(["a": slotJSON(0), "b": slotJSON(1)]),
        ])
    }

    private func configCmd(_ p: [String: JSONValue], method: String) throws -> JSONValue {
        guard let key = str(p["key"]) else {
            if method == "config.set" { throw EarqError("usage", "config.set requires key and value") }
            return jsonValue(config)
        }
        guard Self.configKeys[key] != nil else {
            throw EarqError(
                "unknown_key",
                "unknown config key \(key); known: \(Self.configKeys.keys.sorted().joined(separator: ", "))")
        }
        guard let value = p["value"] else {
            if method == "config.set" { throw EarqError("usage", "config.set requires a value") }
            return .object(["key": .string(key), "value": configValue(key)])
        }
        let new = try setting(key, to: value)
        if key == "state" {
            if new.state == .a && new.slots.a == nil || new.state == .b && new.slots.b == nil {
                throw EarqError("no_slot", "slot \(new.state.rawValue) is empty")
            }
            stalled = false
        }
        if key == "slots.a", let n = new.slots.a { try checkProfile(n) }
        if key == "slots.b", let n = new.slots.b { try checkProfile(n) }
        if new != config { try commit(new) }
        return .object(["key": .string(key), "value": configValue(key), "saved": .bool(true)])
    }

    /// Single deduplicated reload path for `earq profile apply` (the watcher shares it).
    private func profileReload(_ p: [String: JSONValue]) -> JSONValue {
        let name = str(p["name"]); let rev = str(p["rev"])
        reloadSlots(force: false)
        notify()
        let (eff, _) = effective()
        let inSlots = (0..<2).filter { name != nil && slotName($0) == name }
        var active = false
        var reason: String?
        if inSlots.isEmpty { reason = "profile is not assigned to a slot" }
        for i in inSlots {
            let s = slots[i]
            if let e = s.error { reason = e; continue }
            if let rev, s.profile?.rev != rev {
                reason = "slot \(Self.letter(i)) holds rev \(s.profile?.rev ?? "none"), not \(rev)"; continue
            }
            if (eff == .a && i == 0) || (eff == .b && i == 1) { active = true; reason = nil; break }
            reason = "loaded into slot \(Self.letter(i)) but effective state is \(eff.rawValue)"
        }
        return .object([
            "active": .bool(active), "name": opt(name), "requested_rev": opt(rev),
            "slots": .array(inSlots.map { .string(Self.letter($0)) }),
            "rev": opt(inSlots.first.flatMap { slots[$0].profile?.rev }),
            "effective_state": .string(eff.rawValue), "reason": opt(reason),
        ])
    }

    // MARK: debug hooks (--simulate only)

    private func debug(_ method: String, _ p: [String: JSONValue]) throws -> JSONValue {
        guard let sim = backend as? SimulatedBackend else {
            throw EarqError("unknown_method", "debug methods need --simulate")
        }
        switch method {
        case "debug.arm":
            // Same confirmation path as the menubar. Omitted route/generation means "confirm what
            // is current right now"; passing a captured token simulates a stale dialog.
            guard bool(p["armed"]) ?? true else { disarmTones(); return toneJSON() }
            guard let cur = arming.token else { throw EarqError("no_output", "no output route to arm") }
            let t = RouteArming.Token(
                route: str(p["route"]) ?? cur.route,
                generation: num(p["generation"]).map { UInt64($0) } ?? cur.generation)
            try confirmArming(t)
            return toneJSON()
        case "debug.selfprocess":
            sim.setSelfProcessResolvable(bool(p["resolvable"]) ?? true)
            backendProcessesChanged()
        case "debug.device":
            guard let uid = str(p["uid"]) else { throw EarqError("usage", "uid required") }
            let old = sim.devices.first { $0.uid == uid }
            sim.setDevice(uid: uid, present: bool(p["present"]) ?? true, rate: num(p["rate"]), name: str(p["name"]))
            if let old, old.present, bool(p["present"]) ?? true, let r = num(p["rate"]), r != old.rate {
                backendFormatChanged()
            } else {
                backendDevicesChanged()
            }
        case "debug.app":
            guard let b = str(p["bundle_id"]) else { throw EarqError("usage", "bundle_id required") }
            sim.setApp(
                bundleID: b, present: bool(p["present"]) ?? true, runningOutput: bool(p["running_output"]) ?? false)
            backendProcessesChanged()
        case "debug.sleep": handleSleep()
        case "debug.wake": handleWake(delay: 0)
        case "debug.stall": sim.simulateStall()
        case "debug.tcc": sim.setTCC(denied: bool(p["denied"]) ?? true)
        default: throw EarqError("unknown_method", "unknown debug method \(method)")
        }
        return statusJSON()
    }
}

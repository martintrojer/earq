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
/// An optional integer parameter: finite, integral and inside `range`, else a usage error.
/// Never converts an out-of-range Double (that traps).
func int<T: FixedWidthInteger>(_ v: JSONValue?, _ name: String, _ range: ClosedRange<T>) throws -> T? {
    guard let v, v != .null else { return nil }
    guard let d = num(v), d.isFinite, let i = T(exactly: d), range.contains(i) else {
        throw EarqError("usage", "\(name) must be an integer in \(range.lowerBound)…\(range.upperBound)")
    }
    return i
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
    var loudness: [Double?] = [nil, nil, 0]
    var trims: [Double] = [0, 0, 0]
    var profiles: [String] = []
    var outputs: [OutputDevice] = []
    var outputUID: String?
    var outputPresent = false
    var outputName: String?
    var armed = false
    var route: String?
    var routeToken: RouteArming.Token?
    var toneRunning = false
    var toneKind: ToneKind?
    var toneSignal: Signal?
    var toneHz: Double = 0
    var sweeping: Bool { toneRunning && toneKind == .sweep }
    var config = Config()
    var sampleRate: Double = 0
    var statusLine = ""
    var smStatus = LoginItemStatus.notFound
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
    private var logLevel = LogLevel.info  // readable from any thread (menubar, IPC)
    private(set) var configError: String?
    private var lastWrittenConfig: Data?
    private var engineRate: Double = 48000
    private var rateError: String?

    struct Slot {
        var name: String?
        var profile: Profile?
        var error: String?
        var mtime: Date?
        var chain: OpaquePointer?  // owned by the DSP once published
        var chainLoaded: Bool { chain != nil }
        var preampDb: Double?  // applied preamp (auto headroom is resolved at the engine rate)
        var loudnessDb: Double?
    }
    private var slots = [Slot(), Slot()]
    private var trims = [0.0, 0, 0]
    private var offLoudness: Double {
        config.switch.levelMatch ? 0 : 20 * log10(earq_engine_retained_bypass_gain(engine))
    }

    /// Lifecycle of a tone run.
    enum RunState: Equatable {
        case running, completed, stopped, replaced
        case aborted(String)
        var text: String {
            switch self {
            case .running: return "running"
            case .completed: return "completed"
            case .stopped: return "stopped"
            case .replaced: return "replaced"
            case .aborted(let why): return "aborted: \(why)"
            }
        }
    }
    struct ToneRun {
        var id: UInt64
        var runId: String
        var kind: ToneKind
        var signal: Signal
        var channel: ToneChannel
        var fromHz: Double, toHz: Double
        var ops: Double
        var reactionMs: Double
        var levelDbfs: Double
        var hold: Bool
        var started: TimeInterval
        var durationS: Double
        var state: RunState = .running
        var trial: TrialSpec? = nil  // training round: recorded only if it completes or is stopped
    }
    struct TrialSpec {
        var fault: Fault
        var headphone: String?, profile: String?
        var pulse: Bool
        var mode: TrainingMode = .hunt
    }
    private var tone: ToneRun?
    private var nextRun: UInt64 = 0
    private var runCounterError: String?
    private var outcomes: [String: RunState] = [:]
    private var marks: [Mark] = []
    private var holdSilence = false
    private var ioGraceUntil: TimeInterval = 0
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private var arming = RouteArming()
    private(set) var stalled = false
    private var sleeping = false
    private static let coldStartGrace = 10.0
    private var sawFirstCallback = false
    private var lastBeat: UInt64 = 0
    private var lastBeatAt: TimeInterval = 0
    /// Pending format validation or topology work must finish before reopening the gate.
    private var quiescePending = false
    private var topologyPending = false
    /// Failed AudioDeviceStart attempts: retried automatically with backoff; `use` retries at once.
    private var ioStartError: String?
    private var ioStartFailures = 0
    private var ioRetryAt: TimeInterval = 0
    private var lastRendered: UInt64 = 0
    private var lastRenderedAt: TimeInterval = 0
    private var tcc = TCCState.unknown
    private var zeroSince: TimeInterval?
    private var lastLive: UInt64 = 0
    /// Music clipping (never tone-ceiling hits) seen within the last `clipHoldSeconds`.
    private var clipped = false
    private var lastClipAt: TimeInterval?
    private var lastMusicClips: UInt64 = 0
    static let clipHoldSeconds = 3.0
    private var recentPeak: Double = 0
    private var peakWindow: [Double] = []
    private var lastSlotPoll: TimeInterval = 0

    private var server: IPCServer?
    private var profileWatcher: DirectoryWatcher?
    private var configWatcher: DirectoryWatcher?
    private var tickTimer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []

    /// Called on `queue` after user-visible changes; the menubar hops to main. Set it with
    /// `setOnChange` so the write is ordered with the control queue's reads.
    private var onChange: (() -> Void)?
    func setOnChange(_ f: @escaping () -> Void) { queue.sync { onChange = f } }
    var smAppServiceStatus: () -> LoginItemStatus = { .notFound }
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
            seedRunIDs()
            reloadSlots(force: true)
            // Restore the saved preset without fading in from flat; live edits keep the configured fade.
            earq_engine_set_state_once(engine, Self.engineIndex(config.state), 0)
            reconcile()
        }
        let srv = IPCServer(path: paths.socketURL.path) { [unowned self] in self.handle($0, $1) }
        do { try srv.start() } catch {
            queue.sync { backend.shutdown() }
            throw error
        }
        server = srv
        queue.sync { startWatchers() }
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
            .info,
            "earqd \(Self.version) listening on \(paths.socketURL.path) (\(options.simulate ? "simulated" : "Core Audio"), \(options.headless ? "headless" : "menubar"))"
        )
    }

    /// Detach completely (tap and aggregate released) and stop serving.
    func shutdown() {
        tickTimer?.cancel(); tickTimer = nil
        server?.stop(); server = nil
        queue.sync {
            profileWatcher?.stop(); configWatcher?.stop()
            earq_tone_stop(engine)
            backend.shutdown()
        }
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        observers.removeAll()
    }

    /// On the control queue, so watcher swaps for quick profiles.dir changes are serialized.
    /// (Watchers run on their own queue and only `async` back here, so stop() cannot deadlock.)
    private func startWatchers() {
        dispatchPrecondition(condition: .onQueue(queue))
        profileWatcher?.stop()
        let pw = DirectoryWatcher(path: store.dir.path) { [weak self] in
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

    func log(_ level: LogLevel, _ msg: String) {
        logLock.lock(); let current = logLevel; logLock.unlock()
        guard current.allows(level) else { return }
        FileHandle.standardError.write(Data("earqd [\(level.rawValue)] \(msg)\n".utf8))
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
            log(.error, "config.json invalid, keeping last good config: \(configError!)")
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
                log(.info, "config.json removed; keeping the running config, writes allowed again")
                notify()
            }
            return
        }
        if data == lastWrittenConfig {
            // exact revert to the last good bytes clears a pending error
            if configError != nil { configError = nil; log(.info, "config.json restored"); notify() }
            return
        }
        do {
            let c = try JSONDecoder().decode(Config.self, from: data)
            try Self.validate(c)
            configError = nil; lastWrittenConfig = data
            log(.info, "config.json changed on disk; applying")
            adopt(c)
        } catch {
            configError = Self.describe(error)
            log(.error, "config.json invalid, keeping last good config: \(configError!)")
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

    static func validate(_ c: Config) throws {
        func bad(_ k: String, _ m: String) -> EarqError { EarqError("invalid_value", "\(k): \(m)") }
        guard c.switch.crossfadeMs.isFinite, (0...10000).contains(c.switch.crossfadeMs) else {
            throw bad("switch.crossfade_ms", "must be 0…10000")
        }
        guard c.sweep.octavesPerSecond.isFinite, c.sweep.octavesPerSecond > 0, c.sweep.octavesPerSecond <= 20 else {
            throw bad("sweep.octaves_per_second", "must be in (0, 20]")
        }
        guard c.sweep.reactionMs.isFinite, Config.Sweep.reactionMsRange.contains(c.sweep.reactionMs) else {
            throw bad("sweep.reaction_ms", "must be 0…10000")
        }
        guard c.sweep.auditionWidthOctaves.isFinite, (0...8).contains(c.sweep.auditionWidthOctaves) else {
            throw bad("sweep.audition_width_octaves", "must be 0…8")
        }
        guard c.sweep.levelDbfs.isFinite, c.sweep.levelDbfs <= 0, c.sweep.levelDbfs >= -120 else {
            throw bad("sweep.level_dbfs", "must be in [-120, 0] (the -20 dBFS post-DSP ceiling still applies)")
        }
        var chords: [(String, HotKeySpec)] = []
        for (k, value) in [
            ("sweep.stop_hotkey", c.sweep.stopHotkey),
            ("switch.toggle_hotkey", c.switch.toggleHotkey),
            ("switch.cycle_hotkey", c.switch.cycleHotkey),
        ] {
            guard let value else { continue }
            guard let chord = HotKeySpec(value) else {
                throw bad(k, "unparseable hotkey \(value) (expected e.g. escape or ctrl+x)")
            }
            // switch keys are registered in every app (the stop key only during sweeps)
            if k != "sweep.stop_hotkey", chord.modifiers == 0 {
                throw bad(k, "needs at least one modifier: it is registered in every app")
            }
            if k != "sweep.stop_hotkey", chord == HotKeySpec("cmd+;") {
                throw bad(k, "cmd+; is reserved for spelling in other apps")
            }
            if let existing = chords.first(where: { $0.1 == chord }) {
                throw bad(k, "duplicates \(existing.0)")
            }
            chords.append((k, chord))
        }
        if case .app(let id) = c.input.source, id.isEmpty { throw bad("input.source", "must be a bundle ID or system") }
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
        if let d = c.profiles.dir, d.isEmpty { throw bad("profiles.dir", "must not be empty (null = default)") }
    }

    /// Leaf keys of the config tree, with a sample of their JSON type.
    static let configKeys: [String: JSONValue] = {
        var full = Config()
        full.headphone = "x"
        full.slots = .init(a: "x", b: "x"); full.output.device = "x"; full.autoeq.formFactor = "x"
        full.profiles.dir = "x"; full.autoeq.cacheDir = "x"
        full.switch.toggleHotkey = "x"; full.switch.cycleHotkey = "x"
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
    static let nullableKeys: Set<String> = [
        "headphone", "slots.a", "slots.b", "output.device", "autoeq.form_factor", "profiles.dir", "autoeq.cache_dir",
        "switch.toggle_hotkey", "switch.cycle_hotkey",
    ]

    /// The config as reported to clients: unset (automatic) paths read as the effective directory.
    private func publicConfig() -> JSONValue {
        var c = config
        c.profiles.dir = c.profiles.dir ?? paths.profilesDir(c).path
        c.autoeq.cacheDir = c.autoeq.cacheDir ?? paths.cacheDir(c).path
        return jsonValue(c)
    }

    /// Setting a path to its automatic default stores nil, so it keeps following the support dir.
    private func normalizingDefaultPath(_ c: Config, key: String) -> Config {
        var c = c
        func isDefault(_ v: String?, _ auto: URL) -> Bool {
            v.map { URL(fileURLWithPath: EarqPaths.expand($0)).standardizedFileURL == auto.standardizedFileURL }
                ?? false
        }
        var auto = c; auto.profiles.dir = nil; auto.autoeq.cacheDir = nil
        if key == "profiles.dir", isDefault(c.profiles.dir, paths.profilesDir(auto)) { c.profiles.dir = nil }
        if key == "autoeq.cache_dir", isDefault(c.autoeq.cacheDir, paths.cacheDir(auto)) { c.autoeq.cacheDir = nil }
        return c
    }

    private func configValue(_ key: String) -> JSONValue {
        var v = publicConfig()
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
            return normalizingDefaultPath(c, key: key)
        } catch let e as EarqError { throw e } catch {
            throw EarqError("invalid_value", "\(key): \(Self.describe(error))")
        }
    }

    /// Single writer: validate, atomic write-then-rename, then apply at runtime.
    private func commit(_ new: Config, retryIO: Bool = false) throws {
        if let e = configError {
            throw EarqError(
                "config_invalid", "config.json on disk is invalid (\(e)); fix or remove it before changing settings")
        }
        try Self.validate(new)
        let data = try encodeConfig(new)
        try AtomicFile.write(data, to: paths.configURL)
        lastWrittenConfig = data
        configStamp = configFileStamp()
        if retryIO { resetIOBackoff() }
        adopt(new)
    }

    private func adopt(_ new: Config) {
        let old = config
        config = new
        if old.output.device != new.output.device || old.input.source != new.input.source || old.state != new.state {
            stalled = false
        }
        let dirChanged = paths.profilesDir(old) != paths.profilesDir(new)
        if dirChanged { startWatchers() }
        reloadSlots(force: dirChanged || old.headroom != new.headroom)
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
        let next = (0..<2).map { loadSlot($0, force: force) }
        let levels = next.map(\.loudnessDb) + [0]  // Off starts at unity for matching.
        let quietest = levels.compactMap { $0 }.min() ?? 0
        let newTrims = levels.map { db in config.switch.levelMatch ? (db.map { quietest - $0 } ?? 0) : 0 }
        guard publishMusic(next, trims: newTrims) else {
            for i in next.indices where next[i].chain != slots[i].chain {
                if let chain = next[i].chain { earq_chain_destroy(chain) }
            }
            log(.error, "engine rejected the music update; keeping the previous publication")
            return
        }
        for (i, slot) in next.enumerated() where slot.chainLoaded {
            if slot.name != slots[i].name || slot.profile?.rev != slots[i].profile?.rev {
                log(.info, "slot \(Self.letter(i)): \(slot.name ?? "?") rev \(slot.profile?.rev ?? "?") active")
            }
        }
        slots = next; trims = newTrims
    }

    private func loadSlot(_ i: Int, force: Bool) -> Slot {
        guard let name = slotName(i) else { return Slot() }
        let mt = mtime(name)
        var previous = slots[i]
        previous.mtime = mt
        do {
            let p = try store.load(name)
            if !force, previous.name == name, previous.profile?.rev == p.rev, previous.chainLoaded {
                previous.error = nil
                return previous
            }
            let d = try chainDesc(p)
            let chain = try makeChain(d, name: p.name)
            return Slot(
                name: name, profile: p, mtime: mt, chain: chain, preampDb: d.preamp_db,
                loudnessDb: EQMath.loudnessDb(d, sampleRate: engineRate))
        } catch {
            let msg = Self.describe(error)
            log(.warn, "slot \(Self.letter(i)) profile \(name): \(msg)")
            if previous.name == name && previous.chainLoaded {
                previous.error = "\(msg) (keeping last good rev \(previous.profile?.rev ?? "?"))"
                return previous
            }
            return Slot(name: name, error: msg, mtime: mt)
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
        guard var d = ProfileStore.dspDescriptor(p, preampDb: 0) else {
            throw EarqError("profile_invalid", "\(p.name): too many bands")
        }
        if config.headroom.mode == .auto {
            // Same evaluator and rate as the renderer: warping near Nyquist changes how bands overlap.
            let peak = earq_curve_peak_db(&d, EARQ_CH_BOTH, engineRate)
            d.preamp_db = peak.isFinite ? min(0, -peak - 1.0) : 0  // invalid at this rate: makeChain rejects it
        } else {
            d.preamp_db = p.preampDb
        }
        return d
    }

    private func makeChain(_ descriptor: earq_chain_desc, name: String) throws -> OpaquePointer {
        var d = descriptor
        guard earq_chain_validate(&d, engineRate) == EARQ_OK else {
            throw EarqError(
                "profile_invalid",
                "\(name) is not valid at \(fmt(engineRate)) Hz (band above Nyquist, Q or gain out of range, or >64 bands per channel)"
            )
        }
        guard let c = earq_chain_create(&d, engineRate) else {
            throw EarqError("engine_error", "earq_chain_create failed")
        }
        return c
    }

    private static func engineIndex(_ s: EarqState) -> UInt32 { s == .a ? 0 : s == .b ? 1 : 2 }

    private func publishMusic(_ newSlots: [Slot], trims: [Double]) -> Bool {
        let mix = earq_music_mix(
            state: Self.engineIndex(config.state), crossfade_ms: config.switch.crossfadeMs,
            level_match: config.switch.levelMatch, a_gain: pow(10, trims[0] / 20), b_gain: pow(10, trims[1] / 20),
            off_gain: pow(10, trims[2] / 20))
        return earq_engine_publish_pair(engine, newSlots[0].chain, newSlots[1].chain, mix) == EARQ_OK
    }

    // MARK: audio reconciliation (desired → effective)

    private func configureTopology() -> Bool {
        let wantOutput = sleeping ? nil : config.output.device
        let wantTap = (!sleeping && !stalled && config.state != .detached) ? config.input.source : nil
        topologyPending = !backend.configure(outputUID: wantOutput, tapSource: wantTap)
        if topologyPending {
            arming.disarm()
            abortTone("io_stop_failed")
        }
        return !topologyPending
    }

    private func reconcile() {
        let oldInstance = backend.snapshot.aggregateInstance
        // A pending stop must not block route teardown: destroying the old IOProc can
        // quiesce it when stop can't. Apply format validation only to a retained aggregate.
        guard configureTopology() else { return }
        if quiescePending {
            if backend.snapshot.aggregateReady && backend.snapshot.aggregateInstance == oldInstance {
                guard backend.revalidateFormat() else {
                    abortTone("io_stop_failed")
                    return
                }
                // Revalidation may have discovered a dead aggregate and torn it down.
                if !backend.snapshot.aggregateReady && !configureTopology() { return }
            }
            quiescePending = false
        }
        let s = backend.snapshot
        let route = s.outputPresent && s.aggregateReady ? s.outputUID : nil
        let before = arming.currentRoute
        if arming.update(route: route, instance: s.aggregateInstance) {
            abortTone("route_change")
            log(.info, "output route \(before ?? "none") → \(route ?? "none"); tones disarmed")
        }
        if s.aggregateReady, s.sampleRate > 0, s.sampleRate != engineRate {
            backend.setIO(false)
            if backend.snapshot.ioRunning { quiescePending = true } else { applyRate(s.sampleRate) }
        }
        updateIO()
    }

    /// `use`/`config state`: an explicit retry skips any start backoff.
    private func resetIOBackoff() { ioStartFailures = 0; ioRetryAt = 0 }

    /// Coefficients follow the aggregate IOProc's nominal rate; IO is quiesced by the caller.
    private func applyRate(_ r: Double) {
        abortTone("format_change")
        guard publishMusic([Slot(), Slot()], trims: [0, 0, 0]) else {
            rateError = "engine could not clear the previous sample rate's chains"
            return
        }
        for i in slots.indices { slots[i].chain = nil }
        _ = earq_engine_reclaim(engine)
        if earq_engine_set_sample_rate(engine, r) == EARQ_OK {
            clipped = false; lastClipAt = nil; lastMusicClips = 0; peakWindow = []; recentPeak = 0
            log(.info, "sample rate \(fmt(engineRate)) → \(fmt(r)) Hz; coefficients recomputed")
            engineRate = r; rateError = nil
        } else {
            rateError = "engine rejected sample rate \(fmt(r)) Hz"
        }
        // The engine keeps its state and fade across a rate change and fades the music back in.
        reloadSlots(force: true)
    }

    private var toneBusy: Bool { tone?.state == .running }

    /// Idle-sleep gating: IO runs only while the source plays or a tone/hold is active.
    private func updateIO() {
        if quiescePending || topologyPending { return }
        if backend.snapshot.ioRunning && backend.snapshot.ioStopError != nil {
            backend.setIO(false)
            guard !backend.snapshot.ioRunning else { return }
            notify()
        }
        let s = backend.snapshot
        let now = uptime
        let want =
            s.aggregateReady && s.formatError == nil && s.ioStopError == nil
            && ((s.tapAttached && s.sourceRunningOutput) || toneBusy || holdSilence || now < ioGraceUntil)
        if !want && ioStartError != nil && !s.ioRunning { ioStartError = nil; resetIOBackoff(); notify() }
        if want != s.ioRunning && !(want && now < ioRetryAt) {
            let beforeStart = want ? ioStats(backend.io) : nil
            backend.setIO(want)
            // AudioDeviceStart can block. None of that time counts against the IOProc.
            let now = manualWatchdogTime ?? uptime
            let after = backend.snapshot
            if want && !after.ioRunning {
                ioStartFailures += 1
                let delay = min(10, 0.25 * pow(2, Double(ioStartFailures)))
                ioRetryAt = now + delay
                ioStartError = after.ioStartError ?? "IO did not start"
                log(.warn, "\(ioStartError!); retrying in \(fmt(delay)) s")
            } else if let beforeStart {
                ioStartError = nil; resetIOBackoff()
                let st = ioStats(backend.io)
                sawFirstCallback = st.heartbeat != beforeStart.heartbeat
                lastBeat = st.heartbeat; lastBeatAt = now
                lastRendered = st.rendered_cycles; lastRenderedAt = now
                zeroSince = nil
            } else if let e = after.ioStopError {
                log(.error, e)
            }
            log(.debug, "IO \(after.ioRunning ? "running" : "stopped")")
            notify()
        }
    }

    func backendDevicesChanged() { reconcile(); notify() }
    func backendProcessesChanged() { reconcile(); notify() }
    func backendFormatChanged() {
        earq_io_set_gate(backend.io, false)
        quiescePending = true
        reconcile()
        notify()
    }

    private func handleSleep() {
        log(.info, "system sleeping: aborting tones, releasing audio")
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
            self.log(.info, "system woke: rebuilding aggregate and tap")
            self.reconcile(); self.notify()
        }
        if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: work) } else { work() }
    }

    private func handleStall(timeout: TimeInterval) {
        log(.error, "watchdog: IOProc heartbeat stalled for \(fmt(timeout)) s; detaching tap")
        stalled = true
        abortTone("stall")
        backend.setIO(false)
        reconcile()
        notify()
    }

    private func handleNoProgress(_ st: earq_io_stats) {
        log(
            .error,
            "IOProc callbacks arrive but render nothing for \(fmt(options.watchdogTimeout)) s (invalid buffers: \(st.invalid_buffer_cycles)); revalidating"
        )
        abortTone("io_no_progress")
        lastRenderedAt = uptime
        backendFormatChanged()
    }

    private func checkWatchdog(_ stats: earq_io_stats, now: TimeInterval) {
        let s = backend.snapshot
        guard s.ioRunning && s.ioStopError == nil else { return }
        if stats.heartbeat != lastBeat {
            if !sawFirstCallback {
                sawFirstCallback = true
                lastRenderedAt = now  // start the render deadline only once callbacks are possible
            }
            lastBeat = stats.heartbeat; lastBeatAt = now
        } else {
            let timeout = sawFirstCallback ? options.watchdogTimeout : max(Self.coldStartGrace, options.watchdogTimeout)
            if now - lastBeatAt > timeout {
                handleStall(timeout: timeout)
                return
            }
        }
        // No callback means no render is possible. Once awake, callbacks with bad buffers
        // are not progress either: give them the regular timeout to render a valid block.
        guard sawFirstCallback else { return }
        if stats.rendered_cycles != lastRendered {
            lastRendered = stats.rendered_cycles; lastRenderedAt = now
        } else if now - lastRenderedAt > options.watchdogTimeout {
            handleNoProgress(stats)
        }
    }

    private func tick() {
        let now = uptime
        let fullPoll = now - lastSlotPoll > 1
        let beforePoll = backend.snapshot
        let needsReconcile = backend.poll(full: fullPoll)
        var reconciled = false
        if needsReconcile {
            reconcile()
            reconciled = true
            if backend.snapshot != beforePoll { notify() }
        } else if backend.snapshot.sourceRunningOutput != beforePoll.sourceRunningOutput {
            updateIO()
            notify()
        }
        let s = backend.snapshot
        if let t = tone, t.state == .running {
            if !earq_tone_active(engine) {
                finish(.completed)
            } else if !s.ioRunning && now - t.started > 2 {
                abortTone("io_unavailable")
            }
        }
        let stats = ioStats(backend.io)
        if (backend as? SimulatedBackend)?.manualRender != true { checkWatchdog(stats, now: now) }
        // TCC heuristic: only zeros while the source reports IsRunningOutput == 1
        if s.ioRunning && sawFirstCallback && s.tapAttached && s.sourceRunningOutput {
            let live = stats.live_input_cycles
            if live != lastLive {
                lastLive = live; zeroSince = nil
                if tcc != .granted { tcc = .granted; notify() }
            } else {
                zeroSince = zeroSince ?? now
                if now - zeroSince! > options.tccZeroWindow, tcc != .denied {
                    tcc = .denied
                    log(
                        .error,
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
        // The C count is monotonic (reset by a rate change); the flag reflects recent clipping only.
        let clips = earq_engine_music_clips(engine)
        if clips > lastMusicClips || pk > 1 { lastClipAt = now }
        lastMusicClips = clips
        let nowClipped = lastClipAt.map { now - $0 < Self.clipHoldSeconds } ?? false
        if nowClipped != clipped {
            clipped = nowClipped
            if clipped {
                log(.warn, "post-DSP music clipped (recent peak \(fmt(20 * log10(max(recentPeak, 1e-9)))) dBFS)")
            }
            notify()
        }
        _ = earq_engine_reclaim(engine)
        // in-place edits do not touch the directory vnode: poll slot and config stamps too
        if fullPoll {
            lastSlotPoll = now
            if configFileStamp() != configStamp { configFileChanged() }
            if slots.indices.contains(where: { i in slotName(i).map { mtime($0) != slots[i].mtime } ?? false }) {
                reloadSlots(force: false); notify()
            }
        }
        if !reconciled && (quiescePending || topologyPending) {
            reconcile(); notify()
        } else {
            updateIO()
        }
    }

    // MARK: tones

    private func requireArmed() throws {
        guard !quiescePending, !topologyPending else {
            throw EarqError("io_unavailable", "audio reconfiguration is waiting for IO to quiesce")
        }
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

    private var runCounterURL: URL { paths.supportDir.appendingPathComponent("run-counter") }

    /// The support-dir ownership lock serializes reservations across daemons. Older installs
    /// have only the listener records, so they seed the counter when it is absent; once it exists
    /// it is authoritative and listener history (even corrupt) never blocks a tone.
    private func seedRunIDs() {
        do {
            let raw = try String(contentsOf: runCounterURL, encoding: .utf8)
            guard let counter = UInt64(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw EarqError("run_counter_invalid", "invalid run-counter")
            }
            nextRun = counter
            do { try requireListenerHistory() } catch {
                log(.warn, "\(Self.describe(error)); training runs are refused until it is repaired")
            }
            return
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile {
            // First reservation or upgrade from a daemon that didn't persist the counter.
        } catch {
            runCounterError = Self.describe(error)
            log(.warn, "cannot seed run IDs: \(runCounterError!)")
            return
        }
        do {
            let data = try Data(contentsOf: paths.listenerURL)
            let ids = try JSONDecoder().decode(ListenerProfile.self, from: data).trials.map(\.runId)
            nextRun = ids.compactMap { $0.hasPrefix("run-") ? UInt64($0.dropFirst(4)) : nil }.max() ?? 0
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile {
            // No persisted listener IDs yet.
        } catch {
            runCounterError = Self.describe(error)
            log(.warn, "cannot seed run IDs from listener history: \(runCounterError!)")
        }
    }

    /// Training records go to listener.json: refuse a training run whose result would be lost.
    private func requireListenerHistory() throws {
        _ = try ListenerStore(url: paths.listenerURL).load()
    }

    private func newRunID() throws -> (UInt64, String) {
        if let error = runCounterError {
            throw EarqError("run_counter_invalid", "cannot seed run IDs: \(error); repair the file and restart earqd")
        }
        guard nextRun < UInt64.max else { throw EarqError("run_counter_exhausted", "no run IDs left") }
        let id = nextRun + 1
        try AtomicFile.write(Data("\(id)\n".utf8), to: runCounterURL)
        nextRun = id
        return (id, "run-\(id)")
    }

    private func begin(_ r: ToneRun) {
        if toneBusy { finishCurrent(.replaced) }
        tone = r
        holdSilence = r.hold
        log(
            .info,
            "tone \(r.runId): \(r.kind.rawValue) \(fmt(r.fromHz))–\(fmt(r.toHz)) Hz \(r.signal.rawValue) \(r.channel.rawValue) at \(fmt(r.levelDbfs)) dBFS"
        )
        updateIO()
        notify()
    }

    private func finishCurrent(_ outcome: RunState) {
        guard var t = tone, t.state == .running else { return }
        t.state = outcome; tone = t
        if let spec = t.trial, outcome == .completed || outcome == .stopped {
            recordTrial(t, spec, stopped: outcome == .stopped)
        }
        outcomes[t.runId] = outcome
        if outcomes.count > 256, let k = outcomes.keys.min(by: { $0.count == $1.count ? $0 < $1 : $0.count < $1.count })
        {
            outcomes[k] = nil
        }
        ioGraceUntil = uptime + 0.2  // let the 50 ms fade-out render
    }

    /// Appends a finished training round to listener.json: a hunt graded against its hidden
    /// fault, a quiz awaiting its answer. Aborted or replaced rounds are never recorded.
    private func recordTrial(_ t: ToneRun, _ spec: TrialSpec, stopped: Bool) {
        let date = ISO8601DateFormatter().string(from: Date())
        let trial: Trial
        if spec.mode == .quiz {
            trial = Trial(
                runId: t.runId, date: date, headphone: spec.headphone, profile: spec.profile, signal: t.signal,
                pulse: spec.pulse, ops: 0, fault: spec.fault, fromHz: t.fromHz, toHz: t.toHz, detected: false,
                stopHz: nil, reactionMs: nil, mode: .quiz)
        } else {
            let stop = stopped ? marks.last(where: { $0.runId == t.runId && $0.kind == .stop })?.rawHz : nil
            let g = Trial.grade(
                fault: spec.fault, fromHz: t.fromHz, toHz: t.toHz, ops: t.ops, stopHz: stop, signal: t.signal)
            trial = Trial(
                runId: t.runId, date: date, headphone: spec.headphone, profile: spec.profile, signal: t.signal,
                pulse: spec.pulse, ops: t.ops, fault: spec.fault, fromHz: t.fromHz, toHz: t.toHz,
                detected: g.detected, stopHz: stop, reactionMs: g.reactionMs, mode: .hunt, outcome: g.outcome)
        }
        do { try ListenerStore(url: paths.listenerURL).update { $0.trials.append(trial) } } catch {
            log(.warn, "could not record training trial \(t.runId): \(error)")
        }
        log(
            .info,
            "training \(t.runId): \(spec.mode.rawValue) \(spec.fault.kind.rawValue) \(trial.outcome?.rawValue ?? "recorded")"
        )
    }

    private func finish(_ outcome: RunState) {
        finishCurrent(outcome)
        if outcome != .completed { holdSilence = false }
        notify()
    }

    private func abortTone(_ reason: String) {
        guard toneBusy || holdSilence else { return }
        earq_tone_stop(engine)
        if toneBusy { log(.warn, "tone \(tone!.runId) aborted: \(reason)") }
        finishCurrent(.aborted(reason))
        holdSilence = false
        notify()
    }

    /// A name parameter that may be cleared: JSON null, "" and "none" all mean "no value".
    static func clearable(_ v: JSONValue, _ what: String) throws -> String? {
        switch v {
        case .null: return nil
        case .string(let s): return s.isEmpty || s == "none" ? nil : s
        default: throw EarqError("usage", "\(what) must be a name (or none)")
        }
    }

    /// Parses an optional string parameter into one of a closed set of values.
    private func choice<E: RawRepresentable & CaseIterable & Equatable>(
        _ v: JSONValue?, _ name: String, default d: E, allowed: [E]? = nil
    ) throws -> E where E.RawValue == String {
        let ok = allowed ?? Array(E.allCases)
        guard let s = str(v) else { return d }
        guard let e = E(rawValue: s), ok.contains(e) else {
            throw EarqError("usage", "\(name) must be \(ok.map(\.rawValue).joined(separator: "|")), got \(s)")
        }
        return e
    }

    private func toneBase(_ p: [String: JSONValue]) throws -> earq_tone_base {
        guard p["on"] != nil else { return EARQ_TONE_BASE_CURRENT }
        let base = try choice(p["on"], "on", default: ToneBase.off)
        if base != .off {
            let i = base == .a ? 0 : 1
            guard slots[i].chainLoaded else {
                throw EarqError("no_slot", "slot \(Self.letter(i)) has no loaded profile")
            }
        }
        return base.dsp
    }

    private func level(_ p: [String: JSONValue]) throws -> Double {
        let l = num(p["level_dbfs"]) ?? config.sweep.levelDbfs
        guard l.isFinite else { throw EarqError("usage", "level_dbfs must be finite") }
        return min(l, -20)  // compiled post-DSP ceiling is local-only
    }

    /// The longest run (the DSP's 300 s sweep cap; auditions are at most ~50 s). Every valid run
    /// fits `--wait`: duration, cold start and 5 s slack fit the CLI's 330 s socket timeout.
    static let maxRunSeconds = 300.0

    /// `dryRun` runs every check without starting (or replacing) a run.
    private func startSweep(_ p: [String: JSONValue], dryRun: Bool = false) throws -> JSONValue {
        try requireArmed()
        guard let from = num(p["from_hz"]), let to = num(p["to_hz"]), from.isFinite, to.isFinite, from > 0, to > 0
        else {
            throw EarqError("usage", "tone.sweep requires positive from_hz and to_hz")
        }
        let signal = try choice(p["signal"], "signal", default: config.sweep.signal)
        let channel = try choice(p["channel"], "channel", default: ToneChannel.both, allowed: ToneChannel.sweepCases)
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
            let fault: Fault = inject.map { .band(fcHz: $0.fc_hz, gainDb: $0.gain_db, q: $0.q) } ?? .none
            let kind = try choice(tr["kind"], "trial.kind", default: fault.kind)
            guard kind == fault.kind else {
                throw EarqError("usage", "trial.kind must match inject (peak/dip need inject, none must not have it)")
            }
            guard from != to else {
                throw EarqError("usage", "training sweeps must move in frequency (from_hz != to_hz)")
            }
            // A stop on broadband noise has no frequency, so the trial could never be graded.
            guard signal.hasFrequency else {
                throw EarqError("usage", "training sweeps need a signal with a frequency, not \(signal.rawValue)")
            }
            trial = TrialSpec(fault: fault, headphone: str(tr["headphone"]), profile: str(tr["profile"]), pulse: pulse)
        }
        let loops = try int(p["loops"], "loops", 1...8) ?? 1
        let once = from == to ? 2.5 : abs(log2(to / from)) / ops
        let dur = once * Double(loops) + Double(loops - 1)
        guard dur <= Self.maxRunSeconds else {
            throw EarqError(
                "invalid_tone",
                "sweep would last \(fmt(dur)) s (max 300 s); narrow the range, use fewer loops or raise sweep.octaves_per_second"
            )
        }
        guard max(from, to) * signal.edgeRatio < engineRate / 2 else {
            throw EarqError(
                "invalid_tone",
                "\(signal.rawValue) band edge above \(fmt(max(from, to))) Hz reaches Nyquist at \(fmt(engineRate)) Hz")
        }
        if trial != nil { try requireListenerHistory() }
        if dryRun { return .null }
        var sp = earq_sweep_params(
            signal: signal.dsp, channel: channel.dsp ?? EARQ_CH_BOTH, from_hz: from, to_hz: to, octaves_per_second: ops,
            level_dbfs: lvl, hold_silence: hold, base: base, pulsed: pulse,
            loops: UInt32(loops), has_inject: inject != nil, inject: inject ?? earq_band())
        let (id, runId) = try newRunID()
        let st = earq_tone_start_sweep(engine, &sp, id)
        guard st == EARQ_OK else {
            throw EarqError("invalid_tone", "earq_dsp rejected the sweep (status \(st.rawValue))")
        }
        begin(
            ToneRun(
                id: id, runId: runId, kind: .sweep, signal: signal, channel: channel, fromHz: from, toHz: to,
                ops: ops, reactionMs: config.sweep.reactionMs, levelDbfs: lvl, hold: hold, started: uptime,
                durationS: dur, trial: trial))
        return .object([
            "run_id": .string(runId), "status": .string("running"), "kind": .string("sweep"),
            "from_hz": .number(from), "to_hz": .number(to), "signal": .string(signal.rawValue),
            "channel": .string(channel.rawValue), "level_dbfs": .number(lvl), "duration_s": .number(dur),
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

    private func startAudition(_ p: [String: JSONValue], dryRun: Bool = false) throws -> JSONValue {
        try requireArmed()
        let at = num(p["at_hz"])
        if let at { guard at.isFinite, at > 0 else { throw EarqError("usage", "at_hz must be positive") } }
        let a = try parseBand(p["band"], defaultFc: at, inherit: nil)
        let b = try parseBand(p["vs"], defaultFc: at, inherit: a)
        if b != nil && a == nil { throw EarqError("usage", "vs requires band") }
        guard let center = at ?? a?.fc_hz else { throw EarqError("usage", "tone.audition needs at_hz and/or band") }
        let signal = try choice(
            p["signal"], "audition signal",
            default: config.sweep.signal.withFrequency,
            allowed: Signal.auditionCases)
        let channel = try choice(p["channel"], "channel", default: ToneChannel.both)
        let order = try choice(p["order"], "order", default: AuditionOrder.ab)
        let width = num(p["width_octaves"]) ?? config.sweep.auditionWidthOctaves
        guard width.isFinite, width >= 0, width <= 8 else { throw EarqError("usage", "width_octaves must be 0…8") }
        let ratio = pow(2, width / 2)
        guard center * ratio * signal.edgeRatio < engineRate / 2 else {
            throw EarqError(
                "invalid_tone",
                "audition around \(fmt(center)) Hz (±\(fmt(width / 2)) oct) reaches Nyquist at \(fmt(engineRate)) Hz")
        }
        let lvl = try level(p)
        let hold = bool(p["hold_silence"]) ?? false
        let alt = channel == .altLR
        let comparisons = a == nil ? 1 : order.comparisons
        let segs = Double(comparisons * (alt ? 2 : 1))
        let burst = num(p["burst_seconds"]) ?? 0
        guard burst == 0 || (burst >= 0.5 && burst <= 6) else {
            throw EarqError("usage", "burst_seconds must be 0.5…6")
        }
        let dur = segs * (burst > 0 ? burst : alt ? 1.5 : 2.5) + (segs - 1) * (alt ? 0.3 : 0.4)
        let base = try toneBase(p)
        let pulse = bool(p["pulse"]) ?? config.sweep.pulse
        var trial: TrialSpec?
        if case .object(let tr)? = p["trial"] {
            // A forced-choice quiz: normal, then the band; graded by the user's answer.
            _ = try choice(tr["mode"], "trial.mode", default: TrainingMode.quiz, allowed: [.quiz])
            guard let a, b == nil, order == .ab, a.gain_db != 0 else {
                throw EarqError("usage", "a quiz needs one band with a nonzero gain, no vs, and order ab")
            }
            trial = TrialSpec(
                fault: .band(fcHz: a.fc_hz, gainDb: a.gain_db, q: a.q), headphone: str(tr["headphone"]),
                profile: str(tr["profile"]), pulse: pulse, mode: .quiz)
            try requireListenerHistory()
        }
        if dryRun { return .null }
        var ap = earq_audition_params()
        ap.at_hz = center
        if let a { ap.has_band_a = true; ap.band_a = a }
        if let b { ap.has_band_b = true; ap.band_b = b }
        ap.order = order.dsp; ap.channel = channel.auditionDsp
        ap.signal = signal.dsp
        ap.pulsed = pulse
        ap.burst_seconds = burst
        ap.width_octaves = width; ap.level_dbfs = lvl; ap.hold_silence = hold
        ap.base = base
        let (id, runId) = try newRunID()
        let st = earq_tone_start_audition(engine, &ap, id)
        guard st == EARQ_OK else {
            throw EarqError("invalid_tone", "earq_dsp rejected the audition (status \(st.rawValue))")
        }
        begin(
            ToneRun(
                id: id, runId: runId, kind: .audition, signal: signal, channel: channel,
                fromHz: center / ratio, toHz: center * ratio, ops: 0, reactionMs: 0, levelDbfs: lvl,
                hold: hold, started: uptime, durationS: dur, trial: trial))
        return .object([
            "run_id": .string(runId), "status": .string("running"), "kind": .string("audition"),
            "at_hz": .number(center), "order": .string(order.rawValue), "signal": .string(signal.rawValue),
            "channel": .string(channel.rawValue), "width_octaves": .number(width), "level_dbfs": .number(lvl),
            "duration_s": .number(dur), "hold_silence": .bool(hold), "has_band": .bool(a != nil),
            "has_vs": .bool(b != nil), "training": .bool(trial != nil), "route": opt(arming.currentRoute),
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
        guard let t = tone, t.state == .running, t.kind == .sweep, t.signal.hasFrequency, earq_tone_active(engine)
        else {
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
        log(.info, "stopped at \(fmt(mk.rawHz)) Hz (adjusted \(fmt(mk.adjustedHz)) Hz) on \(t.runId)")
        return mk
    }

    func stopTone() -> JSONValue {
        let point = recordStopPoint()
        earq_tone_stop(engine)
        let running = toneBusy
        let released = holdSilence
        let id = tone?.runId
        if running { finishCurrent(.stopped) }
        holdSilence = false
        ioGraceUntil = uptime + 0.2
        notify()
        return .object([
            "stopped": .bool(running), "released_hold": .bool(released), "run_id": opt(id),
            "stopped_at": point.map { jsonValue($0) } ?? .null,
        ])
    }

    private func toneJSON() -> JSONValue {
        let running = toneBusy
        var o: [String: JSONValue] = [
            "status": .string((running ? ToneStatusKind.running : arming.isArmed ? .idle : .armedRequired).rawValue),
            "run_id": opt(tone?.runId),
            "hold_silence": .bool(holdSilence),
            "stop_hotkey": .string(config.sweep.stopHotkey),
            "hotkey": .string(hotkeyState(.stop).text),
            "stops": .array(marks.map { jsonValue($0) }),
            "armed": .bool(arming.isArmed),
            "route": opt(arming.currentRoute),
            "route_generation": .number(Double(arming.generation)),
        ]
        let hz = running ? earq_tone_current_hz(engine) : 0
        o["current_hz"] = hz > 0 ? .number(hz) : .null
        if let t = tone {
            o["run"] = .object([
                "run_id": .string(t.runId), "kind": .string(t.kind.rawValue), "signal": .string(t.signal.rawValue),
                "channel": .string(t.channel.rawValue), "from_hz": .number(t.fromHz), "to_hz": .number(t.toHz),
                "level_dbfs": .number(t.levelDbfs), "duration_s": .number(t.durationS),
                "elapsed_s": .number(uptime - t.started), "outcome": .string(t.state.text),
            ])
        }
        return .object(o)
    }

    // MARK: arming (local only: menubar, or debug.arm under --simulate)

    /// Accepts a local confirmation for exactly the route instance that was displayed.
    func confirmArming(_ t: RouteArming.Token) throws {
        guard !quiescePending, !topologyPending, arming.arm(confirmed: t) else {
            notify()
            throw EarqError(
                "route_changed",
                "output changed while confirming (confirmed \(t.route) #\(t.generation), now \(arming.currentRoute ?? "none") #\(arming.generation)); not armed"
            )
        }
        log(.info, "tones armed for \(t.route) (route #\(t.generation))")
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
        if let e = s.ioStopError { return (.detached, "io: \(e)") }
        if let e = ioStartError {
            return (.detached, "io: \(e) (retrying; earq use \(config.state.rawValue) to retry now)")
        }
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
        if tcc == .denied { return "needs permission (System Audio Recording)" }
        if let r = reason, eff == .detached || eff != config.state { return r }
        if let e = slots.compactMap(\.error).first { return "profile error: \(e)" }
        if clipped { return "running (clipping detected)" }
        return toneBusy ? "running (tone)" : "running"
    }

    private func slotJSON(_ i: Int) -> JSONValue {
        let s = slots[i]
        return .object([
            "name": opt(slotName(i)), "rev": opt(s.profile?.rev), "loaded": .bool(s.chainLoaded), "error": opt(s.error),
            "preamp_db": opt(s.chainLoaded ? s.preampDb : nil),
            "loudness_db": opt(s.loudnessDb), "trim_db": opt(s.chainLoaded ? trims[i] : nil),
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
            "slots": .object([
                "a": slotJSON(0), "b": slotJSON(1),
                "off": .object(["loudness_db": .number(offLoudness), "trim_db": .number(trims[2])]),
            ]),
            "output": .object([
                "device": opt(s.outputUID), "present": .bool(s.outputPresent), "name": opt(s.outputName),
                "aggregate": .string(s.aggregateReady ? "ready" : s.aggregateError != nil ? "error" : "absent"),
                "error": opt(s.aggregateError),
            ]),
            "input": .object([
                "source": .string((s.tapSource ?? config.input.source).text), "tap": .string(tapState(eff)),
                "processes": .array(s.tapPIDs.map { .number(Double($0)) }),
                "running_output": .bool(s.sourceRunningOutput), "error": opt(s.tapError),
            ]),
            "io": .object([
                "running": .bool(s.ioRunning), "sample_rate": .number(engineRate),
                "format_generation": .number(Double(s.formatGeneration)),
                "format_error": opt(s.formatError ?? rateError),
                "error": opt(s.ioStopError ?? ioStartError),
                "stalled": .bool(stalled), "watchdog_timeout_s": .number(options.watchdogTimeout),
            ]),
            "switch": .object([
                "toggle_hotkey": opt(config.switch.toggleHotkey), "cycle_hotkey": opt(config.switch.cycleHotkey),
                "toggle_hotkey_state": .string(hotkeyState(.toggle).text),
                "cycle_hotkey_state": .string(hotkeyState(.cycle).text),
            ]),
            "clipping": .object(["clipped": .bool(clipped), "peak_dbfs": opt(pk)]),
            "tone": toneJSON(),
            "tcc": .string(tcc.rawValue),
            "smappservice": .string(smAppServiceStatus().rawValue),
            "sleeping": .bool(sleeping),
            "config": publicConfig(),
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
            m.loudness = slots.map(\.loudnessDb) + [offLoudness]
            m.trims = trims
            if let h = config.headphone {
                let scoped = ((try? store.list(headphone: h)) ?? []).map(\.name)
                m.profiles = scoped.isEmpty ? ((try? store.list()) ?? []).map(\.name) : scoped
            } else {
                m.profiles = ((try? store.list()) ?? []).map(\.name)
            }
            m.outputs = backend.outputDevices()
            m.outputUID = backend.snapshot.outputUID
            m.outputPresent = backend.snapshot.outputPresent
            m.outputName = backend.snapshot.outputName
            m.armed = arming.isArmed; m.route = arming.currentRoute; m.routeToken = arming.token
            m.toneRunning = toneBusy; m.toneKind = tone?.kind; m.toneSignal = tone?.signal
            m.toneHz = toneBusy ? earq_tone_current_hz(engine) : 0
            m.config = config
            m.sampleRate = engineRate
            m.statusLine = statusLine(eff, reason)
            m.smStatus = smAppServiceStatus()
            m.profilesDir = store.dir.path
            return m
        }
    }

    // MARK: menubar actions (main thread → control queue)

    @discardableResult
    func perform(_ method: String, _ params: [String: JSONValue] = [:]) -> Result<JSONValue, EarqError> {
        do { return .success(try queue.sync { try dispatch(method, params) }) } catch let e as EarqError {
            log(.warn, "\(method): \(e.message)"); return .failure(e)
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

    private var requestedKeys: [HotKeyCenter.Action: HotKeySpec] = [:]
    private var registeredKeys: [HotKeyCenter.Action: HotkeyState] = [:]

    func setHotkeyStates(_ keys: [HotKeyCenter.Action: HotKeySpec], _ states: [HotKeyCenter.Action: HotkeyState]) {
        queue.async {
            self.requestedKeys = keys; self.registeredKeys = states
        }
    }

    private func hotkeyState(_ action: HotKeyCenter.Action) -> HotkeyState {
        if options.headless { return .unavailable("headless (no menubar)") }
        if action == .stop, !(toneBusy && tone?.kind == .sweep) { return .idle }
        guard let chord = action.configured(in: config).flatMap(HotKeySpec.init) else {
            return .unavailable("not configured")
        }
        guard chord == requestedKeys[action], let state = registeredKeys[action] else {
            return .unavailable("registration pending")
        }
        return state
    }

    func performHotkey(_ action: HotKeyCenter.Action, chord: HotKeySpec) -> Result<JSONValue, EarqError> {
        do { return .success(try queue.sync { try pressHotkey(action, chord: chord) }) } catch let e as EarqError {
            // A queued Carbon event can outlive a config change or sweep. Ignore it.
            if e.code == "hotkey_unavailable" { return .success(.null) }
            return .failure(e)
        } catch { return .failure(EarqError("internal", "\(error)")) }
    }

    private func pressHotkey(_ action: HotKeyCenter.Action, chord: HotKeySpec? = nil) throws -> JSONValue {
        guard let current = action.configured(in: config).flatMap(HotKeySpec.init), chord == nil || chord == current
        else {
            throw EarqError("hotkey_unavailable", "hotkey is not configured for this chord")
        }
        let next: EarqState
        switch action {
        case .stop:
            guard toneBusy && tone?.kind == .sweep else { throw EarqError("hotkey_unavailable", "no active sweep") }
            return stopTone()
        case .toggle: next = config.state == .a ? .b : .a
        case .cycle: next = config.state == .a ? .b : config.state == .b ? .off : .a
        }
        return try use(["state": .string(next.rawValue)])
    }

    // MARK: IPC

    func handle(_ req: IPCRequest, _ ctx: IPCRequestContext) -> IPCResponse {
        do {
            let waiting =
                (req.method == "tone.sweep" || req.method == "tone.audition") && bool(req.params["wait"]) == true
            if waiting {
                // A usage error is reported as such even when another --wait holds the slot.
                try queue.sync {
                    _ =
                        try req.method == "tone.sweep"
                        ? startSweep(req.params, dryRun: true) : startAudition(req.params, dryRun: true)
                }
                guard ctx.admitWait() else {
                    throw EarqError("ipc_busy", "another tone --wait is already in progress")
                }
            }
            var result = try queue.sync { try dispatch(req.method, req.params) }
            if waiting, case .object(let o) = result, let rid = str(o["run_id"]) {
                result = try waitFor(rid, start: o, duration: num(o["duration_s"]) ?? Self.maxRunSeconds, ctx)
            }
            return .success(id: req.id, result)
        } catch let e as EarqError {
            return .failure(id: req.id, code: e.code, message: e.message)
        } catch {
            return .failure(id: req.id, code: "internal", message: "\(error)")
        }
    }

    /// `--wait`: block this connection (never the control queue) until the run ends, then return
    /// the start payload (planned duration and all) with the outcome and stops.
    /// Never reports success while the run is still active. A client that disconnects ends the
    /// wait, not the run.
    private func waitFor(
        _ runId: String, start: [String: JSONValue], duration: Double, _ ctx: IPCRequestContext
    ) throws -> JSONValue {
        let budget = min(duration, Self.maxRunSeconds) + Self.coldStartGrace + 5
        let deadline = uptime + budget
        while ProcessInfo.processInfo.systemUptime < deadline {
            if ctx.isCancelled {
                queue.sync { log(.info, "--wait for \(runId) ended: client disconnected; the run continues") }
                throw EarqError("canceled", "client disconnected")
            }
            if let r = queue.sync(execute: { () -> JSONValue? in
                guard let o = outcomes[runId] else { return nil }
                var out = start
                out["status"] = .string(o.text)
                out["stops"] = .array(marks.filter { $0.runId == runId }.map { jsonValue($0) })
                return .object(out)
            }) {
                return r
            }
            usleep(50_000)
        }
        throw EarqError("wait_timeout", "\(runId) is still running after \(fmt(budget)) s; poll earq tone status")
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
        var c = config; c.state = st
        try setStateConfig(c)
        return stateSummary()
    }

    private func setStateConfig(_ new: Config) throws {
        if new != config {
            try commit(new, retryIO: true)  // adopt clears stalled only after the write
        } else {
            stalled = false
            resetIOBackoff()
            reconcile()
            notify()
        }
    }

    private func checkProfile(_ name: String) throws {
        let p = try store.load(name)
        let chain = try makeChain(chainDesc(p), name: p.name)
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
        switch try Self.clearable(v, "headphone") {
        case nil:
            c.headphone = nil
        case let s?:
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
            switch try Self.clearable(v, "slot \(k)") {
            case nil: name = nil
            case let s?:
                let resolved = store.resolve(s, activeHeadphone: c.headphone)
                try checkProfile(resolved)
                name = resolved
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
            return publicConfig()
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
        if key == "headphone" {
            // Same per-headphone slot save/restore as `earq headphone`.
            _ = try headphoneCmd(["name": Self.coerce(value, like: .string(""))])
            return .object(["key": .string(key), "value": configValue(key), "saved": .bool(true)])
        }
        let new = try setting(key, to: value)
        if key == "state" {
            if new.state == .a && new.slots.a == nil || new.state == .b && new.slots.b == nil {
                throw EarqError("no_slot", "slot \(new.state.rawValue) is empty")
            }
            try setStateConfig(new)
        } else {
            if key == "slots.a", let n = new.slots.a { try checkProfile(n) }
            if key == "slots.b", let n = new.slots.b { try checkProfile(n) }
            if new != config { try commit(new) }
        }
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

    private var manualWatchdogTime: TimeInterval?

    private func debug(_ method: String, _ p: [String: JSONValue]) throws -> JSONValue {
        guard let sim = backend as? SimulatedBackend else {
            throw EarqError("unknown_method", "debug methods need --simulate")
        }
        switch method {
        case "debug.hotkey":
            switch str(p["action"]) {
            case "toggle": return try pressHotkey(.toggle)
            case "cycle": return try pressHotkey(.cycle)
            default: throw EarqError("usage", "action must be toggle|cycle")
            }
        case "debug.arm":
            // Same confirmation path as the menubar. Omitted route/generation means "confirm what
            // is current right now"; passing a captured token simulates a stale dialog.
            guard bool(p["armed"]) ?? true else { disarmTones(); return toneJSON() }
            guard let cur = arming.token else { throw EarqError("no_output", "no output route to arm") }
            let t = RouteArming.Token(
                route: str(p["route"]) ?? cur.route,
                generation: try int(p["generation"], "generation", 0...UInt64.max) ?? cur.generation)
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
            if bool(p["notify"]) ?? true { backendProcessesChanged() }
        case "debug.sleep": handleSleep()
        case "debug.wake": handleWake(delay: 0)
        case "debug.stall": sim.simulateStall()
        case "debug.first_callback": sim.setFirstCallbackHeld(bool(p["held"]) ?? true)
        case "debug.badbuffers": sim.setBadBuffers(bool(p["on"]) ?? true)
        case "debug.watchdog":
            guard sim.manualRender else { throw EarqError("usage", "stepping the watchdog requires manual rendering") }
            let ms = try int(p["advance_ms"], "advance_ms", 0...60_000) ?? 0
            let now = (manualWatchdogTime ?? lastBeatAt) + Double(ms) / 1000
            manualWatchdogTime = now
            checkWatchdog(ioStats(backend.io), now: now)
        case "debug.render":
            if let manual = bool(p["manual"]) {
                sim.setManualRender(manual)
                manualWatchdogTime = nil
                let st = ioStats(backend.io)
                lastBeat = st.heartbeat; lastRendered = st.rendered_cycles
                lastBeatAt = uptime; lastRenderedAt = lastBeatAt
            }
            if let frames = try int(p["frames"], "frames", 1...1_000_000) {
                return .object(["peak": .number(try sim.advanceFrames(frames))])
            }
        case "debug.iofail":
            sim.setIOFailures(
                start: try int(p["start"], "start", 0...1_000_000), startHeld: bool(p["start_held"]),
                stop: bool(p["stop"]), destroy: bool(p["destroy"]))
        case "debug.rebuild":
            // The aggregate dies and is rebuilt for the same UID and rate within one event.
            sim.killAggregate()
            backendFormatChanged()
        case "debug.tcc": sim.setTCC(denied: bool(p["denied"]) ?? true)
        default: throw EarqError("unknown_method", "unknown debug method \(method)")
        }
        return statusJSON()
    }
}

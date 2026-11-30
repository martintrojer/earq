import CryptoKit
import Foundation

// MARK: - Errors & paths

/// Structured error; the CLI prints it as `{"error": code, "message": ..., ...details}`.
public struct EarqError: Error, Equatable {
    public var code: String
    public var message: String
    public var details: [String: JSONValue]
    public init(_ code: String, _ message: String, details: [String: JSONValue] = [:]) {
        self.code = code; self.message = message; self.details = details
    }
}

public struct EarqPaths: Sendable {
    public var supportDir: URL
    public init(supportDir: URL? = nil) {
        if let s = supportDir {
            self.supportDir = s
        } else if let e = ProcessInfo.processInfo.environment["EARQ_SUPPORT_DIR"], !e.isEmpty {
            self.supportDir = URL(fileURLWithPath: e)
        } else {
            self.supportDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/earq")
        }
    }
    public var configURL: URL { supportDir.appendingPathComponent("config.json") }
    public var socketURL: URL { supportDir.appendingPathComponent("earqd.sock") }
    public var listenerURL: URL { supportDir.appendingPathComponent("listener.json") }

    public static func expand(_ p: String) -> String { (p as NSString).expandingTildeInPath }

    /// Loads config.json (defaults when missing). `~` is NOT expanded in the returned struct.
    public func loadConfig() throws -> Config {
        guard let data = try? Data(contentsOf: configURL) else { return Config() }
        do { return try JSONDecoder().decode(Config.self, from: data) } catch {
            throw EarqError("config_invalid", "config.json: \(error)")
        }
    }
    public func profilesDir(_ c: Config) -> URL {
        c.profiles.dir.map { URL(fileURLWithPath: Self.expand($0)) } ?? supportDir.appendingPathComponent("profiles")
    }
    public func cacheDir(_ c: Config) -> URL {
        c.autoeq.cacheDir.map { URL(fileURLWithPath: Self.expand($0)) }
            ?? supportDir.appendingPathComponent("autoeq-cache")
    }
}

// MARK: - Pure-Swift response math (RBJ biquads, evaluated analytically)

public enum EQMath {
    public static let referenceRate = 48000.0

    /// Relative stereo pink-noise power gain, dB, including preamp, enabled bands and tilt.
    /// Integrate at 512 log-frequency midpoints (equal input power per octave), 50 Hz to
    /// min(16 kHz, Nyquist). First-order 150 Hz high-pass and 6 kHz low-pass power weights
    /// de-emphasize the extremes; this is an estimate, not a listener calibration or LUFS.
    /// The DSP evaluates the same digital filters it renders, including sample-rate warping.
    public static func loudnessDb(_ descriptor: earq_chain_desc, sampleRate: Double = referenceRate) -> Double? {
        guard sampleRate.isFinite, (1000...768_000).contains(sampleRate) else { return nil }
        let count = 512
        let ratio = min(16_000, sampleRate / 2) / 50
        let hz = (0..<count).map { 50 * pow(ratio, (Double($0) + 0.5) / Double(count)) }
        var d = descriptor
        var left = Array(repeating: 0.0, count: count), right = left
        guard earq_dsp_eval_curve(&d, sampleRate, hz, count, &left, &right, nil) == EARQ_OK,
            let peak = (left + right).max(), peak.isFinite
        else { return nil }
        var power = 0.0, weights = 0.0
        for i in hz.indices {
            let f = hz[i]
            let w = 1 / ((1 + pow(150 / f, 2)) * (1 + pow(f / 6000, 2)))
            // Factor out the peak so even extreme valid chains cannot overflow the sum.
            power += w * (pow(10, (left[i] - peak) / 10) + pow(10, (right[i] - peak) / 10))
            weights += 2 * w
        }
        let db = peak + 10 * log10(power / weights)
        return db.isFinite ? db : nil
    }

    /// Tilt expressed as two shelves (total swing `db`, pivot 1 kHz; mid-excluded uses 200 Hz / 5 kHz).
    public static func tiltBands(_ t: Tilt) -> [Band] {
        guard t.db != 0 else { return [] }
        let (lo, hi) = t.excludeMid ? (200.0, 5000.0) : (1000.0, 1000.0)
        return [
            Band(id: "tilt-lo", type: .lowshelf, fcHz: lo, gainDb: -t.db / 2, q: 0.6),
            Band(id: "tilt-hi", type: .highshelf, fcHz: hi, gainDb: t.db / 2, q: 0.6),
        ]
    }

    /// |H| in dB of one band at `f`.
    public static func bandDb(_ b: Band, at f: Double, fs: Double = referenceRate) -> Double {
        guard b.enabled, b.fcHz > 0, b.fcHz < fs / 2, b.q > 0 else { return 0 }
        let A = pow(10, b.gainDb / 40)
        let w0 = 2 * Double.pi * b.fcHz / fs
        let cs = cos(w0), alpha = sin(w0) / (2 * b.q), sqA = A.squareRoot()
        var c: [Double]
        switch b.type {
        case .peak:
            c = [1 + alpha * A, -2 * cs, 1 - alpha * A, 1 + alpha / A, -2 * cs, 1 - alpha / A]
        case .lowshelf:
            c = [
                A * ((A + 1) - (A - 1) * cs + 2 * sqA * alpha), 2 * A * ((A - 1) - (A + 1) * cs),
                A * ((A + 1) - (A - 1) * cs - 2 * sqA * alpha),
                (A + 1) + (A - 1) * cs + 2 * sqA * alpha, -2 * ((A - 1) + (A + 1) * cs),
                (A + 1) + (A - 1) * cs - 2 * sqA * alpha,
            ]
        case .highshelf:
            c = [
                A * ((A + 1) + (A - 1) * cs + 2 * sqA * alpha), -2 * A * ((A - 1) + (A + 1) * cs),
                A * ((A + 1) + (A - 1) * cs - 2 * sqA * alpha),
                (A + 1) - (A - 1) * cs + 2 * sqA * alpha, 2 * ((A - 1) - (A + 1) * cs),
                (A + 1) - (A - 1) * cs - 2 * sqA * alpha,
            ]
        }
        let w = 2 * Double.pi * f / fs
        func mag2(_ x0: Double, _ x1: Double, _ x2: Double) -> Double {
            let re = x0 + x1 * cos(w) + x2 * cos(2 * w)
            let im = -(x1 * sin(w) + x2 * sin(2 * w))
            return re * re + im * im
        }
        return 10 * log10(mag2(c[0], c[1], c[2]) / mag2(c[3], c[4], c[5]))
    }

    public static func appliesTo(_ b: Band, left: Bool) -> Bool {
        b.channel == .both || (left ? b.channel == .left : b.channel == .right)
    }

    /// Combined response (bands + tilt, excluding preamp) for one channel.
    public static func responseDb(
        bands: [Band], tilt: Tilt = Tilt(), left: Bool, at f: Double,
        fs: Double = referenceRate
    ) -> Double {
        (bands.filter { appliesTo($0, left: left) } + tiltBands(tilt)).reduce(0) { $0 + bandDb($1, at: f, fs: fs) }
    }

    public static func logGrid(from lo: Double = 10, to hi: Double = 22000, points: Int = 1200) -> [Double] {
        (0..<points).map { lo * pow(hi / lo, Double($0) / Double(points - 1)) }
    }

    /// Peak of the combined response for one channel over the whole supported domain (1 Hz … Nyquist).
    /// Dense log grid + every band centre, then golden-section refinement around each local maximum.
    public static func peakDb(bands: [Band], tilt: Tilt = Tilt(), left: Bool, fs: Double = referenceRate) -> Double {
        let all = bands.filter { appliesTo($0, left: left) } + tiltBands(tilt)
        func h(_ f: Double) -> Double { all.reduce(0) { $0 + bandDb($1, at: f, fs: fs) } }
        let nyq = fs / 2
        let minFc = all.map(\.fcHz).filter { $0 > 0 }.min() ?? 1.0
        let lo = max(1e-3, min(1.0, minFc / 10.0))
        var fs_ = [0.0] + logGrid(from: lo, to: nyq, points: 3000)
        fs_ += all.map(\.fcHz).filter { $0 > 0 && $0 <= nyq }
        fs_.sort()
        let v = fs_.map(h)
        var best = v.max() ?? 0
        for i in fs_.indices {
            let l = i > 0 ? v[i - 1] : -Double.infinity, r = i < fs_.count - 1 ? v[i + 1] : -Double.infinity
            guard v[i] >= l, v[i] >= r else { continue }
            var a = fs_[max(0, i - 1)], b = fs_[min(fs_.count - 1, i + 1)]
            let g = (5.0.squareRoot() - 1) / 2
            for _ in 0..<40 {
                let c = b - g * (b - a), d = a + g * (b - a)
                if h(c) > h(d) { b = d } else { a = c }
            }
            best = max(best, h((a + b) / 2))
        }
        return best
    }

    /// max over both channels (dB). Negative when the profile only cuts.
    public static func peakDb(bands: [Band], tilt: Tilt = Tilt(), fs: Double = referenceRate) -> Double {
        max(peakDb(bands: bands, tilt: tilt, left: true, fs: fs), peakDb(bands: bands, tilt: tilt, left: false, fs: fs))
    }

    /// Steady-state attenuation `-max(peakL, peakR) - 1.0 dB`, never positive.
    public static func steadyStatePreamp(bands: [Band], tilt: Tilt = Tilt(), fs: Double = referenceRate) -> Double {
        min(0, -peakDb(bands: bands, tilt: tilt, fs: fs) - 1.0)
    }
}

/// Rate-independent limits of `earq_chain_validate` (see `earq_dsp.h`); `ProfileStore.dspAccepts`
/// checks the real validator, and tests keep these in step with it.
public enum DSPLimits {
    public static let q = 0.01...50.0
    public static let maxBandGainDb = 60.0
    public static let maxPreampDb = 120.0
    public static let maxTiltDb = 120.0
    /// fc / sample rate must be at least this.
    public static let minFcRatio = 1e-8
}

// MARK: - Store

public struct ProfileSummary: Codable, Equatable, Sendable {
    public var name: String
    public var rev: String
    public var locked: Bool
    public var preampDb: Double
    public var bands: Int
    public var source: String?
    enum CodingKeys: String, CodingKey { case name, rev, locked, bands, source; case preampDb = "preamp_db" }
}

public struct ProfileStore {
    public let dir: URL
    public init(dir: URL) { self.dir = dir }

    public static func validSegment(_ s: String) -> Bool {
        s.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil
    }
    /// Accepts either `<headphone>/<profile>` (nested) or `<profile>` (flat).
    public static func validName(_ n: String) -> Bool {
        let parts = n.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 1 || parts.count == 2 else { return false }
        return parts.allSatisfy(validSegment)
    }
    public static func splitName(_ n: String) -> (headphone: String?, profile: String) {
        let parts = n.split(separator: "/", maxSplits: 1).map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : (nil, n)
    }
    func url(_ name: String) throws -> URL {
        guard Self.validName(name) else {
            throw EarqError(
                "invalid_name",
                "profile name must be <name> or <headphone>/<name> matching [A-Za-z0-9][A-Za-z0-9._-]*: \(name)")
        }
        let parts = name.split(separator: "/").map(String.init)
        if parts.count == 2 {
            return dir.appendingPathComponent(parts[0]).appendingPathComponent("\(parts[1]).json")
        }
        return dir.appendingPathComponent("\(name).json")
    }

    /// Resolves a short profile name against `activeHeadphone` if `<headphone>/<name>` exists.
    public func resolve(_ raw: String, activeHeadphone: String?) -> String {
        if raw.contains("/") { return raw }
        if let h = activeHeadphone, exists("\(h)/\(raw)") { return "\(h)/\(raw)" }
        return raw
    }

    public func listHeadphones() -> [String] {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return items.filter { name in
            guard Self.validSegment(name) else { return false }
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path, isDirectory: &isDir)
                && isDir.boolValue
        }.sorted()
    }

    public func exists(_ name: String) -> Bool {
        guard let u = try? url(name) else { return false }
        return FileManager.default.fileExists(atPath: u.path)
    }

    public func load(_ name: String) throws -> Profile {
        let u = try url(name)
        guard let data = try? Data(contentsOf: u) else {
            throw EarqError("profile_not_found", "no profile named \(name)")
        }
        do {
            var p = try JSONDecoder().decode(Profile.self, from: data)
            p.rev = Self.computeRev(p)  // content hash, so hand edits can't hide behind a stale stored rev
            return p
        } catch { throw EarqError("profile_invalid", "\(name).json: \(error)") }
    }

    /// Serialises check-then-write across processes/threads with an flock on `<dir>/.lock`.
    func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The profiles dir is the user's git repo: keep the runtime lock file out of commits.
        let ignore = dir.appendingPathComponent(".gitignore")
        if !FileManager.default.fileExists(atPath: ignore.path) {
            try? Data(".lock\n".utf8).write(to: ignore, options: .atomic)
        }
        let fd = open(dir.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw EarqError("lock_failed", "cannot open profile lock: \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw EarqError("lock_failed", "flock failed") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    public func list(headphone: String? = nil) throws -> [ProfileSummary] {
        var names: [String] = []
        if let h = headphone {
            guard Self.validSegment(h) else { throw EarqError("invalid_name", "invalid headphone name: \(h)") }
            let sub = dir.appendingPathComponent(h)
            if let files = try? FileManager.default.contentsOfDirectory(atPath: sub.path) {
                names = files.filter { $0.hasSuffix(".json") }.sorted().map { "\(h)/\(String($0.dropLast(5)))" }
            }
        } else {
            for h in listHeadphones() {
                let sub = dir.appendingPathComponent(h)
                if let files = try? FileManager.default.contentsOfDirectory(atPath: sub.path) {
                    names += files.filter { $0.hasSuffix(".json") }.sorted().map { "\(h)/\(String($0.dropLast(5)))" }
                }
            }
            if let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                names += files.filter { $0.hasSuffix(".json") }.sorted().map { String($0.dropLast(5)) }
            }
        }
        return names.sorted().compactMap { n in
            guard let p = try? load(n) else { return nil }
            return ProfileSummary(
                name: n, rev: p.rev, locked: p.locked, preampDb: p.preampDb,
                bands: p.bands.count, source: p.source)
        }
    }

    public static func computeRev(_ p: Profile) -> String {
        var q = p; q.rev = ""
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: (try? e.encode(q)) ?? Data())
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// The profile as the DSP's chain descriptor (nil if it has more bands than a descriptor holds).
    public static func dspDescriptor(_ p: Profile, preampDb: Double? = nil) -> earq_chain_desc? {
        guard p.bands.count <= Int(EARQ_MAX_BANDS) else { return nil }
        var d = earq_chain_desc()
        d.preamp_db = preampDb ?? p.preampDb
        d.tilt_db = p.tilt.db
        d.tilt_exclude_mid = p.tilt.excludeMid
        d.band_count = UInt32(p.bands.count)
        withUnsafeMutableBytes(of: &d.bands) { raw in
            let out = raw.bindMemory(to: earq_band.self)
            for (i, b) in p.bands.enumerated() {
                let type: earq_band_type =
                    b.type == .peak ? EARQ_BAND_PEAK : b.type == .lowshelf ? EARQ_BAND_LOWSHELF : EARQ_BAND_HIGHSHELF
                let ch: earq_channel =
                    b.channel == .both ? EARQ_CH_BOTH : b.channel == .left ? EARQ_CH_LEFT : EARQ_CH_RIGHT
                out[i] = earq_band(
                    type: type, channel: ch, fc_hz: b.fcHz, gain_db: b.gainDb, q: b.q, enabled: b.enabled)
            }
        }
        return d
    }

    /// Whether the DSP itself accepts this profile at the reference rate (the daemon checks the live rate).
    public static func dspAccepts(_ p: Profile, rate: Double = EQMath.referenceRate) -> Bool {
        guard var d = dspDescriptor(p) else { return false }
        return earq_chain_validate(&d, rate) == EARQ_OK
    }

    /// Validates, assigns stable band ids, stamps `rev`.
    public static func normalize(_ p: Profile) throws -> Profile {
        var p = p
        guard validName(p.name) else { throw EarqError("invalid_name", "invalid profile name: \(p.name)") }
        guard p.preampDb.isFinite, abs(p.preampDb) <= DSPLimits.maxPreampDb else {
            throw EarqError("invalid_profile", "preamp_db must be finite and within ±\(fmt(DSPLimits.maxPreampDb))")
        }
        guard p.tilt.db.isFinite, abs(p.tilt.db) <= DSPLimits.maxTiltDb else {
            throw EarqError("invalid_profile", "tilt.db must be finite and within ±\(fmt(DSPLimits.maxTiltDb))")
        }
        var used = Set<String>()
        for b in p.bands {
            guard !b.id.isEmpty else { throw EarqError("invalid_profile", "band id must not be empty") }
            if !used.insert(b.id).inserted { throw EarqError("invalid_profile", "duplicate band id \(b.id)") }
        }
        let rate = EQMath.referenceRate
        for b in p.bands {
            guard b.fcHz.isFinite, b.fcHz / rate >= DSPLimits.minFcRatio, b.fcHz < rate / 2 else {
                throw EarqError(
                    "invalid_profile",
                    "band \(b.id): fc_hz must be in [\(DSPLimits.minFcRatio * rate), \(fmt(rate / 2)))")
            }
            guard b.gainDb.isFinite, abs(b.gainDb) <= maxGainDb else {
                throw EarqError("invalid_profile", "band \(b.id): gain_db must be finite and within ±\(fmt(maxGainDb))")
            }
            guard b.q.isFinite, DSPLimits.q.contains(b.q) else {
                throw EarqError(
                    "invalid_profile",
                    "band \(b.id): q must be in [\(fmt(DSPLimits.q.lowerBound)), \(fmt(DSPLimits.q.upperBound))]")
            }
        }
        for left in [true, false] where p.bands.filter({ EQMath.appliesTo($0, left: left) }).count > 64 {
            throw EarqError("invalid_profile", "more than 64 bands on one channel")
        }
        // the DSP is the final word: never save a profile the daemon cannot load
        guard dspAccepts(p) else {
            throw EarqError("invalid_profile", "profile is outside the DSP's limits at \(fmt(rate)) Hz")
        }
        p.rev = computeRev(p)
        return p
    }

    /// Band gain limit for stored profiles (stricter than the DSP's ±60 dB).
    public static let maxGainDb = 40.0

    /// Lenient parse of agent-supplied JSON: only `bands[].{type,fc_hz,gain_db,q}` are required.
    public static func parseInput(_ data: Data, name: String) throws -> Profile {
        guard var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw EarqError("invalid_json", "profile input must be a JSON object")
        }
        if let n = obj["name"] as? String, n != name {
            throw EarqError("invalid_profile", "name in JSON (\(n)) differs from argument (\(name))")
        }
        obj["name"] = name
        if obj["preamp_db"] == nil { obj["preamp_db"] = 0 }
        if obj["locked"] == nil { obj["locked"] = false }
        if obj["tilt"] == nil { obj["tilt"] = ["db": 0, "exclude_mid": false] }
        if var t = obj["tilt"] as? [String: Any] {
            if t["db"] == nil { t["db"] = 0 }; if t["exclude_mid"] == nil { t["exclude_mid"] = false }
            obj["tilt"] = t
        }
        obj["rev"] = ""
        var bands = (obj["bands"] as? [[String: Any]]) ?? []
        if obj["bands"] != nil && !(obj["bands"] is [[String: Any]]) {
            throw EarqError("invalid_profile", "bands must be an array of objects")
        }
        // Bands without an id get the next free b<n>; an explicit empty id is a mistake, not a request.
        var used = Set(bands.compactMap { $0["id"] as? String })
        if used.contains("") {
            throw EarqError("invalid_profile", "band id must not be empty (omit \"id\" to have one assigned)")
        }
        var next = 1
        for i in bands.indices {
            if bands[i]["id"] == nil {
                while used.contains("b\(next)") { next += 1 }
                bands[i]["id"] = "b\(next)"; used.insert("b\(next)")
            }
            if bands[i]["channel"] == nil { bands[i]["channel"] = "both" }
            if bands[i]["enabled"] == nil { bands[i]["enabled"] = true }
        }
        obj["bands"] = bands
        do {
            return try JSONDecoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: obj))
        } catch { throw EarqError("invalid_profile", "\(error)") }
    }

    /// Atomic write of an already-normalized profile.
    func write(_ p: Profile) throws {
        let dest = try url(p.name)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(p).write(to: dest, options: .atomic)  // temp file + rename
    }

    public struct ApplyResult { public var profile: Profile; public var previousRev: String?; public var changed: Bool }

    public func apply(name: String, json: Data, ifRev: String? = nil, unlock: Bool = false) throws -> ApplyResult {
        var p = try Self.parseInput(json, name: name)
        return try locked { try applyLocked(&p, name: name, ifRev: ifRev, unlock: unlock) }
    }

    private func applyLocked(_ p: inout Profile, name: String, ifRev: String?, unlock: Bool) throws -> ApplyResult {
        let existing = exists(name) ? try load(name) : nil
        if let ex = existing {
            if ex.locked && !unlock {
                throw EarqError("locked", "profile \(name) is locked; pass --unlock to modify")
            }
            if let want = ifRev, want != ex.rev {
                throw EarqError(
                    "rev_mismatch", "expected rev \(want) but profile is at \(ex.rev)",
                    details: ["current_rev": .string(ex.rev)])
            }
            // keep ids stable for bands whose id the caller omitted? New ids are assigned fresh.
        } else if let want = ifRev {
            throw EarqError("rev_mismatch", "expected rev \(want) but profile does not exist")
        }
        if p.source == nil { p.source = existing?.source }
        if p.hints == nil { p.hints = existing?.hints }
        p = try Self.normalize(p)
        try write(p)
        return ApplyResult(profile: p, previousRev: existing?.rev, changed: existing?.rev != p.rev)
    }

    /// Used by AutoEq import: overwrite guard + locked guard.
    public func create(_ profile: Profile, overwrite: Bool) throws -> Profile {
        try locked { try createLocked(profile, overwrite: overwrite) }
    }

    private func createLocked(_ profile: Profile, overwrite: Bool) throws -> Profile {
        if exists(profile.name) {
            let ex = try? load(profile.name)
            if ex?.locked == true { throw EarqError("locked", "profile \(profile.name) is locked") }
            if !overwrite { throw EarqError("profile_exists", "profile \(profile.name) exists; pass --overwrite") }
        }
        let p = try Self.normalize(profile)
        try write(p)
        return p
    }

    // MARK: curve

    public struct Curve {
        public var points: [(hz: Double, left: Double, right: Double)]
        public var peakLeft: Double, peakRight: Double
        public var peakBoostDb: Double
        public var steadyStatePreampDb: Double
        public var warning: String?
    }

    public static func curve(_ p: Profile, at freqs: [Double]) -> Curve {
        let pts = freqs.map { f in
            (
                hz: f, left: EQMath.responseDb(bands: p.bands, tilt: p.tilt, left: true, at: f),
                right: EQMath.responseDb(bands: p.bands, tilt: p.tilt, left: false, at: f)
            )
        }
        let pl = EQMath.peakDb(bands: p.bands, tilt: p.tilt, left: true)
        let pr = EQMath.peakDb(bands: p.bands, tilt: p.tilt, left: false)
        let boost = max(pl, pr, 0)
        let warn: String? =
            p.preampDb + max(pl, pr) > 0.0001
            ? "preamp_db (\(fmt(p.preampDb)) dB) does not cover peak boost (\(fmt(max(pl, pr))) dB): possible clipping"
            : nil
        return Curve(
            points: pts, peakLeft: pl, peakRight: pr, peakBoostDb: boost,
            steadyStatePreampDb: min(0, -max(pl, pr) - 1.0), warning: warn)
    }

    public static func parseHz(_ s: String) -> Double? {
        var t = s.lowercased().trimmingCharacters(in: .whitespaces)
        t = t.replacingOccurrences(of: "hz", with: "")
        var mult = 1.0
        if t.hasSuffix("k") { mult = 1000; t.removeLast() }
        guard let v = Double(t), v.isFinite, v > 0 else { return nil }
        let hz = v * mult
        guard hz.isFinite, hz > 0 else { return nil }
        return hz
    }
}

public func fmt(_ x: Double) -> String {
    var s = String(format: "%.3f", x)
    while s.contains(".") && (s.hasSuffix("0") || s.hasSuffix(".")) { s.removeLast() }
    return s == "-0" ? "0" : s
}

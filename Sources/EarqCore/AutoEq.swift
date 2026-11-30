import CryptoKit
import Foundation

public struct AutoEqFilter: Equatable, Sendable {
    public var n: Int
    public var on: Bool
    public var type: String  // PK LSC HSC LS HS
    public var fc: Double
    public var gain: Double
    public var q: Double?
}

public struct AutoEqParsed: Equatable, Sendable {
    public var preamp: Double?
    public var filters: [AutoEqFilter]
}

public struct AutoEqEntry: Codable, Equatable, Sendable {
    public var name: String
    public var measurer: String
    public var formFactor: String
    public var path: String  // decoded, relative to source, no leading "./"
    enum CodingKeys: String, CodingKey { case name, measurer, path; case formFactor = "form_factor" }
}

public enum AutoEq {
    public static let slope = 0.9

    // MARK: parse

    static let num = #"[-+]?\d+(?:\.\d+)?"#
    static let preampRe = try! NSRegularExpression(pattern: "^Preamp:\\s*(\(num))\\s*dB$")
    static let filterRe = try! NSRegularExpression(
        pattern:
            "^Filter\\s+(\\d+):\\s+(ON|OFF)\\s+(PK|LSC|HSC|LS|HS)\\s+Fc\\s+(\(num))\\s*Hz\\s+Gain\\s+(\(num))\\s*dB(?:\\s+Q\\s+(\(num)))?$"
    )

    public static func parse(_ text: String) throws -> AutoEqParsed {
        var out = AutoEqParsed(preamp: nil, filters: [])
        var problems: [JSONValue] = []
        func bad(_ n: Int, _ line: String, _ why: String) {
            problems.append(.object(["line": .number(Double(n)), "text": .string(line), "reason": .string(why)]))
        }
        for (i, raw) in text.components(separatedBy: "\n").enumerated() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let ln = i + 1
            if line.isEmpty { continue }
            let r = NSRange(line.startIndex..., in: line)
            func g(_ m: NSTextCheckingResult, _ k: Int) -> String? {
                Range(m.range(at: k), in: line).map { String(line[$0]) }
            }
            if let m = preampRe.firstMatch(in: line, range: r) {
                if out.preamp != nil {
                    bad(ln, line, "duplicate Preamp")
                } else {
                    if let v = Double(g(m, 1)!), v.isFinite {
                        out.preamp = v
                    } else {
                        bad(ln, line, "number out of range")
                    }
                }
            } else if let m = filterRe.firstMatch(in: line, range: r) {
                guard let n = Int(g(m, 1)!), let fc = Double(g(m, 4)!), let gain = Double(g(m, 5)!),
                    fc.isFinite, gain.isFinite, g(m, 6).map({ Double($0)?.isFinite ?? false }) ?? true
                else {
                    bad(ln, line, "number out of range"); continue
                }
                let f = AutoEqFilter(
                    n: n, on: g(m, 2) == "ON", type: g(m, 3)!,
                    fc: fc, gain: gain, q: g(m, 6).flatMap(Double.init))
                if f.fc <= 0 {
                    bad(ln, line, "Fc must be positive")
                } else if ["PK", "LSC", "HSC"].contains(f.type) && f.q == nil {
                    bad(ln, line, "\(f.type) requires Q")
                } else if ["LS", "HS"].contains(f.type) && f.q != nil {
                    bad(
                        ln, line,
                        "\(f.type) is a fixed-slope (S=\(slope)) shelf and does not take Q; use LSC/HSC for explicit Q")
                } else if let q = f.q, q <= 0 {
                    bad(ln, line, "Q must be positive")
                } else {
                    out.filters.append(f)
                }
            } else {
                bad(ln, line, "unsupported directive")
            }
        }
        if !problems.isEmpty {
            let first = problems[0]
            var msg = "unsupported ParametricEQ.txt content"
            if case .object(let o) = first, case .number(let l)? = o["line"], case .string(let r)? = o["reason"] {
                msg += " (line \(Int(l)): \(r)\(problems.count > 1 ? ", +\(problems.count - 1) more" : ""))"
            }
            throw EarqError("unsupported_directive", msg, details: ["lines": .array(problems)])
        }
        if out.filters.isEmpty && out.preamp == nil {
            throw EarqError("empty_input", "no Preamp or Filter lines found")
        }
        return out
    }

    // MARK: conversion

    /// RBJ: 1/Q = sqrt((A + 1/A)(1/S - 1) + 2), A = 10^(gain/40).
    public static func qForSlope(gainDb: Double, s: Double = slope) -> Double {
        let A = pow(10, gainDb / 40)
        return 1 / ((A + 1 / A) * (1 / s - 1) + 2).squareRoot()
    }

    /// APO LS/HS corner -> RBJ midpoint (Equalizer APO corner mode): the midpoint sits 10^(|g|/80/S)
    /// from the corner (above it for low shelves, below it for high shelves).
    public static func centerHz(corner: Double, gainDb: Double, low: Bool, s: Double = slope) -> Double {
        let k = pow(10, abs(gainDb) / 80 / s)
        return low ? corner * k : corner / k
    }

    public static func bands(from p: AutoEqParsed) -> [Band] {
        p.filters.enumerated().map { i, f in
            let id = "b\(i + 1)"
            switch f.type {
            case "PK": return Band(id: id, type: .peak, fcHz: f.fc, gainDb: f.gain, q: f.q!, enabled: f.on)
            case "LSC": return Band(id: id, type: .lowshelf, fcHz: f.fc, gainDb: f.gain, q: f.q!, enabled: f.on)
            case "HSC": return Band(id: id, type: .highshelf, fcHz: f.fc, gainDb: f.gain, q: f.q!, enabled: f.on)
            case "LS":
                return Band(
                    id: id, type: .lowshelf, fcHz: centerHz(corner: f.fc, gainDb: f.gain, low: true),
                    gainDb: f.gain, q: qForSlope(gainDb: f.gain), enabled: f.on)
            default:
                return Band(
                    id: id, type: .highshelf, fcHz: centerHz(corner: f.fc, gainDb: f.gain, low: false),
                    gainDb: f.gain, q: qForSlope(gainDb: f.gain), enabled: f.on)
            }
        }
    }

    public struct ImportResult { public var profile: Profile; public var upTo: JSONValue? }

    public static func makeProfile(name: String, parsed: AutoEqParsed, source: String, upTo: Double? = nil)
        -> ImportResult
    {
        let all = bands(from: parsed)
        guard let cut = upTo else {
            return ImportResult(
                profile: Profile(name: name, preampDb: parsed.preamp ?? 0, bands: all, source: source), upTo: nil)
        }
        let kept = all.filter { $0.fcHz <= cut }
        let dropped = all.filter { $0.fcHz > cut }
        let pre = EQMath.steadyStatePreamp(bands: kept)
        let nyq = EQMath.referenceRate / 2
        func range(_ bs: [Band], _ lo: Double, _ hi: Double) -> JSONValue {
            guard lo < hi else { return .null }  // empty range (e.g. cutoff at/above Nyquist)
            let r = EQMath.logGrid(from: lo, to: hi, points: 400).map { f in
                bs.reduce(0.0) { $0 + EQMath.bandDb($1, at: f) }
            }
            return .object([
                "from_hz": .number(lo), "to_hz": .number(hi),
                "max_db": .number(r.max() ?? 0), "min_db": .number(r.min() ?? 0),
            ])
        }
        let report: JSONValue = .object([
            "up_to_hz": .number(cut),
            "reference_rate_hz": .number(EQMath.referenceRate),
            "retained_bands": .array(kept.map { .string($0.id) }),
            "dropped_bands": .array(dropped.map { .string($0.id) }),
            "original_preamp_db": parsed.preamp.map { .number($0) } ?? .null,
            "preamp_db": .number(pre),
            "retained_response_above": range(kept, cut, nyq),
            "dropped_correction_below": range(dropped, min(20, cut / 2), min(cut, nyq)),
        ])
        return ImportResult(
            profile: Profile(
                name: name, preampDb: pre, bands: kept, source: source,
                hints: dropped.isEmpty ? nil : dropped), upTo: report)
    }

    // MARK: hints (measurement-guided scan plan)

    public struct Hint: Sendable {
        public var band: Band
        public var kind: FaultKind  // .peak (measured peak, cut) or .dip (measured dip, boost)
        public var fromHz: Double, toHz: Double
        public var score: Double
        public var audition: Band  // milder version of the measurement's own correction
    }

    /// Bandwidth in octaves of a peaking filter with quality `q` (RBJ definition).
    public static func bandwidthOctaves(q: Double) -> Double { 2 / log(2) * asinh(1 / (2 * q)) }

    /// Ranks narrow enabled peaking filters (Q >= minQ) as places to look; broad, disabled and shelf
    /// filters are skipped.
    public static func hints(
        _ p: Profile, minQ: Double = 2, max maxCount: Int = 4,
        range: ClosedRange<Double> = 800...16000
    ) -> (hints: [Hint], skipped: [Band]) {
        let all = p.hints ?? []
        var skipped: [Band] = []
        var cands: [Hint] = []
        for b in all {
            guard b.enabled, b.type == .peak, b.q >= minQ, range.contains(b.fcHz), b.gainDb != 0 else {
                skipped.append(b); continue
            }
            let half = Swift.max(0.35, bandwidthOctaves(q: b.q))
            let lo = Swift.max(range.lowerBound, b.fcHz / pow(2, half)),
                hi = Swift.min(range.upperBound, b.fcHz * pow(2, half))
            var aud = b
            aud.gainDb = (b.gainDb < 0 ? -1 : 1) * Swift.min(abs(b.gainDb), 3)
            cands.append(
                Hint(
                    band: b, kind: b.gainDb < 0 ? .peak : .dip, fromHz: lo, toHz: hi,
                    score: abs(b.gainDb) * Swift.min(b.q, 8), audition: aud))
        }
        cands.sort { $0.score > $1.score }
        var picked: [Hint] = []
        for c in cands where !picked.contains(where: { abs(log2($0.band.fcHz / c.band.fcHz)) < 1.0 / 3 }) {
            picked.append(c)
            if picked.count == maxCount { break }
        }
        return (picked.sorted { $0.band.fcHz < $1.band.fcHz }, skipped)
    }

    // MARK: export

    public struct Export { public var text: String; public var lossy: [String] }

    public static func lossyReasons(_ p: Profile) -> [String] {
        var r: [String] = []
        if p.tilt.db != 0 { r.append("tilt (\(fmt(p.tilt.db)) dB) cannot be represented") }
        let ch = p.bands.filter { $0.channel != .both }.map(\.id)
        if !ch.isEmpty { r.append("per-ear channel bands dropped: \(ch.joined(separator: ","))") }
        return r
    }

    /// Shortest decimal that round-trips the Double, never in exponent form (the grammar has none).
    static func exact(_ x: Double) throws -> String {
        var s = "\(x)"
        if s.contains("e") || s.contains("E") {
            s = String(format: "%.60f", x)
            while s.contains(".") && (s.hasSuffix("0") || s.hasSuffix(".")) { s.removeLast() }
        } else if s.hasSuffix(".0") {
            s.removeLast(2)
        }
        guard Double(s) == x else {
            throw EarqError("export_unrepresentable", "value \(x) cannot be written in ParametricEQ.txt without loss")
        }
        return s
    }

    public static func export(_ p: Profile, allowLossy: Bool) throws -> Export {
        let lossy = lossyReasons(p)
        if !lossy.isEmpty && !allowLossy {
            throw EarqError(
                "lossy_export", "export would lose information; pass --allow-lossy (or --flatten)",
                details: ["lossy": .array(lossy.map { .string($0) })])
        }
        var lines = ["Preamp: \(try exact(p.preampDb)) dB"]
        // the format has no channels: per-ear bands are dropped (listed in `lossy`), never widened to both ears
        let both = p.bands.filter { $0.channel == .both }
        for (i, b) in both.sorted(by: { $0.fcHz < $1.fcHz }).enumerated() {
            let t = b.type == .peak ? "PK" : b.type == .lowshelf ? "LSC" : "HSC"
            lines.append(
                "Filter \(i + 1): \(b.enabled ? "ON" : "OFF") \(t) Fc \(try exact(b.fcHz)) Hz Gain \(try exact(b.gainDb)) dB Q \(try exact(b.q))"
            )
        }
        return Export(text: lines.joined(separator: "\n") + "\n", lossy: lossy)
    }

    // MARK: index + fetch

    public static func shortHash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Network-first fetch of one URL with an on-disk copy at `cacheFile`; falls back to that copy offline.
    public static func fetchCached(
        _ url: String, cacheFile: URL?,
        download: (String) throws -> String = AutoEq.download
    ) throws -> String {
        do {
            let s = try download(url)
            if let cf = cacheFile {
                try? FileManager.default.createDirectory(
                    at: cf.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? s.write(to: cf, atomically: true, encoding: .utf8)
            }
            return s
        } catch {
            if let cf = cacheFile, let s = try? String(contentsOf: cf, encoding: .utf8) { return s }
            throw error
        }
    }

    /// Cache location for an explicit URL import.
    public static func urlCacheFile(_ url: String, cacheDir: URL?) -> URL? {
        cacheDir?.appendingPathComponent("urls").appendingPathComponent(shortHash(url) + ".txt")
    }

    public struct Source {
        public var base: String  // local dir or http(s) URL
        public var cacheDir: URL?
        public var download: (String) throws -> String
        public init(base: String, cacheDir: URL? = nil, download: @escaping (String) throws -> String = AutoEq.download)
        {
            self.base = base; self.cacheDir = cacheDir; self.download = download
        }
        var isURL: Bool { base.hasPrefix("http://") || base.hasPrefix("https://") }

        func fetch(_ rel: String) throws -> String {
            if !isURL {
                let u = URL(fileURLWithPath: EarqPaths.expand(base)).appendingPathComponent(rel)
                guard let s = try? String(contentsOf: u, encoding: .utf8) else {
                    throw EarqError("fetch_failed", "cannot read \(u.path)")
                }
                return s
            }
            let enc = rel.split(separator: "/").map { $0.addingPathComponent() }.joined(separator: "/")
            // cache is keyed by origin so a fork can never be served another origin's files
            let cacheFile = cacheDir?.appendingPathComponent(AutoEq.shortHash(base))
                .appendingPathComponent(rel.replacingOccurrences(of: "/", with: "__"))
            return try AutoEq.fetchCached(
                base.hasSuffix("/") ? base + enc : base + "/" + enc,
                cacheFile: cacheFile, download: download)
        }
    }

    public static func download(_ urlString: String) throws -> String {
        guard let url = URL(string: urlString) else { throw EarqError("fetch_failed", "bad URL \(urlString)") }
        var req = URLRequest(url: url); req.timeoutInterval = 20
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (Data?, URLResponse?, Error?) = (nil, nil, nil)
        URLSession.shared.dataTask(with: req) { d, r, e in
            result = (d, r, e); sem.signal()
        }.resume()
        sem.wait()
        if let e = result.2 { throw EarqError("fetch_failed", "\(urlString): \(e.localizedDescription)") }
        if let h = result.1 as? HTTPURLResponse, h.statusCode != 200 {
            throw EarqError("fetch_failed", "\(urlString): HTTP \(h.statusCode)")
        }
        guard let d = result.0, let s = String(data: d, encoding: .utf8) else {
            throw EarqError("fetch_failed", "\(urlString): not UTF-8")
        }
        return s
    }

    /// INDEX.md lines look like `- [Name](./measurer/form/Name) by measurer`; the link target may itself
    /// contain balanced parentheses, e.g. `Aero (ANC Off)`.
    public static func parseIndex(_ md: String) -> [AutoEqEntry] {
        var out: [AutoEqEntry] = []
        for line in md.components(separatedBy: "\n") {
            guard let open = line.range(of: "["), let mid = line.range(of: "](", range: open.upperBound..<line.endIndex)
            else { continue }
            var depth = 1
            var end: String.Index?
            var i = mid.upperBound
            while i < line.endIndex {
                if line[i] == "(" { depth += 1 } else if line[i] == ")" { depth -= 1; if depth == 0 { end = i; break } }
                i = line.index(after: i)
            }
            guard let close = end else { continue }
            let name = String(line[open.upperBound..<mid.lowerBound])
            let raw = String(line[mid.upperBound..<close])
            var path = raw.removingPercentEncoding ?? raw
            if path.hasPrefix("./") { path.removeFirst(2) }
            while path.hasSuffix("/") { path.removeLast() }
            let comps = path.split(separator: "/").map(String.init)
            guard comps.count >= 2 else { continue }
            let midc = comps.dropFirst().dropLast().joined(separator: " ").lowercased()
            let form =
                midc.contains("in-ear")
                ? "in-ear"
                : midc.contains("over-ear")
                    ? "over-ear"
                    : midc.contains("earbud") ? "earbud" : (comps.count >= 3 ? comps[1] : "")
            out.append(AutoEqEntry(name: name, measurer: comps[0], formFactor: form, path: path))
        }
        return out
    }

    public static func search(
        _ query: String, in entries: [AutoEqEntry], measurers: [String] = [],
        formFactor: String? = nil, measurer: String? = nil
    ) -> [AutoEqEntry] {
        let toks = query.lowercased().split(whereSeparator: { $0 == " " }).map(String.init)
        func rank(_ e: AutoEqEntry) -> Int {
            measurers.firstIndex { $0.lowercased() == e.measurer.lowercased() } ?? measurers.count
        }
        return entries.filter { e in
            let n = e.name.lowercased()
            return toks.allSatisfy { n.contains($0) }
                && (formFactor.map { e.formFactor.lowercased() == $0.lowercased() } ?? true)
                && (measurer.map { e.measurer.lowercased() == $0.lowercased() } ?? true)
        }.sorted { (rank($0), $0.name.count, $0.name, $0.measurer) < (rank($1), $1.name.count, $1.name, $1.measurer) }
    }

    public static func loadIndex(_ s: Source) throws -> [AutoEqEntry] { parseIndex(try s.fetch("INDEX.md")) }

    public static func fetchParametric(_ e: AutoEqEntry, from s: Source) throws -> String {
        let leaf = e.path.split(separator: "/").last.map(String.init) ?? e.name
        return try s.fetch("\(e.path)/\(leaf) ParametricEQ.txt")
    }

    /// Resolves a name query to exactly one entry, or throws `ambiguous` / `not_found`.
    public static func resolve(
        _ query: String, measurer: String?, entries: [AutoEqEntry], measurers: [String],
        formFactor: String?
    ) throws -> AutoEqEntry {
        let hits = search(query, in: entries, measurers: measurers, formFactor: formFactor, measurer: measurer)
        if hits.isEmpty { throw EarqError("not_found", "no AutoEq match for \"\(query)\"") }
        let exact = hits.filter { $0.name.lowercased() == query.lowercased() }
        let pick = exact.isEmpty ? hits : exact
        if pick.count == 1 { return pick[0] }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let choices = pick.prefix(25).compactMap { try? JSONDecoder().decode(JSONValue.self, from: enc.encode($0)) }
        throw EarqError(
            "ambiguous", "\(pick.count) matches for \"\(query)\"; pass --measurer or a more exact name",
            details: ["choices": .array(choices)])
    }
}

extension StringProtocol {
    fileprivate func addingPathComponent() -> String {
        String(self).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(self)
    }
}

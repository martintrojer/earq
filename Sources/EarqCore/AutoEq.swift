import Foundation

public struct AutoEqFilter: Equatable, Sendable {
    public var n: Int
    public var on: Bool
    public var type: String      // PK LSC HSC LS HS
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
    public var path: String        // decoded, relative to source, no leading "./"
    enum CodingKeys: String, CodingKey { case name, measurer, path; case formFactor = "form_factor" }
}

public enum AutoEq {
    public static let slope = 0.9

    // MARK: parse

    static let num = #"[-+]?\d+(?:\.\d+)?"#
    static let preampRe = try! NSRegularExpression(pattern: "^Preamp:\\s*(\(num))\\s*dB$")
    static let filterRe = try! NSRegularExpression(pattern:
        "^Filter\\s+(\\d+):\\s+(ON|OFF)\\s+(PK|LSC|HSC|LS|HS)\\s+Fc\\s+(\(num))\\s*Hz\\s+Gain\\s+(\(num))\\s*dB(?:\\s+Q\\s+(\(num)))?$")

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
                if out.preamp != nil { bad(ln, line, "duplicate Preamp") } else { out.preamp = Double(g(m, 1)!) }
            } else if let m = filterRe.firstMatch(in: line, range: r) {
                let f = AutoEqFilter(n: Int(g(m, 1)!)!, on: g(m, 2) == "ON", type: g(m, 3)!,
                                     fc: Double(g(m, 4)!)!, gain: Double(g(m, 5)!)!, q: g(m, 6).flatMap(Double.init))
                if f.fc <= 0 { bad(ln, line, "Fc must be positive") }
                else if ["PK", "LSC", "HSC"].contains(f.type) && f.q == nil { bad(ln, line, "\(f.type) requires Q") }
                else if let q = f.q, q <= 0 { bad(ln, line, "Q must be positive") }
                else { out.filters.append(f) }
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
        if out.filters.isEmpty && out.preamp == nil { throw EarqError("empty_input", "no Preamp or Filter lines found") }
        return out
    }

    // MARK: conversion

    /// RBJ: 1/Q = sqrt((A + 1/A)(1/S - 1) + 2), A = 10^(gain/40).
    public static func qForSlope(gainDb: Double, s: Double = slope) -> Double {
        let A = pow(10, gainDb / 40)
        return 1 / ((A + 1 / A) * (1 / s - 1) + 2).squareRoot()
    }

    /// APO LS/HS corner -> RBJ midpoint. Midpoint sits sqrt(A_total) = 10^(|g|/80) from the corner
    /// (above it for low shelves, below it for high shelves).
    public static func centerHz(corner: Double, gainDb: Double, low: Bool) -> Double {
        let k = pow(10, abs(gainDb) / 80)
        return low ? corner * k : corner / k
    }

    public static func bands(from p: AutoEqParsed) -> [Band] {
        p.filters.enumerated().map { i, f in
            let id = "b\(i + 1)"
            switch f.type {
            case "PK": return Band(id: id, type: .peak, fcHz: f.fc, gainDb: f.gain, q: f.q!, enabled: f.on)
            case "LSC": return Band(id: id, type: .lowshelf, fcHz: f.fc, gainDb: f.gain, q: f.q!, enabled: f.on)
            case "HSC": return Band(id: id, type: .highshelf, fcHz: f.fc, gainDb: f.gain, q: f.q!, enabled: f.on)
            case "LS": return Band(id: id, type: .lowshelf, fcHz: centerHz(corner: f.fc, gainDb: f.gain, low: true),
                                   gainDb: f.gain, q: qForSlope(gainDb: f.gain), enabled: f.on)
            default: return Band(id: id, type: .highshelf, fcHz: centerHz(corner: f.fc, gainDb: f.gain, low: false),
                                 gainDb: f.gain, q: qForSlope(gainDb: f.gain), enabled: f.on)
            }
        }
    }

    public struct ImportResult { public var profile: Profile; public var upTo: JSONValue? }

    public static func makeProfile(name: String, parsed: AutoEqParsed, source: String, upTo: Double? = nil) -> ImportResult {
        let all = bands(from: parsed)
        guard let cut = upTo else {
            return ImportResult(profile: Profile(name: name, preampDb: parsed.preamp ?? 0, bands: all, source: source), upTo: nil)
        }
        let kept = all.filter { $0.fcHz <= cut }
        let dropped = all.filter { $0.fcHz > cut }
        let pre = EQMath.steadyStatePreamp(bands: kept)
        func range(_ bs: [Band], _ lo: Double, _ hi: Double) -> JSONValue {
            let r = EQMath.logGrid(from: lo, to: hi, points: 400).map { f in bs.reduce(0.0) { $0 + EQMath.bandDb($1, at: f) } }
            return .object(["from_hz": .number(lo), "to_hz": .number(hi),
                            "max_db": .number(r.max() ?? 0), "min_db": .number(r.min() ?? 0)])
        }
        let report: JSONValue = .object([
            "up_to_hz": .number(cut),
            "reference_rate_hz": .number(EQMath.referenceRate),
            "retained_bands": .array(kept.map { .string($0.id) }),
            "dropped_bands": .array(dropped.map { .string($0.id) }),
            "original_preamp_db": parsed.preamp.map { .number($0) } ?? .null,
            "preamp_db": .number(pre),
            "retained_response_above": range(kept, cut, min(20000, EQMath.referenceRate / 2 - 1)),
            "dropped_correction_below": range(dropped, 20, cut),
        ])
        return ImportResult(profile: Profile(name: name, preampDb: pre, bands: kept, source: source), upTo: report)
    }

    // MARK: export

    public struct Export { public var text: String; public var lossy: [String] }

    public static func lossyReasons(_ p: Profile) -> [String] {
        var r: [String] = []
        if p.tilt.db != 0 { r.append("tilt (\(fmt(p.tilt.db)) dB) cannot be represented") }
        let ch = p.bands.filter { $0.channel != .both }.map(\.id)
        if !ch.isEmpty { r.append("per-ear channel bands: \(ch.joined(separator: ","))") }
        return r
    }

    public static func export(_ p: Profile, allowLossy: Bool) throws -> Export {
        let lossy = lossyReasons(p)
        if !lossy.isEmpty && !allowLossy {
            throw EarqError("lossy_export", "export would lose information; pass --allow-lossy (or --flatten)",
                            details: ["lossy": .array(lossy.map { .string($0) })])
        }
        var lines = ["Preamp: \(fmt(p.preampDb)) dB"]
        for (i, b) in p.bands.sorted(by: { $0.fcHz < $1.fcHz }).enumerated() {
            let t = b.type == .peak ? "PK" : b.type == .lowshelf ? "LSC" : "HSC"
            lines.append("Filter \(i + 1): \(b.enabled ? "ON" : "OFF") \(t) Fc \(fmt(b.fcHz)) Hz Gain \(fmt(b.gainDb)) dB Q \(fmt(b.q))")
        }
        return Export(text: lines.joined(separator: "\n") + "\n", lossy: lossy)
    }

    // MARK: index + fetch

    public struct Source {
        public var base: String            // local dir or http(s) URL
        public var cacheDir: URL?
        public init(base: String, cacheDir: URL? = nil) { self.base = base; self.cacheDir = cacheDir }
        var isURL: Bool { base.hasPrefix("http://") || base.hasPrefix("https://") }

        func fetch(_ rel: String) throws -> String {
            if !isURL {
                let u = URL(fileURLWithPath: EarqPaths.expand(base)).appendingPathComponent(rel)
                guard let s = try? String(contentsOf: u, encoding: .utf8) else {
                    throw EarqError("fetch_failed", "cannot read \(u.path)") }
                return s
            }
            let enc = rel.split(separator: "/").map { $0.addingPathComponent() }.joined(separator: "/")
            let cacheFile = cacheDir?.appendingPathComponent(rel.replacingOccurrences(of: "/", with: "__"))
            do {
                let s = try AutoEq.download(base.hasSuffix("/") ? base + enc : base + "/" + enc)
                if let cf = cacheFile {
                    try? FileManager.default.createDirectory(at: cf.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? s.write(to: cf, atomically: true, encoding: .utf8)
                }
                return s
            } catch {
                if let cf = cacheFile, let s = try? String(contentsOf: cf, encoding: .utf8) { return s }
                throw error
            }
        }
    }

    static func download(_ urlString: String) throws -> String {
        guard let url = URL(string: urlString) else { throw EarqError("fetch_failed", "bad URL \(urlString)") }
        var req = URLRequest(url: url); req.timeoutInterval = 20
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (Data?, URLResponse?, Error?) = (nil, nil, nil)
        URLSession.shared.dataTask(with: req) { d, r, e in result = (d, r, e); sem.signal() }.resume()
        sem.wait()
        if let e = result.2 { throw EarqError("fetch_failed", "\(urlString): \(e.localizedDescription)") }
        if let h = result.1 as? HTTPURLResponse, h.statusCode != 200 {
            throw EarqError("fetch_failed", "\(urlString): HTTP \(h.statusCode)") }
        guard let d = result.0, let s = String(data: d, encoding: .utf8) else {
            throw EarqError("fetch_failed", "\(urlString): not UTF-8") }
        return s
    }

    /// INDEX.md lines look like `- [Name](./measurer/form/Name) by measurer`.
    public static func parseIndex(_ md: String) -> [AutoEqEntry] {
        let re = try! NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)]+)\)"#)
        var out: [AutoEqEntry] = []
        for line in md.components(separatedBy: "\n") {
            guard let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let n = Range(m.range(at: 1), in: line), let p = Range(m.range(at: 2), in: line) else { continue }
            var path = String(line[p]).removingPercentEncoding ?? String(line[p])
            if path.hasPrefix("./") { path.removeFirst(2) }
            while path.hasSuffix("/") { path.removeLast() }
            let comps = path.split(separator: "/").map(String.init)
            guard comps.count >= 2 else { continue }
            let mid = comps.dropFirst().dropLast().joined(separator: " ").lowercased()
            let form = mid.contains("in-ear") ? "in-ear" : mid.contains("over-ear") ? "over-ear"
                : mid.contains("earbud") ? "earbud" : (comps.count >= 3 ? comps[1] : "")
            out.append(AutoEqEntry(name: String(line[n]), measurer: comps[0], formFactor: form, path: path))
        }
        return out
    }

    public static func search(_ query: String, in entries: [AutoEqEntry], measurers: [String] = [],
                              formFactor: String? = nil, measurer: String? = nil) -> [AutoEqEntry] {
        let toks = query.lowercased().split(whereSeparator: { $0 == " " }).map(String.init)
        func rank(_ e: AutoEqEntry) -> Int { measurers.firstIndex { $0.lowercased() == e.measurer.lowercased() } ?? measurers.count }
        return entries.filter { e in
            let n = e.name.lowercased()
            return toks.allSatisfy { n.contains($0) }
                && (formFactor.map { $0.isEmpty || e.formFactor.lowercased() == $0.lowercased() } ?? true)
                && (measurer.map { e.measurer.lowercased() == $0.lowercased() } ?? true)
        }.sorted { (rank($0), $0.name.count, $0.name, $0.measurer) < (rank($1), $1.name.count, $1.name, $1.measurer) }
    }

    public static func loadIndex(_ s: Source) throws -> [AutoEqEntry] { parseIndex(try s.fetch("INDEX.md")) }

    public static func fetchParametric(_ e: AutoEqEntry, from s: Source) throws -> String {
        let leaf = e.path.split(separator: "/").last.map(String.init) ?? e.name
        return try s.fetch("\(e.path)/\(leaf) ParametricEQ.txt")
    }

    /// Resolves a name query to exactly one entry, or throws `ambiguous` / `not_found`.
    public static func resolve(_ query: String, measurer: String?, entries: [AutoEqEntry], measurers: [String],
                               formFactor: String?) throws -> AutoEqEntry {
        let hits = search(query, in: entries, measurers: measurers, formFactor: formFactor, measurer: measurer)
        if hits.isEmpty { throw EarqError("not_found", "no AutoEq match for \"\(query)\"") }
        let exact = hits.filter { $0.name.lowercased() == query.lowercased() }
        let pick = exact.isEmpty ? hits : exact
        if pick.count == 1 { return pick[0] }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let choices = pick.prefix(25).compactMap { try? JSONDecoder().decode(JSONValue.self, from: enc.encode($0)) }
        throw EarqError("ambiguous", "\(pick.count) matches for \"\(query)\"; pass --measurer or a more exact name",
                        details: ["choices": .array(choices)])
    }
}

private extension StringProtocol {
    func addingPathComponent() -> String { String(self).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(self) }
}

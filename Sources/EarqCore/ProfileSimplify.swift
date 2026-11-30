import Foundation

struct ProfileMerge: Encodable {
    let inputs: [Band]
    let output: Band
    let maxErrorDb: Double

    enum CodingKeys: String, CodingKey { case inputs, output; case maxErrorDb = "max_error_db" }
}

extension ProfileStore {
    /// Each pair is fitted in isolation. Sum its maximum error into each affected ear's
    /// budget, so repeated merges cannot drift beyond the requested whole-profile tolerance.
    static func simplify(_ profile: inout Profile, maxError: Double, withinOctaves: Double) -> [ProfileMerge] {
        var merges: [ProfileMerge] = []
        var leftError = 0.0, rightError = 0.0
        var i = 0
        while i + 1 < profile.bands.count {
            let order = profile.bands.indices.sorted {
                let a = profile.bands[$0].fcHz, b = profile.bands[$1].fcHz
                return a == b ? $0 < $1 : a < b
            }
            let a = profile.bands[order[i]], b = profile.bands[order[i + 1]]
            let left = EQMath.appliesTo(a, left: true), right = EQMath.appliesTo(a, left: false)
            let spent = max(left ? leftError : 0, right ? rightError : 0)
            guard a.enabled, b.enabled, a.type == b.type, a.channel == b.channel,
                log2(b.fcHz / a.fcHz) <= withinOctaves, spent < maxError
            else { i += 1; continue }
            let merge = fitPair(a, b)
            guard spent + merge.maxErrorDb <= maxError else { i += 1; continue }
            if left { leftError += merge.maxErrorDb }
            if right { rightError += merge.maxErrorDb }
            profile.bands[order[i]] = merge.output
            profile.bands.remove(at: order[i + 1])
            merges.append(merge)
            i = max(0, i - 1)
        }
        return merges
    }

    private static func fitPair(_ a: Band, _ b: Band) -> ProfileMerge {
        // Fit on a global log grid plus a denser local grid near the filters (important at high Q).
        let localStart = min(20_000, max(20, a.fcHz / 1.5)), localEnd = min(20_000, max(20, b.fcHz * 1.5))
        func target(_ f: Double) -> Double { EQMath.bandDb(a, at: f) + EQMath.bandDb(b, at: f) }
        let grid =
            EQMath.logGrid(from: 20, to: 20_000, points: 240)
            + EQMath.logGrid(from: localStart, to: localEnd, points: 240)
            + [a.fcHz, b.fcHz].filter { (20...20_000).contains($0) }
        let samples = grid.map { ($0, target($0)) }
        var best = a, bestError = Double.infinity
        let lo = log2(a.fcHz), hi = log2(b.fcHz)
        func consider(_ logFc: Double, _ gain: Double, _ logQ: Double) {
            var fit = a
            fit.fcHz = min(b.fcHz, max(a.fcHz, pow(2, logFc)))
            fit.q = min(DSPLimits.q.upperBound, max(DSPLimits.q.lowerBound, pow(2, logQ)))
            fit.gainDb = min(maxGainDb, max(-maxGainDb, gain))
            var error = 0.0
            for (f, expected) in samples {
                error = max(error, abs(EQMath.bandDb(fit, at: f) - expected))
                if error >= bestError { return }
            }
            best = fit; bestError = error
        }
        for i in 0...6 {
            let x = lo + (hi - lo) * Double(i) / 6
            let gain = a.type == .peak ? target(pow(2, x)) : a.gainDb + b.gainDb
            for q in stride(from: -6.0, through: 6, by: 1) {
                for g in [0, gain * 0.75, gain, gain * 1.25] { consider(x, g, q) }
            }
        }
        var stepFc = (hi - lo) / 6, stepGain = max(1, bestError), stepQ = 0.5
        for _ in 0..<12 {
            let x = log2(best.fcHz), g = best.gainDb, q = log2(best.q)
            for dx in [-stepFc, 0, stepFc] {
                for dg in [-stepGain, 0, stepGain] {
                    for dq in [-stepQ, 0, stepQ] where dx != 0 || dg != 0 || dq != 0 {
                        consider(x + dx, g + dg, q + dq)
                    }
                }
            }
            stepFc *= 0.65; stepGain *= 0.65; stepQ *= 0.65
        }

        // Validate on a denser grid and refine each sampled local maximum rather than
        // reporting the (optimistic) error on the fitting samples.
        let validation =
            (EQMath.logGrid(from: 20, to: 20_000, points: 2400)
            + EQMath.logGrid(from: localStart, to: localEnd, points: 1200)
            + [a.fcHz, b.fcHz, best.fcHz].filter { (20...20_000).contains($0) }).sorted()
        func error(_ f: Double) -> Double { abs(target(f) - EQMath.bandDb(best, at: f)) }
        let errors = validation.map(error)
        var worst = errors.max() ?? 0
        for i in 1..<(errors.count - 1)
        where errors[i] > errors[i - 1] && errors[i] >= errors[i + 1] && errors[i] >= worst * 0.9 {
            var lo = validation[i - 1], hi = validation[i + 1]
            for _ in 0..<20 {
                let c = (2 * lo + hi) / 3, d = (lo + 2 * hi) / 3
                if error(c) < error(d) { lo = c } else { hi = d }
            }
            worst = max(worst, error((lo + hi) / 2))
        }
        return ProfileMerge(inputs: [a, b], output: best, maxErrorDb: worst)
    }
}

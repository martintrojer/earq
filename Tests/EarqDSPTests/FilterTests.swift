import Darwin
import Testing
import earq_dsp

struct DSP {
    let e: OpaquePointer
    let rate: Double
    init(_ rate: Double = 48_000, frames: UInt32 = 512) throws {
        self.rate = rate
        e = try #require(earq_engine_create(rate, frames))
    }
    func publish(_ description: earq_chain_desc, slot: UInt32 = 0) throws {
        var description = description
        let c = try #require(earq_chain_create(&description, rate))
        let status = earq_engine_publish(e, slot, c)
        if status != EARQ_OK { earq_chain_destroy(c) }
        try #require(status == EARQ_OK)
    }
    func render(
        _ count: Int, left: [Float]? = nil, right: [Float]? = nil,
        block: Int = 512
    ) -> ([Float], [Float]) {
        var l = [Float](repeating: .nan, count: count), r = l
        (left ?? []).withUnsafeBufferPointer { inputL in
            (right ?? []).withUnsafeBufferPointer { inputR in
                l.withUnsafeMutableBufferPointer { outputL in
                    r.withUnsafeMutableBufferPointer { outputR in
                        for i in stride(from: 0, to: count, by: block) {
                            earq_engine_render(
                                e, left == nil ? nil : inputL.baseAddress! + i,
                                right == nil ? nil : inputR.baseAddress! + i,
                                outputL.baseAddress! + i, outputR.baseAddress! + i,
                                UInt32(min(block, count - i)))
                        }
                    }
                }
            }
        }
        return (l, r)
    }
}

func band(
    _ type: earq_band_type = EARQ_BAND_PEAK, _ hz: Double = 1000, _ db: Double = 6,
    _ q: Double = 1, _ channel: earq_channel = EARQ_CH_BOTH
) -> earq_band {
    earq_band(type: type, channel: channel, fc_hz: hz, gain_db: db, q: q, enabled: true)
}

func chain(
    _ bands: [earq_band] = [], preamp: Double = 0, tilt: Double = 0,
    excludeMid: Bool = false
) -> earq_chain_desc {
    var d = earq_chain_desc()
    d.band_count = UInt32(bands.count)
    d.preamp_db = preamp
    d.tilt_db = tilt
    d.tilt_exclude_mid = excludeMid
    withUnsafeMutableBytes(of: &d.bands) { raw in
        let target = raw.bindMemory(to: earq_band.self)
        for (i, band) in bands.enumerated() { target[i] = band }
    }
    return d
}

private func rbjImpulse(_ b: earq_band, _ rate: Double, _ frames: Int) -> [Float] {
    // Independent RBJ cookbook biquad in direct form I, not a second SVF.
    let a = pow(10, b.gain_db / 40), w = 2 * Double.pi * b.fc_hz / rate
    let c = cos(w), alpha = sin(w) / (2 * b.q), beta = 2 * sqrt(a) * alpha
    let n: (Double, Double, Double), d: (Double, Double, Double)
    switch b.type {
    case EARQ_BAND_LOWSHELF:
        n = (
            a * ((a + 1) - (a - 1) * c + beta), 2 * a * ((a - 1) - (a + 1) * c),
            a * ((a + 1) - (a - 1) * c - beta)
        )
        d = (
            (a + 1) + (a - 1) * c + beta, -2 * ((a - 1) + (a + 1) * c),
            (a + 1) + (a - 1) * c - beta
        )
    case EARQ_BAND_HIGHSHELF:
        n = (
            a * ((a + 1) + (a - 1) * c + beta), -2 * a * ((a - 1) + (a + 1) * c),
            a * ((a + 1) + (a - 1) * c - beta)
        )
        d = (
            (a + 1) - (a - 1) * c + beta, 2 * ((a - 1) - (a + 1) * c),
            (a + 1) - (a - 1) * c - beta
        )
    default:
        n = (1 + alpha * a, -2 * c, 1 - alpha * a)
        d = (1 + alpha / a, -2 * c, 1 - alpha / a)
    }
    var y1 = 0.0, y2 = 0.0
    return (0..<frames).map { i in
        let x = i == 0 ? n.0 : i == 1 ? n.1 : i == 2 ? n.2 : 0
        let y = (0.1 * x - d.1 * y1 - d.2 * y2) / d.0
        y2 = y1; y1 = y
        return Float(y)
    }
}

@Test(arguments: [EARQ_BAND_PEAK, EARQ_BAND_LOWSHELF, EARQ_BAND_HIGHSHELF])
func impulseMatchesRBJMagnitudeAndPhase(_ type: earq_band_type) throws {
    for (rate, frequency, gain) in [(192_000.0, 30.0, 12.0), (44_100.0, 19_000.0, -12.0)] {
        let dsp = try DSP(rate)
        defer { earq_engine_destroy(dsp.e) }
        let b = band(type, frequency, gain, 4, EARQ_CH_LEFT)
        try dsp.publish(chain([b]))
        try #require(earq_engine_set_state(dsp.e, 0, 0) == EARQ_OK)
        var impulse = [Float](repeating: 0, count: 12_000)
        impulse[0] = 0.1
        let (actual, right) = dsp.render(impulse.count, left: impulse, right: impulse)
        let expected = rbjImpulse(b, rate, impulse.count)
        #expect(zip(actual, expected).map { abs($0 - $1) }.max()! < 2e-7)
        #expect(right == impulse)
    }
}

@Test func stereoCurvesCombineBandsPreampAndTilt() throws {
    var d = chain(
        [
            band(EARQ_BAND_PEAK, 777.123, 7, 50, EARQ_CH_LEFT),
            band(EARQ_BAND_PEAK, 777.123, 3, 50),
        ], preamp: -2)
    let frequencies = [0.0, 777.123, 24_000]
    var l = [Double](repeating: 0, count: 3), r = l, peak = 0.0
    let result = earq_dsp_eval_curve(&d, 48_000, frequencies, 3, &l, &r, &peak)
    #expect(result == EARQ_OK)
    #expect(abs(l[1] - 8) < 1e-10)
    #expect(abs(r[1] - 1) < 1e-10)
    #expect(abs(peak - 8) < 1e-7)
    #expect(abs(l[0] + 2) < 1e-10 && abs(l[2] + 2) < 1e-10)
    #expect(abs(earq_curve_peak_db(&d, EARQ_CH_RIGHT, 48_000) - 1) < 1e-7)
    #expect(earq_curve_db(&d, EARQ_CH_BOTH, 25_000, 48_000).isNaN)
    d = chain(tilt: 8)
    #expect(abs(earq_curve_db(&d, EARQ_CH_LEFT, 0, 48_000) + 4) < 1e-10)
    #expect(abs(earq_curve_db(&d, EARQ_CH_LEFT, 1000, 48_000)) < 1e-10)
    #expect(abs(earq_curve_db(&d, EARQ_CH_LEFT, 24_000, 48_000) - 4) < 1e-10)
    d.tilt_exclude_mid = true
    #expect(abs(earq_curve_db(&d, EARQ_CH_LEFT, 1000, 48_000)) < 0.03)
    #expect(abs(earq_curve_db(&d, EARQ_CH_LEFT, 200, 48_000) + 2) < 0.02)
    #expect(abs(earq_curve_db(&d, EARQ_CH_LEFT, 5000, 48_000) - 2) < 0.02)
}

@Test func validationRejectsInvalidNumbersAndCountsChannelsIndependently() {
    let left = band(EARQ_BAND_PEAK, 100, 2, 1, EARQ_CH_LEFT)
    let right = band(EARQ_BAND_PEAK, 200, 1, 2, EARQ_CH_RIGHT)
    var d = chain(Array(repeating: left, count: 64) + Array(repeating: right, count: 64), tilt: 2)
    #expect(earq_chain_validate(&d, 48_000) == EARQ_OK)
    d = chain(Array(repeating: left, count: 64) + [band()])
    #expect(earq_chain_validate(&d, 48_000) == EARQ_ERR_INVALID)
    for invalid in [
        band(EARQ_BAND_PEAK, 24_000), band(EARQ_BAND_PEAK, .nan),
        band(EARQ_BAND_PEAK, 0), band(EARQ_BAND_PEAK, 1000, .infinity),
        band(EARQ_BAND_PEAK, 1000, 2, 0), band(EARQ_BAND_PEAK, 1000, 2, 50.1),
    ] {
        d = chain([invalid])
        #expect(earq_chain_validate(&d, 48_000) == EARQ_ERR_INVALID)
    }
    d = chain(preamp: .nan)
    #expect(earq_chain_validate(&d, 48_000) == EARQ_ERR_INVALID)
    d = chain()
    #expect(earq_chain_validate(&d, .infinity) == EARQ_ERR_INVALID)
}

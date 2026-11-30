import Darwin
import Testing
import earq_dsp

private func sweep(
    _ signal: earq_signal = EARQ_SIG_SINE, from: Double = 1000,
    to: Double = 1000, level: Double = -45,
    base: earq_tone_base = EARQ_TONE_BASE_OFF
) -> earq_sweep_params {
    earq_sweep_params(
        signal: signal, channel: EARQ_CH_BOTH, from_hz: from,
        to_hz: to, octaves_per_second: 1, level_dbfs: level,
        hold_silence: false, base: base, pulsed: false, loops: 1, has_inject: false, inject: earq_band())
}

private func audition(
    _ candidate: earq_band? = nil, vs: earq_band? = nil,
    order: earq_audition_order = EARQ_ORDER_AB, signal: earq_signal = EARQ_SIG_SINE,
    channel: earq_audition_channel = EARQ_AUD_CH_BOTH
) -> earq_audition_params {
    earq_audition_params(
        at_hz: 1000, has_band_a: candidate != nil, band_a: candidate ?? band(),
        has_band_b: vs != nil, band_b: vs ?? band(), order: order, channel: channel,
        signal: signal, width_octaves: 0, level_dbfs: -45, hold_silence: false,
        base: EARQ_TONE_BASE_OFF, pulsed: false, burst_seconds: 0)
}

private func rms(_ data: ArraySlice<Float>) -> Double {
    sqrt(data.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(data.count))
}

@Test(arguments: [false, true])
func sweepSamplesAndMarksFollowRenderedClock(_ downward: Bool) throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    let from = downward ? 1000.0 : 500.0, to = downward ? 500.0 : 1000.0
    var p = sweep(from: from, to: to)
    p.channel = EARQ_CH_RIGHT
    try #require(earq_tone_start_sweep(dsp.e, &p, 42) == EARQ_OK)
    #expect(earq_tone_active(dsp.e))
    var mark = earq_mark()
    #expect(earq_tone_mark_at(dsp.e, true, &mark) == EARQ_ERR_INVALID)
    let (l, r) = dsp.render(2001, block: 137)
    #expect(l.allSatisfy { $0 == 0 })
    #expect(r[0] == 0 && abs(r[10]) < 0.0002 && abs(r[1000]) > 0.001)
    try #require(earq_tone_mark_at(dsp.e, true, &mark) == EARQ_OK)
    #expect(mark.run_id == 42 && mark.is_peak && mark.timestamp_ms == 250)
    #expect(abs(mark.raw_hz - from * exp2(downward ? -0.25 : 0.25)) < 1e-9)
    #expect(earq_tone_current_hz(dsp.e) == mark.raw_hz)
    var second = 0.0
    #expect(earq_tone_mark(dsp.e, false, &second) == EARQ_OK && second == mark.raw_hz)
    _ = dsp.render(5999)
    #expect(earq_tone_active(dsp.e))
    let last = dsp.render(4).1
    #expect(last == [0, 0, 0, 0])
    #expect(!earq_tone_active(dsp.e))
    #expect(earq_tone_mark_at(dsp.e, true, &mark) == EARQ_ERR_INVALID)
    #expect(earq_tone_current_hz(dsp.e) == 0)
}

@Test func auditionReplaysIdenticalNoiseAcrossCandidatesRunsAndBlocks() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    var p = audition(
        band(EARQ_BAND_PEAK, 1000, 0), order: EARQ_ORDER_ABAB,
        signal: EARQ_SIG_PINK_THIRD)
    p.width_octaves = 0.67
    try #require(earq_tone_start_audition(dsp.e, &p, 1) == EARQ_OK)
    let burst = 20_000, gap = 3200, total = 4 * burst + 3 * gap
    let a = dsp.render(total + 32, block: 433).0
    #expect(!earq_tone_active(dsp.e))
    #expect(rms(a[400..<19_600]) > 0.004)
    for n in 0..<4 {
        let start = n * (burst + gap), end = start + burst
        #expect(a[start] == 0 && a[end - 1] == 0)
        #expect(a[start..<end] == a[0..<burst])
        #expect(a[end..<min(end + gap, a.count)].allSatisfy { $0 == 0 })
    }
    try #require(earq_tone_start_audition(dsp.e, &p, 2) == EARQ_OK)
    #expect(dsp.render(a.count, block: 73).0 == a)
}

@Test func bracketBAComparesCandidatesWithoutChangingBaselineGain() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    var p = audition(
        band(EARQ_BAND_PEAK, 1000, -6), vs: band(EARQ_BAND_PEAK, 1000, 6),
        order: EARQ_ORDER_BA)
    try #require(earq_tone_start_audition(dsp.e, &p, 3) == EARQ_OK)
    let data = dsp.render(43_200).0
    let first = rms(data[4000..<16_000]), second = rms(data[27_200..<39_200])
    #expect(abs(20 * log10(first / second) - 12) < 1e-5)
    p.has_band_b = false
    try #require(earq_tone_start_audition(dsp.e, &p, 4) == EARQ_OK)
    let offVsOn = dsp.render(43_200).0
    #expect(offVsOn[0..<20_000] == data[23_200..<43_200])  // BA = cut, then flat
    #expect(abs(20 * log10(rms(offVsOn[27_200..<39_200])) + 45) < 1e-5)
}

@Test func alternateEarsReplayNoiseAndHoldSilenceUntilStopped() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    var p = audition(signal: EARQ_SIG_PINK_THIRD, channel: EARQ_AUD_CH_ALT_LR)
    p.hold_silence = true
    try #require(earq_tone_start_audition(dsp.e, &p, 4) == EARQ_OK)
    let input = [Float](repeating: 0.5, count: 26_500)
    let (l, r) = dsp.render(input.count, left: input, right: input)
    let ramp = 80  // music ramps out over 10 ms before the first tone sample
    #expect(l[0] == 0.5 && r[0] == 0.5 && l[ramp - 1] > 0 && l[ramp - 1] < 0.01)
    #expect(l[ramp..<ramp + 12_000] == r[ramp + 14_400..<ramp + 26_400])
    #expect(rms(l[400..<11_600]) > 0.004)
    #expect(l[(ramp + 12_000)...].allSatisfy { $0 == 0 })
    #expect(r[ramp..<ramp + 14_400].allSatisfy { $0 == 0 } && r[(ramp + 26_400)...].allSatisfy { $0 == 0 })
    #expect(!earq_tone_active(dsp.e))
    try #require(earq_tone_stop(dsp.e) == EARQ_OK)
    let back = dsp.render(100, left: input).0  // hold released: music ramps back in
    #expect(back[0] > 0 && back[0] < 0.01 && back[(ramp - 1)...].allSatisfy { $0 == 0.5 })
}

@Test func stopCancelsUnrenderedRunButNotALaterStart() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    var p = sweep()
    p.hold_silence = true
    let input = [Float](repeating: 0.125, count: 512)
    try #require(earq_tone_start_sweep(dsp.e, &p, 11) == EARQ_OK)
    try #require(earq_tone_stop(dsp.e) == EARQ_OK)
    #expect(!earq_tone_active(dsp.e))
    #expect(dsp.render(512, left: input).0 == input)
    try #require(earq_tone_start_sweep(dsp.e, &p, 11) == EARQ_OK)
    let output = dsp.render(512, left: input).0
    #expect(earq_tone_active(dsp.e))
    #expect(rms(output[400...]) > 0.004)
    #expect(zip(output[..<80], output[1..<80]).allSatisfy { $0 > $1 })  // music ramps out first
    #expect(output[80...].max()! < 0.01)
}

@Test func replacingToneFadesItsLimitedWaveformThenStartsTheLatestRun() throws {
    let dsp = try DSP(8000), reference = try DSP(8000)
    defer { earq_engine_destroy(dsp.e); earq_engine_destroy(reference.e) }
    var old = sweep(level: -20)
    for engine in [dsp, reference] {
        try #require(earq_tone_start_sweep(engine.e, &old, 1) == EARQ_OK)
        _ = engine.render(403)  // next sample remains near the positive ceiling
    }
    var new = sweep(from: 700, to: 700)
    try #require(earq_tone_start_sweep(dsp.e, &new, 2) == EARQ_OK)
    let first = dsp.render(150, block: 79).0
    var mark = earq_mark()
    #expect(earq_tone_mark_at(dsp.e, true, &mark) == EARQ_ERR_INVALID)
    new.from_hz = 600; new.to_hz = 600
    try #require(earq_tone_start_sweep(dsp.e, &new, 3) == EARQ_OK)
    let next = dsp.render(480, block: 113).0
    let tail = first + Array(next.prefix(250))
    let original = reference.render(400).0
    let error = zip(tail, original).enumerated().map { i, pair in
        abs(pair.0 - pair.1 * Float(399 - i) / 399)
    }.max()!
    #expect(error < 1e-7)
    try #require(earq_tone_stop(reference.e) == EARQ_OK)
    try #require(earq_tone_start_sweep(reference.e, &new, 3) == EARQ_OK)
    let restarted = Array(next.dropFirst(250)) == reference.render(230, block: 17).0
    #expect(restarted)
    try #require(earq_tone_mark_at(dsp.e, true, &mark) == EARQ_OK)
    #expect(mark.run_id == 3 && mark.raw_hz == 600 && mark.timestamp_ms == 28.625)

    try #require(earq_tone_start_sweep(dsp.e, &old, 4) == EARQ_OK)
    _ = dsp.render(10)  // begin another handoff, then emergency-stop both runs
    try #require(earq_tone_stop(dsp.e) == EARQ_OK)
    #expect(dsp.render(512).0.allSatisfy { $0 == 0 })
    #expect(!earq_tone_active(dsp.e))
}

@Test func selectedToneBaseIsPinnedAndDoesNotChangeMusicPreset() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain(preamp: -6))
    try dsp.publish(chain(preamp: 12), slot: 1)
    try #require(earq_engine_set_state(dsp.e, 0, 0) == EARQ_OK)
    var p = sweep(base: EARQ_TONE_BASE_B)
    try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
    let first = dsp.render(4000).0
    try dsp.publish(chain(preamp: -18), slot: 1)
    let later = dsp.render(4000).0
    #expect(earq_engine_reclaim(dsp.e) == 1)
    #expect(first[500..<3500] == later[500..<3500])
    #expect(abs(20 * log10(rms(later[500..<3500])) + 33) < 1e-5)
    p.base = EARQ_TONE_BASE_CURRENT
    try #require(earq_tone_start_sweep(dsp.e, &p, 2) == EARQ_OK)
    let current = dsp.render(4000).0
    // While replacing a live tone, the first 400 frames are its fade-out.
    #expect(abs(20 * log10(rms(current[900..<3900])) + 51) < 1e-5)
    var a = audition()
    a.base = EARQ_TONE_BASE_B
    try #require(earq_tone_start_audition(dsp.e, &a, 3) == EARQ_OK)
    let auditionB = dsp.render(4000).0
    #expect(abs(20 * log10(rms(auditionB[900..<3900])) + 63) < 1e-5)
    a.base = EARQ_TONE_BASE_OFF
    try #require(earq_tone_start_audition(dsp.e, &a, 4) == EARQ_OK)
    let flat = dsp.render(4000).0
    #expect(abs(20 * log10(rms(flat[900..<3900])) + 45) < 1e-5)
    try #require(earq_tone_stop(dsp.e) == EARQ_OK)
    let music = dsp.render(80, left: [Float](repeating: 0.5, count: 80)).0.last!  // after the ramp back in
    #expect(abs(Double(music) - 0.5 * pow(10, -6.0 / 20)) < 1e-7)
}

@Test func compiledToneCeilingAppliesAfterBaseAndCandidateBoost() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain([band(EARQ_BAND_PEAK, 1000, 36)]), slot: 1)
    var s = sweep(level: -45, base: EARQ_TONE_BASE_B)
    try #require(earq_tone_start_sweep(dsp.e, &s, 1) == EARQ_OK)
    let (l, r) = dsp.render(2000)
    let peak = (l + r).map { abs(Double($0)) }.max()!
    #expect(peak <= 0.1 && peak > 0.099)
    #expect(earq_engine_tone_limits(dsp.e) > 0)  // the ceiling worked…
    #expect(earq_engine_music_clips(dsp.e) == 0)  // …which is not music clipping
    #expect(earq_engine_read_peak(dsp.e) == 0)  // and tones are not metered as music
    var a = audition(band(EARQ_BAND_PEAK, 1000, 36), order: EARQ_ORDER_BA)
    a.level_dbfs = 30
    try #require(earq_tone_start_audition(dsp.e, &a, 2) == EARQ_OK)
    #expect(dsp.render(2000).0.allSatisfy { abs(Double($0)) <= 0.1 })
}

@Test func fractionalOctaveRequestsRespectNyquistAndBroadbandCannotMark() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    var p = sweep(EARQ_SIG_PINK_THIRD, from: 1000, to: 22_000)
    #expect(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_ERR_INVALID)
    p = sweep(EARQ_SIG_PINK_OCT, from: 17_000, to: 800)
    #expect(earq_tone_start_sweep(dsp.e, &p, 2) == EARQ_ERR_INVALID)
    p = sweep(EARQ_SIG_PINK_OCT, from: 16_000, to: 16_000)
    try #require(earq_tone_start_sweep(dsp.e, &p, 3) == EARQ_OK)
    #expect(rms(dsp.render(7000).0[2500...]) > 0.004)
    var a = audition(signal: EARQ_SIG_PINK_THIRD)
    a.at_hz = 20_000
    a.width_octaves = 0.67
    #expect(earq_tone_start_audition(dsp.e, &a, 4) == EARQ_ERR_INVALID)
    p = sweep(EARQ_SIG_PINK)
    try #require(earq_tone_start_sweep(dsp.e, &p, 5) == EARQ_OK)
    _ = dsp.render(512)
    var mark = earq_mark()
    #expect(earq_tone_mark_at(dsp.e, false, &mark) == EARQ_ERR_INVALID)
}

private func measuredPower(_ samples: [Float], rate: Double, range: ClosedRange<Double>) -> Double {
    // Average powers at separated frequency bins so the check does not
    // depend on a single random spectral null in the pink realization.
    var total = 0.0
    for i in 0..<12 {
        let f = range.lowerBound + (range.upperBound - range.lowerBound) * Double(i) / 11
        let c = 2 * cos(2 * .pi * f / rate)
        var s1 = 0.0, s2 = 0.0
        for x in samples {
            let s0 = Double(x) + c * s1 - s2
            s2 = s1; s1 = s0
        }
        total += s1 * s1 + s2 * s2 - c * s1 * s2
    }
    return total / 12
}

@Test(arguments: [48_000.0, 96_000.0])
func pinkRMSAndSpectrumAtDifferentSampleRates(_ rate: Double) throws {
    let dsp = try DSP(rate)
    defer { earq_engine_destroy(dsp.e) }
    var a = sweep(EARQ_SIG_PINK_THIRD)
    try #require(earq_tone_start_sweep(dsp.e, &a, 1) == EARQ_OK)
    let count = Int(rate), skip = count / 12
    let selected = Array(dsp.render(count + skip).0[skip...])
    #expect(abs(20 * log10(rms(selected[...])) + 45) < 1.0)
    let center = measuredPower(selected, rate: rate, range: 940...1060)
    let skirt = measuredPower(selected, rate: rate, range: 370...550)
    #expect(10 * log10(center / skirt) > 25)
    a.signal = EARQ_SIG_PINK
    try #require(earq_tone_start_sweep(dsp.e, &a, 2) == EARQ_OK)
    let broadband = Array(dsp.render(count + skip).0[skip...])
    #expect(abs(20 * log10(rms(broadband[...])) + 45) < 1.0)
    let low = measuredPower(broadband, rate: rate, range: 510...730)
    let high = measuredPower(broadband, rate: rate, range: 4080...5840)
    #expect(abs(10 * log10(low / high) - 9) < 3.5)
}

// MARK: signal variants (warble, pink-sixth, pulse)

@Test func pinkSixthIsNarrowerThanPinkThirdAtTheSameLevel() throws {
    let rate = 48_000.0
    func render(_ sig: earq_signal) throws -> [Float] {
        let dsp = try DSP(rate)
        defer { earq_engine_destroy(dsp.e) }
        var p = sweep(sig)
        try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
        let count = Int(rate), skip = count / 12
        return Array(dsp.render(count + skip).0[skip...])
    }
    let third = try render(EARQ_SIG_PINK_THIRD), sixth = try render(EARQ_SIG_PINK_SIXTH)
    #expect(abs(20 * log10(rms(sixth[...])) + 45) < 1.0)  // same RMS normalization
    // 1100-1180 Hz lies inside the 1/3-oct band (edge ~1122 Hz) but outside the 1/6-oct band (edge ~1059 Hz)
    func ratio(_ x: [Float]) -> Double {
        10 * log10(measuredPower(x, rate: rate, range: 985...1015) / measuredPower(x, rate: rate, range: 1100...1180))
    }
    #expect(ratio(sixth) > ratio(third) + 3)
}

@Test func warbleSpreadsAroundTheCarrierAtSineLevel() throws {
    let rate = 48_000.0
    func render(_ sig: earq_signal) throws -> [Float] {
        let dsp = try DSP(rate)
        defer { earq_engine_destroy(dsp.e) }
        var p = sweep(sig)
        try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
        let count = Int(rate), skip = count / 12
        return Array(dsp.render(count + skip).0[skip...])
    }
    let sine = try render(EARQ_SIG_SINE), warble = try render(EARQ_SIG_WARBLE)
    #expect(abs(20 * log10(rms(warble[...])) + 45) < 0.5)
    #expect(warble.allSatisfy { abs($0) <= 0.1 })  // still under the tone ceiling
    // +/-5% FM puts energy at 1030-1048 Hz where a pure 1 kHz sine has (almost) none
    let side = { (x: [Float]) in measuredPower(x, rate: rate, range: 1030...1048) }
    #expect(10 * log10(side(warble) / side(sine)) > 15)
}

@Test func pulseGatesTheToneAtTwoHertz() throws {
    let rate = 48_000.0
    let dsp = try DSP(rate)
    defer { earq_engine_destroy(dsp.e) }
    var p = sweep(EARQ_SIG_SINE)
    p.pulsed = true
    try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
    let x = dsp.render(Int(rate)).0  // two 0.5 s periods
    let on = x[Int(0.10 * rate)..<Int(0.20 * rate)], off = x[Int(0.30 * rate)..<Int(0.45 * rate)]
    #expect(abs(20 * log10(rms(on)) + 45) < 0.5)
    #expect(off.allSatisfy { $0 == 0 })
    let on2 = x[Int(0.60 * rate)..<Int(0.70 * rate)]
    #expect(abs(20 * log10(rms(on2)) + 45) < 0.5)
    // soft ramp: the first samples of each pulse are attenuated, not a step
    #expect(abs(x[Int(0.5 * rate) + 1]) < 0.002)
}

@Test func loopsRepeatTheSweepWithSilenceAndStopPointsAreLoopRelative() throws {
    let rate = 8000.0
    let dsp = try DSP(rate)
    defer { earq_engine_destroy(dsp.e) }
    var p = sweep(from: 500, to: 1000)  // 1 octave at 1 oct/s = 1 s per loop
    p.loops = 3
    try #require(earq_tone_start_sweep(dsp.e, &p, 7) == EARQ_OK)
    _ = dsp.render(Int(1.5 * rate))  // inside the first 1 s gap
    #expect(earq_tone_active(dsp.e))
    var m = earq_mark()
    try #require(earq_tone_mark_at(dsp.e, false, &m) == EARQ_OK)
    #expect(abs(m.raw_hz - 1000) < 1e-6)  // gap reports the end of the loop just played
    _ = dsp.render(Int(0.75 * rate))  // 0.25 s into loop 2
    try #require(earq_tone_mark_at(dsp.e, false, &m) == EARQ_OK)
    #expect(abs(m.raw_hz - 500 * exp2(0.25)) < 1)
    _ = dsp.render(Int(2.8 * rate))  // total 3 * 1 s + 2 * 1 s = 5 s; now at 5.05 s
    #expect(!earq_tone_active(dsp.e))
    p.loops = 9
    #expect(earq_tone_start_sweep(dsp.e, &p, 8) == EARQ_ERR_INVALID)
}

@Test func injectedTrainingFaultShapesOnlyTheSweep() throws {
    let rate = 48_000.0
    func render(_ inject: earq_band?) throws -> [Float] {
        let dsp = try DSP(rate)
        defer { earq_engine_destroy(dsp.e) }
        try dsp.publish(chain([]))  // music path: flat
        var p = sweep(EARQ_SIG_SINE, from: 1000, to: 1000)
        if let inject { p.has_inject = true; p.inject = inject }
        try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
        let count = Int(rate), skip = count / 12
        return Array(dsp.render(count + skip).0[skip...])
    }
    let plain = try render(nil)
    let boosted = try render(band(EARQ_BAND_PEAK, 1000, 9, 4))
    let elsewhere = try render(band(EARQ_BAND_PEAK, 4000, 9, 4))
    #expect(abs(20 * log10(rms(boosted[...]) / rms(plain[...])) - 9) < 0.3)  // fault audible at its fc
    #expect(abs(20 * log10(rms(elsewhere[...]) / rms(plain[...]))) < 0.3)  // inaudible 2 octaves away
    #expect(boosted.allSatisfy { abs($0) <= 0.1 })  // still under the tone ceiling
}

@Test func injectedFaultAboveTheCeilingIsLimitedToTheCeiling() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    var p = sweep(EARQ_SIG_SINE, from: 1000, to: 1000, level: -20)
    p.has_inject = true
    p.inject = band(EARQ_BAND_PEAK, 1000, 9, 4)  // -20 dBFS RMS sine (peak 0.14) + 9 dB
    try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
    let (l, r) = dsp.render(48_000)
    let peak = (l + r).map { abs(Double($0)) }.max()!
    #expect(peak <= 0.1 && peak > 0.0999)
    #expect(earq_engine_tone_limits(dsp.e) > 0)
}

private func maxStep(_ x: ArraySlice<Float>) -> Float { zip(x, x.dropFirst()).map { abs($1 - $0) }.max()! }

@Test func musicRampsOutBeforeTheFirstToneSampleAndBackInAfterTheLast() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    var p = sweep()  // 2.5 s fixed 1 kHz at -45 dBFS: 20 000 frames
    try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
    let music = [Float](repeating: 0.5, count: 21_000)
    let first = dsp.render(4080, left: music, right: music).0
    var mark = earq_mark()
    try #require(earq_tone_mark_at(dsp.e, false, &mark) == EARQ_OK)
    // the mark clock starts with the first tone sample, not the music ramp
    #expect(mark.timestamp_ms == 1000.0 * 3999 / 8000)
    let rest = dsp.render(16_200, left: music, right: music).0
    let all = first + rest
    #expect(all[0] == 0.5 && all[79] > 0 && all[79] < 0.01 && all[80] == 0)
    #expect(maxStep(all[...]) < 0.015)  // was a 0.5 step into and out of the tone
    #expect(!earq_tone_active(dsp.e))
    #expect(all[20_080] > 0 && all[20_080] < 0.01 && all[20_159...].allSatisfy { $0 == 0.5 })
}

@Test func emergencyStopCutsTheToneAtOnceAndMusicRampsBack() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    var p = sweep(level: -20, base: EARQ_TONE_BASE_OFF)
    try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
    let music = [Float](repeating: 0.5, count: 3000)
    _ = dsp.render(3000, left: music)
    try #require(earq_tone_stop(dsp.e) == EARQ_OK)
    let after = dsp.render(100, left: music).0
    #expect(after[0] <= 0.5 / 80 + 1e-7)  // no tone sample after the stop, music from zero
    #expect(after[79...].allSatisfy { $0 == 0.5 })
}

@Test func softEdgesSurviveTheCeilingOnHeavilyBoostedBursts() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain([band(EARQ_BAND_PEAK, 1000, 36)]), slot: 1)
    var s = sweep(level: -45, base: EARQ_TONE_BASE_B)
    try #require(earq_tone_start_sweep(dsp.e, &s, 1) == EARQ_OK)
    let l = dsp.render(20_000).0
    let envelope = 400.0  // 50 ms at 8 kHz
    let bounded = l.indices.allSatisfy { i in
        abs(Double(l[i])) <= 0.1 * min(1, Double(min(i, 19_999 - i)) / envelope) + 1e-7
    }
    #expect(bounded)  // was pinned to the ceiling from the first nonzero sample to the last
    #expect(l[2000..<18_000].map { abs($0) }.max()! > 0.099)
    s.pulsed = true
    try #require(earq_tone_start_sweep(dsp.e, &s, 2) == EARQ_OK)
    let pulsed = dsp.render(8000).0
    #expect(abs(pulsed[4001]) < 0.001)  // the 25 ms pulse ramp is kept under the ceiling too
}

@Test func burstSecondsSetEachHalfAndAreRangeChecked() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    var p = audition()
    for bad in [0.4, 6.5, -1, .nan] {
        p.burst_seconds = bad
        #expect(earq_tone_start_audition(dsp.e, &p, 1) == EARQ_ERR_INVALID, "\(bad)")
    }
    p.burst_seconds = 0.5
    try #require(earq_tone_start_audition(dsp.e, &p, 2) == EARQ_OK)
    let x = dsp.render(4010).0
    #expect(rms(x[400..<3600]) > 0.004 && x[4000...].allSatisfy { $0 == 0 })  // 0.5 s, then silence
    #expect(!earq_tone_active(dsp.e))
    p.burst_seconds = 6
    try #require(earq_tone_start_audition(dsp.e, &p, 3) == EARQ_OK)
    _ = dsp.render(47_990)
    #expect(earq_tone_active(dsp.e))
    _ = dsp.render(20)
    #expect(!earq_tone_active(dsp.e))
}

@Test func toneBaseAUsesSlotAWhilePlayingB() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain(preamp: -6))
    try dsp.publish(chain(preamp: 12), slot: 1)
    try #require(earq_engine_set_state(dsp.e, 1, 0) == EARQ_OK)
    var p = sweep(base: EARQ_TONE_BASE_A)
    try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
    let x = dsp.render(4000).0
    #expect(abs(20 * log10(rms(x[500..<3500])) + 51) < 1e-5)  // -45 dBFS through A's -6 dB
}

@Test func clippedMusicRampsOutAndBackInAroundTonesAndHolds() throws {
    let dsp = try DSP(8000)
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain(preamp: 60))  // 0.5 in → 500 before the guard: every music sample clips
    try #require(earq_engine_set_state_once(dsp.e, 0, 0) == EARQ_OK)
    let music = [Float](repeating: 0.5, count: 24_000)
    let lead = dsp.render(400, left: music, right: music).0
    #expect(lead.allSatisfy { $0 == 1 })
    var p = sweep()  // 20 000 frames
    try #require(earq_tone_start_sweep(dsp.e, &p, 1) == EARQ_OK)
    let run = lead + dsp.render(20_400, left: music, right: music).0
    #expect(!earq_tone_active(dsp.e))
    #expect(maxStep(run[...]) < 0.015)  // was 1 → 0 at onset and 0 → 1 at completion
    #expect(run[400 + 79] > 0 && run[400 + 79] < 0.02 && run.last == 1)
    p.hold_silence = true
    try #require(earq_tone_start_sweep(dsp.e, &p, 2) == EARQ_OK)
    let held = dsp.render(20_400, left: music, right: music).0
    #expect(!earq_tone_active(dsp.e) && held.last == 0)
    try #require(earq_tone_stop(dsp.e) == EARQ_OK)  // hold released
    let back = held + dsp.render(200, left: music, right: music).0
    #expect(maxStep(back[...]) < 0.015)
    #expect(back.last == 1)
}

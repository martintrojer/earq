import Darwin
import Dispatch
import Testing
import earq_dsp

@Test func noOpEditDoesNotChangeAnySample() throws {
    let dsp = try DSP(), reference = try DSP()
    defer { earq_engine_destroy(dsp.e); earq_engine_destroy(reference.e) }
    let desc = chain([band(EARQ_BAND_PEAK, 30, 9, 4)])
    for engine in [dsp, reference] {
        try engine.publish(desc)
        try #require(earq_engine_set_state(engine.e, 0, 10) == EARQ_OK)
    }
    let input = (0..<48_000).map { Float(0.1 * sin(Double($0) * .pi / 800)) }
    for engine in [dsp, reference] { _ = engine.render(24_000, left: Array(input.prefix(24_000))) }
    try dsp.publish(desc)
    let tail = Array(input.suffix(24_000))
    let a = dsp.render(tail.count, left: tail, block: 149).0
    let b = reference.render(tail.count, left: tail, block: 512).0
    #expect(a == b)
}

@Test func coldBassEditStaysBetweenTheWarmReferenceChains() throws {
    let dsp = try DSP(), old = try DSP(), new = try DSP()
    defer { for engine in [dsp, old, new] { earq_engine_destroy(engine.e) } }
    let before = chain([band(EARQ_BAND_PEAK, 30, -2, 4)])
    let after = chain([band(EARQ_BAND_PEAK, 30, 12, 4)])
    for (engine, desc) in [(dsp, before), (old, before), (new, after)] {
        try engine.publish(desc)
        try #require(earq_engine_set_state(engine.e, 0, engine.e == dsp.e ? 10 : 0) == EARQ_OK)
    }
    let input = (0..<72_000).map { Float(0.14 * sin(Double($0) * .pi / 800 + 0.8)) }
    let lead = Array(input.prefix(24_000)), tail = Array(input.dropFirst(24_000))
    for engine in [dsp, old, new] { _ = engine.render(lead.count, left: lead) }
    try dsp.publish(after)
    let y = dsp.render(tail.count, left: tail).0
    let a = old.render(tail.count, left: tail).0, b = new.render(tail.count, left: tail).0
    var overshoot: Float = 0
    for i in y.indices { overshoot = max(overshoot, y[i] - max(a[i], b[i]), min(a[i], b[i]) - y[i]) }
    #expect(overshoot < 0.0003)
    #expect(zip(y.suffix(1600), b.suffix(1600)).map { abs($0 - $1) }.max()! < 0.00005)
}

@Test func linearFadeCoalescesChangesAndOffKeepsSelectedPreamp() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain())
    try #require(earq_engine_set_state(dsp.e, 0, 10) == EARQ_OK)
    let ones = [Float](repeating: 0.5, count: 1000)
    _ = dsp.render(1, left: ones)
    try dsp.publish(chain(preamp: -6))
    let first = dsp.render(80, left: ones).0
    #expect(earq_engine_reclaim(dsp.e) == 1)
    for db in [-18.0, -20, -26, -12] { try dsp.publish(chain(preamp: db)) }
    #expect(earq_engine_reclaim(dsp.e) == 4)
    let rest = dsp.render(880, left: ones, block: 300).0
    #expect(earq_engine_reclaim(dsp.e) == 0)
    let gains = [1.0, pow(10, -6.0 / 20), pow(10, -12.0 / 20)]
    let expected = (0..<960).map { i -> Float in
        let phase = i / 480, fraction = Double(i % 480 + 1) / 480
        return Float(0.5 * ((1 - fraction) * gains[phase] + fraction * gains[phase + 1]))
    }
    #expect(zip(first + rest, expected).map { abs($0 - $1) }.max()! < 1e-7)
    try #require(earq_engine_set_state(dsp.e, 2, 10) == EARQ_OK)
    #expect(dsp.render(1, left: ones).0 == [expected.last!])
}

@Test func matchedBypassUsesAnIndependentGainAndStillCrossfades() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    var desc = chain()
    let a = try #require(earq_chain_create(&desc, 48_000))
    var mix = earq_music_mix(state: 0, crossfade_ms: 0, level_match: true, a_gain: 0.5, b_gain: 1, off_gain: 0.25)
    try #require(earq_engine_publish_pair(dsp.e, a, nil, mix) == EARQ_OK)
    let input = [Float](repeating: 0.5, count: 600)
    #expect(dsp.render(1, left: input).0 == [0.25])

    mix.state = 2; mix.crossfade_ms = 10
    try #require(earq_engine_publish_pair(dsp.e, a, nil, mix) == EARQ_OK)
    let y = dsp.render(input.count, left: input).0
    #expect(abs(y[239] - 0.1875) < 1e-7)  // midway between trimmed A and trimmed Off
    #expect(y[479] == 0.125 && y.last == 0.125)

    mix.off_gain = 1.01
    #expect(earq_engine_publish_pair(dsp.e, a, nil, mix) == EARQ_ERR_INVALID)
    #expect(dsp.render(1, left: input).0 == [0.125])
}

@Test(arguments: [false, true])
func idleReclaimFreesSupersededChainsWithoutRender(_ activeSlot: Bool) throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    if activeSlot { try #require(earq_engine_set_state(dsp.e, 1, 0) == EARQ_OK) }
    try dsp.publish(chain(preamp: -1), slot: 1)
    _ = dsp.render(1)
    for db in 2...100 { try dsp.publish(chain(preamp: -Double(db % 30)), slot: 1) }
    #expect(earq_engine_reclaim(dsp.e) == 99)
    let resumed = dsp.render(1, left: [0.5]).0[0]
    #expect(abs(Double(resumed) - (activeSlot ? 0.5 * pow(10, -10.0 / 20) : 0.5)) < 1e-7)
    #expect(earq_engine_reclaim(dsp.e) == 0)
}

@Test func concurrentPublicationAndReclaimDuringRender() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    try #require(earq_engine_set_state(dsp.e, 0, 10) == EARQ_OK)
    let address = UInt(bitPattern: dsp.e)
    let io = DispatchGroup(), ready = DispatchSemaphore(value: 0)
    let controlFinished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async(group: io) {
        let engine = OpaquePointer(bitPattern: address)!
        var l = [Float](repeating: 0.125, count: 64), r = l
        ready.signal()
        repeat {
            l.withUnsafeMutableBufferPointer { left in
                r.withUnsafeMutableBufferPointer { right in
                    earq_engine_render(
                        engine, left.baseAddress, right.baseAddress,
                        left.baseAddress, right.baseAddress, 64)
                }
            }
        } while controlFinished.wait(timeout: .now()) == .timedOut
    }
    ready.wait()
    var joined = false
    defer { if !joined { controlFinished.signal(); io.wait() } }
    for i in 0..<3000 {
        try dsp.publish(chain([band(EARQ_BAND_PEAK, 500 + Double(i % 31), -3)]))
        _ = earq_engine_reclaim(dsp.e)
    }
    try dsp.publish(chain(preamp: -6))
    controlFinished.signal()
    io.wait()  // render is now quiesced; use the same engine on this thread
    joined = true
    let input = [Float](repeating: 0.125, count: 5000)
    let last = dsp.render(input.count, left: input).0.last!
    #expect(abs(Double(last) - 0.125 * pow(10, -6.0 / 20)) < 1e-7)
    _ = earq_engine_reclaim(dsp.e)
}

@Test func musicMeterReportsPreGuardOversAndCanReadInPlace() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain(preamp: 6))
    try #require(earq_engine_set_state(dsp.e, 0, 0) == EARQ_OK)
    var samples: [Float] = [0.1, -0.8, 0.9, .nan, .infinity]
    samples.withUnsafeMutableBufferPointer { buffer in
        earq_engine_render(dsp.e, buffer.baseAddress, nil, buffer.baseAddress, nil, UInt32(buffer.count))
    }
    #expect(samples[1...4] == [-1, 1, 0, 0])
    #expect(abs(earq_engine_read_peak(dsp.e) - 0.9 * pow(10, 6.0 / 20)) < 1e-7)
    #expect(earq_engine_read_peak(dsp.e) == 0)
    #expect(earq_engine_music_clips(dsp.e) == 1 && earq_engine_tone_limits(dsp.e) == 0)
    try #require(earq_engine_set_sample_rate(dsp.e, 96_000) == EARQ_OK)
    #expect(earq_engine_music_clips(dsp.e) == 0)  // a rate change starts a fresh count
}

@Test(arguments: [false, true])
func rateChangeFadesInImmediatelyEvenWithSlowBassFilter(_ interruptWithTone: Bool) throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain([band(EARQ_BAND_PEAK, 30, 12, 4)]))
    try #require(earq_engine_set_state(dsp.e, 0, 10) == EARQ_OK)
    _ = dsp.render(48_000, left: (0..<48_000).map { Float(0.1 * cos(Double($0) * .pi / 800)) })
    try #require(earq_engine_set_sample_rate(dsp.e, 96_000) == EARQ_OK)
    if interruptWithTone {
        _ = dsp.render(1, left: [0.1])  // start the resume fade before interrupting it
        var tone = earq_sweep_params(
            signal: EARQ_SIG_SINE, channel: EARQ_CH_BOTH,
            from_hz: 1000, to_hz: 1000, octaves_per_second: 1,
            level_dbfs: -45, hold_silence: false, base: EARQ_TONE_BASE_OFF, pulsed: false, loops: 1, has_inject: false,
            inject: earq_band())
        try #require(earq_tone_start_sweep(dsp.e, &tone, 1) == EARQ_OK)
        _ = dsp.render(1)
        try #require(earq_tone_stop(dsp.e) == EARQ_OK)
    }
    let input = (0..<1920).map { Float(0.1 * cos(Double($0) * .pi / 1600)) }
    let resumed = dsp.render(input.count, left: input).0
    #expect(abs(resumed[0]) > 0 && abs(resumed[0]) < 0.001)
    #expect(abs(resumed[240]) > 0.015)
    #expect(abs(resumed[1600]) > 0.08)
}

@Test func sampleRateChangeRebuildsSlotsAndAbortsTone() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain([band(EARQ_BAND_PEAK, 21_000, 3)]), slot: 1)
    #expect(earq_engine_set_sample_rate(dsp.e, 40_000) == EARQ_ERR_INVALID)
    try dsp.publish(chain([band(EARQ_BAND_PEAK, 1000, 6)]))
    try #require(earq_engine_set_state(dsp.e, 0, 0) == EARQ_OK)
    var s = earq_sweep_params(
        signal: EARQ_SIG_SINE, channel: EARQ_CH_BOTH, from_hz: 1000,
        to_hz: 1000, octaves_per_second: 1, level_dbfs: -45,
        hold_silence: true, base: EARQ_TONE_BASE_OFF, pulsed: false, loops: 1, has_inject: false, inject: earq_band())
    try #require(earq_tone_start_sweep(dsp.e, &s, 1) == EARQ_OK)
    _ = dsp.render(256)
    #expect(earq_engine_set_sample_rate(dsp.e, 96_000) == EARQ_OK)
    #expect(!earq_tone_active(dsp.e))
    let input = (0..<9600).map { Float(0.1 * sin(2 * .pi * Double($0) / 96)) }
    let actual = dsp.render(input.count, left: input).0.suffix(960).map { abs(Double($0)) }.max()!
    #expect(abs(actual - 0.1 * pow(10, 6.0 / 20)) < 1e-6)
}

@Test func immediateSwitchIsOneShotAndLaterEditsStillFade() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    try dsp.publish(chain(preamp: -6))
    try #require(earq_engine_set_state(dsp.e, 0, 10) == EARQ_OK)  // configured live-edit fade
    try #require(earq_engine_set_state_once(dsp.e, 0, 0) == EARQ_OK)  // startup: switch at once
    let ones = [Float](repeating: 0.5, count: 1000)
    let g6 = 0.5 * pow(10, -6.0 / 20), g26 = 0.5 * pow(10, -26.0 / 20)
    #expect(abs(Double(dsp.render(1, left: ones).0[0]) - g6) < 1e-7)  // no fade from flat
    try dsp.publish(chain(preamp: -26))  // a later live edit still crossfades over 10 ms
    let edit = dsp.render(480, left: ones).0
    #expect(abs(Double(edit[0]) - (g6 + (g26 - g6) / 480)) < 1e-6)
    #expect(abs(Double(edit[240]) - (g6 + (g26 - g6) * 241 / 480)) < 1e-6)
    #expect(abs(Double(edit[479]) - g26) < 1e-7)
}

@Test func levelMatchedEmptySlotUsesItsOwnTrim() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    let mix = earq_music_mix(
        state: 0, crossfade_ms: 0, level_match: true, a_gain: 0.5, b_gain: 0.25, off_gain: 0.125)
    try #require(earq_engine_publish_pair(dsp.e, nil, nil, mix) == EARQ_OK)
    let ones = [Float](repeating: 1, count: 8)
    #expect(abs(Double(dsp.render(8, left: ones).0[7]) - 0.5) < 1e-6)
    try #require(earq_engine_set_state(dsp.e, 1, 0) == EARQ_OK)
    #expect(abs(Double(dsp.render(8, left: ones).0[7]) - 0.25) < 1e-6)
}

@Test func ioSetLayoutRejectsOversizedChannelCounts() throws {
    let dsp = try DSP()
    defer { earq_engine_destroy(dsp.e) }
    guard let io = earq_io_create(dsp.e, 512) else { fatalError("earq_io_create failed") }
    defer { earq_io_destroy(io) }
    var huge: UInt32 = 0x4000_0000
    var ok: UInt32 = 2
    #expect(earq_io_set_layout(io, nil, 0, &huge, 1) == EARQ_ERR_INVALID)
    #expect(earq_io_set_layout(io, &huge, 1, &ok, 1) == EARQ_ERR_INVALID)
}

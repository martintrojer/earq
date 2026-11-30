import Testing
import earq_dsp

@Test func engineLinks() {
    #expect(earq_engine_create(48000, 512) != nil)
    #expect(earq_dsp_version() != nil)
}

@Test func capacityHolds33LeftAnd33RightOnlyBands() {
    var d = earq_chain_desc()
    d.band_count = 66
    withUnsafeMutablePointer(to: &d.bands) { raw in
        raw.withMemoryRebound(to: earq_band.self, capacity: Int(EARQ_MAX_BANDS)) { b in
            for i in 0..<66 {
                b[i] = earq_band(type: EARQ_BAND_PEAK, channel: i < 33 ? EARQ_CH_LEFT : EARQ_CH_RIGHT,
                                 fc_hz: 1000, gain_db: 1, q: 1, enabled: true)
            }
        }
    }
    #expect(earq_chain_validate(&d, 48000) == EARQ_OK)
    d.band_count = 0
    #expect(earq_chain_validate(&d, 48000) == EARQ_OK)
}

import Testing
import earq_dsp

@Test func engineLinks() {
    #expect(earq_engine_create(48000, 512) != nil)
    #expect(earq_dsp_version() != nil)
}

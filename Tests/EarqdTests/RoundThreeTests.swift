import CoreAudio
import Darwin
import Foundation
import Testing
import earq_dsp

@testable import EarqCore

// Regression tests for the third review round (daemon side).

@Suite("C11 IOProc boundary (round three)")
struct IOBoundaryEdgeTests {
    @Test func splitOutputWritesEachChannelToItsOwnBuffer() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [1, 1]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([0.1, 0.5, 0.2, 0.6, 0.3, 0.7, 0.4, 0.8], declared: 8, channels: 2)])
        // sentinels past each output buffer's declared size must survive
        let l = f.buffer([7, 7, 7, 7, 99], declared: 4, channels: 1)
        let r = f.buffer([7, 7, 7, 7, 99], declared: 4, channels: 1)
        let out = f.list([l, r])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer)
        #expect(zip(f.floats(out[0], 4), [0.1, 0.2, 0.3, 0.4] as [Float]).allSatisfy { abs($0 - $1) < 1e-6 })
        #expect(zip(f.floats(out[1], 4), [0.5, 0.6, 0.7, 0.8] as [Float]).allSatisfy { abs($0 - $1) < 1e-6 })
        #expect(f.floats(out[0], 5)[4] == 99 && f.floats(out[1], 5)[4] == 99)
        #expect(f.stats.rendered_cycles == 1 && f.stats.invalid_buffer_cycles == 0)
        // a split output whose right buffer is short or missing is rejected as a whole, silenced
        let short = f.list([
            f.buffer([7, 7, 7, 7], declared: 4, channels: 1), f.buffer([7, 7], declared: 2, channels: 1),
        ])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), short.unsafeMutablePointer)
        let missing = f.list([
            f.buffer([7, 7, 7, 7], declared: 4, channels: 1), AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: nil),
        ])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), missing.unsafeMutablePointer)
        #expect(f.floats(short[0], 4).allSatisfy { $0 == 0 } && f.floats(short[1], 2).allSatisfy { $0 == 0 })
        #expect(f.floats(missing[0], 4).allSatisfy { $0 == 0 })
        #expect(f.stats.invalid_buffer_cycles == 2 && f.stats.rendered_cycles == 1)
    }

    @Test func nullOutputListCountsAHeartbeatAndRendersNothing() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [2]) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([Float](repeating: 0.25, count: 8), declared: 8, channels: 2)])
        earq_io_render(f.io, UnsafePointer(inp.unsafePointer), nil)
        earq_io_render(f.io, nil, nil)
        let s = f.stats
        #expect(s.heartbeat == 2 && s.rendered_cycles == 0 && s.invalid_buffer_cycles == 0)
        #expect(s.live_input_cycles == 0 && s.zero_input_cycles == 0)
    }

    @Test func zeroFrameCallbacksAreInvalidAndNeverAdvanceTheDSPClock() throws {
        let f = try IOFixture()
        #expect(f.layout([2], [2]) == EARQ_OK)
        var tone = earq_sweep_params(
            signal: EARQ_SIG_SINE, channel: EARQ_CH_BOTH, from_hz: 1000, to_hz: 2000, octaves_per_second: 1,
            level_dbfs: -20, hold_silence: false, base: EARQ_TONE_BASE_OFF, pulsed: false, loops: 1,
            has_inject: false, inject: earq_band())
        try #require(earq_tone_start_sweep(f.engine, &tone, 1) == EARQ_OK)
        earq_io_set_gate(f.io, true)
        let inp = f.list([f.buffer([Float](repeating: 0.25, count: 8), declared: 0, channels: 2)])
        let out = f.list([f.buffer([Float](repeating: 7, count: 8), declared: 0, channels: 2)])
        for _ in 0..<3 { earq_io_render(f.io, UnsafePointer(inp.unsafePointer), out.unsafeMutablePointer) }
        #expect(f.floats(out[0], 8).allSatisfy { $0 == 7 })  // nothing declared, nothing written
        let s = f.stats
        #expect(s.heartbeat == 3 && s.invalid_buffer_cycles == 3 && s.rendered_cycles == 0)
        #expect(s.live_input_cycles == 0 && s.zero_input_cycles == 0)
        var mark = earq_mark()
        #expect(earq_tone_mark_at(f.engine, false, &mark) == EARQ_ERR_INVALID)  // no frame rendered
    }
}

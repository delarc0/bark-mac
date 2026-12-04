@testable import BarkEngine
import FluidAudio
import Testing

/// The segmenter fed FluidAudio's streaming verdicts without Silero: `feed` runs the same state
/// machine as `processStreamingChunk` on a chosen speech or silence chunk.
struct SegmenterTests {
    static let chunk = Segmenter.chunkSize
    static let minSilence = Int(Segmenter.config.minSilenceDuration * Double(Segmenter.sampleRate))

    func feed(_ s: inout Segmenter, _ speech: Bool, chunks: Int = 1) {
        for _ in 0 ..< chunks {
            s.append([Float](repeating: 0, count: Self.chunk))
            var state = s.state
            state.processedSamples += Self.chunk
            var event: VadStreamEvent?
            if speech {
                state.tempEndSample = nil
                if !state.triggered {
                    state.triggered = true
                    event = VadStreamEvent(kind: .speechStart, sampleIndex: max(0, state.processedSamples - Segmenter.padding - Self.chunk))
                }
            } else if state.triggered {
                let silenceStart = state.tempEndSample ?? state.processedSamples
                state.tempEndSample = silenceStart
                if state.processedSamples - silenceStart >= Self.minSilence {
                    state.triggered = false
                    state.tempEndSample = nil
                    event = VadStreamEvent(kind: .speechEnd, sampleIndex: max(0, silenceStart + Segmenter.padding - Self.chunk))
                }
            }
            s.apply(VadStreamResult(state: state, event: event, probability: speech ? 1 : 0))
        }
    }

    /// Chunks of silence that close an open segment.
    static let closing = 3

    @Test func failedSileroStepKeepsPositionsInStep() {
        var s = Segmenter()
        feed(&s, false, chunks: 2)
        s.append([Float](repeating: 0, count: Self.chunk))
        s.apply(nil)
        feed(&s, true)
        feed(&s, false, chunks: Self.closing)
        #expect(s.takeFirst().range == 2 * Self.chunk ..< 4 * Self.chunk + Segmenter.padding)

        feed(&s, false, chunks: 2)
        let start = s.processed
        feed(&s, true, chunks: 5)
        let end = s.processed
        feed(&s, false, chunks: Self.closing)
        #expect(s.takeFirst().range == start - Segmenter.padding ..< end + Segmenter.padding)
    }

    @Test func shortSegmentJoinsTheHeldOne() {
        var s = Segmenter()
        feed(&s, false, chunks: 2)
        let start = s.processed
        feed(&s, true, chunks: 5)
        feed(&s, false, chunks: Self.closing)
        #expect(s.ready.isEmpty) // held: a short segment may still join it
        feed(&s, true)
        let end = s.processed
        feed(&s, false, chunks: Self.closing)
        #expect(s.pending == [start - Segmenter.padding ..< end + Segmenter.padding])
    }

    @Test func noSegmentIsOver30Seconds() {
        var s = Segmenter()
        var taken: [Range<Int>] = []
        var seed: UInt64 = 37
        for _ in 0 ..< 400 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let run = Int(seed >> 33) % 200 // up to 51 s of speech or 12 s of silence
            feed(&s, run % 4 != 0, chunks: run % 4 != 0 ? run : run / 4)
            while !s.ready.isEmpty { taken.append(s.takeFirst().range) }
        }
        s.closeOpen()
        while !s.pending.isEmpty { taken.append(s.takeFirst().range) }
        #expect(taken.count > 50)
        #expect(taken.allSatisfy { $0.count <= 30 * Segmenter.sampleRate })
        #expect(zip(taken, taken.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound })
    }
}

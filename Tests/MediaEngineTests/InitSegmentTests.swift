import Foundation
import Testing
@testable import MediaEngine

/// The init segment made for each served track.
@Suite("Init segments")
struct InitSegmentTests {
    @Test("AC-3 whose first packets share a decode time (a DVD's later VOB files) still gives a header with an ac-3 sample entry")
    func sharedDecodeTime() throws {
        let (reader, packets) = try allPackets("fixture-hevc", stream: 1)
        var samples = Array(packets.prefix(6))
        try #require(samples.count == 6)
        samples[1].dts = samples[0].dts                    // two packets at one decode time, as the later VOB files of a title start
        samples[1].pts = samples[0].pts
        let segment = try InitSegmentBuilder.build(parameters: reader.parameters(1), timeBase: reader.timeBase(1),
                                                   sampleAspect: .init(num: 0, den: 1), samples: samples, shift: 0)
        let text = String(decoding: segment.data, as: UTF8.self)
        #expect(text.contains("ftyp") && text.contains("moov") && text.contains("ac-3"))
        #expect(segment.trackID > 0 && segment.timescale > 0)
    }
}

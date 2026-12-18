import FFmpegLGPL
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

    @Test("sound without its samples per frame gets the codec's (no muxer warning, EGA-176); PCM, video and a set size are left alone")
    func frameSize() throws {
        func filled(_ codec: AVCodecID, type: AVMediaType = AVMEDIA_TYPE_AUDIO, frameSize: Int32 = 0) throws -> Int32 {
            let parameters = try #require(avcodec_parameters_alloc())
            defer { var pointer: UnsafeMutablePointer<AVCodecParameters>? = parameters; avcodec_parameters_free(&pointer) }
            parameters.pointee.codec_type = type
            parameters.pointee.codec_id = codec
            parameters.pointee.frame_size = frameSize
            InitSegmentBuilder.fillFrameSize(parameters)
            return parameters.pointee.frame_size
        }
        #expect(try filled(AV_CODEC_ID_AAC) == 1024)
        #expect(try filled(AV_CODEC_ID_AC3) == 1536 && filled(AV_CODEC_ID_EAC3) == 1536)
        #expect(try filled(AV_CODEC_ID_MP3) == 1152)
        #expect(try filled(AV_CODEC_ID_AAC, frameSize: 2048) == 2048, "a size the stream gives stays")
        #expect(try filled(AV_CODEC_ID_PCM_S16LE) == 0, "PCM has a fixed sample size")
        #expect(try filled(AV_CODEC_ID_H264, type: AVMEDIA_TYPE_VIDEO) == 0)
        // And the header still builds for the film's own AC-3 with its size taken away.
        let (reader, packets) = try allPackets("fixture-hevc", stream: 1)
        let copy = try #require(avcodec_parameters_alloc())
        defer { var pointer: UnsafeMutablePointer<AVCodecParameters>? = copy; avcodec_parameters_free(&pointer) }
        #expect(avcodec_parameters_copy(copy, reader.parameters(1)) >= 0)
        copy.pointee.frame_size = 0
        let segment = try InitSegmentBuilder.build(parameters: copy, timeBase: reader.timeBase(1), sampleAspect: .init(num: 0, den: 1),
                                                   samples: Array(packets.prefix(4)), shift: 0)
        #expect(String(decoding: segment.data, as: UTF8.self).contains("ac-3"))
    }
}

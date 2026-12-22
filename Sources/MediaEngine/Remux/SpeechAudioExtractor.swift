import AVFoundation
import AudioToolbox
internal import FFmpegLGPL
import Foundation

/// Decodes one sound track of a file to mono 16 kHz 16-bit sound in a CAF file, the form speech recognition takes. FFmpeg's own decoders do
/// FLAC, Opus, Vorbis, MP3, ALAC and PCM; AAC, AC-3 and E-AC-3, which the engine has no decoders of its own for, go through the system's
/// AudioToolbox (the same decoders the system player uses; a surround track comes out as stereo, which the system mixes down itself).
enum SpeechAudioExtractor {
    static let outputRate = 16_000.0
    static let systemCodecs: Set<String> = ["aac", "ac3", "eac3"]

    /// A decoder of the track to mono 16 kHz 16-bit samples: AudioToolbox for AAC, AC-3 and E-AC-3, FFmpeg's for the rest.
    static func makeDecoder(parameters: UnsafePointer<AVCodecParameters>, codecName: String, timeBase: Rational) throws -> any SpeechDecoder {
        systemCodecs.contains(codecName)
            ? try SystemDecoder(parameters: parameters, codecName: codecName)
            : try FFmpegDecoder(parameters: parameters, timeBase: timeBase)
    }

    static func canDecode(_ codecName: String) -> Bool {
        systemCodecs.contains(codecName) || ["flac", "vorbis", "opus", "mp3", "alac"].contains(codecName) || codecName.hasPrefix("pcm_")
            || (codecName == "dts" && MediaEngine.availableProfiles.contains(.dtsCore))     // the DTS core, in the opt-in build
    }

    /// Decodes the whole track; `progress` gets 0 to 1 as the file is read. Blocks: call it on a thread of its own.
    static func extract(from byteSource: any ByteSource, stream: Int, codecName: String, to url: URL, cancellation: CancellationFlag,
                        progress: (@Sendable (Double) -> Void)?) throws {
        let reader = try PacketReader(source: byteSource, cancellation: cancellation, quick: false)      // its progress needs FFmpeg's duration
        guard reader.hasStream(stream) else { throw MediaError.corrupt(detail: "track \(stream) is not in the file when it is opened again") }
        reader.limit(to: [stream])
        let base = reader.timeBase(stream)
        let total = max(Double(reader.format.pointee.duration) / Double(AV_TIME_BASE), 0)
        let sink = try PCMSink(url: url)
        let decoder = try makeDecoder(parameters: reader.parameters(stream), codecName: codecName, timeBase: base)
        var lastReported = -1.0
        while let packet = try reader.next() {
            if cancellation.isCancelled { throw MediaError.cancelled }
            guard packet.stream == stream else { continue }
            try decoder.decode(packet, into: sink)
            if let progress, total > 0 {
                let done = min(base.seconds(packet.pts) / total, 1)
                if done - lastReported >= 0.01 { lastReported = done; progress(done) }
            }
        }
        try decoder.finish(into: sink)
        sink.close()
        progress?(1)
    }
}

extension SpeechAudioExtractor {
    /// Decodes `duration` seconds of the track from `start` on, reading only around that place (a jump, then the packets up to its end).
    /// The decoder starts half a second earlier to warm up; what it gives before `start` is left out. Blocks: call it off the main thread.
    static func sample(from byteSource: any ByteSource, stream: Int, codecName: String, start: TimeInterval, duration: TimeInterval,
                       cancellation: CancellationFlag) throws -> [Int16] {
        let reader = try PacketReader(source: byteSource, cancellation: cancellation)
        guard reader.hasStream(stream) else { throw MediaError.corrupt(detail: "track \(stream) is not in the file when it is opened again") }
        reader.limit(to: [stream])
        let base = reader.timeBase(stream)
        let warmUp = max(start - 0.5, 0)
        if warmUp > 0 { try reader.seek(stream: stream, to: base.ticks(seconds: warmUp)) }
        let wanted = Int((duration * outputRate).rounded())
        let sink = MemorySink(limit: wanted + Int(outputRate * 8))      // the warm-up and what a seek lands before it, at most
        let decoder = try makeDecoder(parameters: reader.parameters(stream), codecName: codecName, timeBase: base)
        var first: Double?
        while let packet = try reader.next() {
            if cancellation.isCancelled { throw MediaError.cancelled }
            guard packet.stream == stream else { continue }
            let time = base.seconds(packet.pts)
            if time < warmUp - 0.05 { continue }                         // a seek lands at or before the place asked for
            if time >= start + duration { break }
            if first == nil { first = time }
            try decoder.decode(packet, into: sink)
        }
        try decoder.finish(into: sink)
        let skip = min(Int((max(start - (first ?? start), 0) * outputRate).rounded()), sink.samples.count)
        return Array(sink.samples[skip...].prefix(wanted))
    }
}

/// Where decoded mono 16 kHz 16-bit samples go.
protocol SampleSink: AnyObject {
    func write(_ samples: UnsafeBufferPointer<Int16>) throws
}

/// Samples kept in memory, at most `limit` of them (a few seconds of a film, for identifying its music).
final class MemorySink: SampleSink {
    private(set) var samples: [Int16] = []
    private let limit: Int
    init(limit: Int) { self.limit = limit; samples.reserveCapacity(min(limit, 1 << 20)) }
    func write(_ samples: UnsafeBufferPointer<Int16>) throws {
        let room = limit - self.samples.count
        guard room > 0 else { return }
        self.samples.append(contentsOf: samples.prefix(room))
    }
}

/// Mono 16 kHz 16-bit samples written to a CAF file.
private final class PCMSink: SampleSink {
    private var file: AVAudioFile?
    private let format: AVAudioFormat

    init(url: URL) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: SpeechAudioExtractor.outputRate, channels: 1, interleaved: true) else {
            throw MediaError.engine(detail: "no sound format")
        }
        self.format = format
        try? FileManager.default.removeItem(at: url)
        file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
    }

    func write(_ samples: UnsafeBufferPointer<Int16>) throws {
        guard !samples.isEmpty, let file, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let target = buffer.int16ChannelData?[0] else { return }
        target.update(from: samples.baseAddress!, count: samples.count)
        buffer.frameLength = AVAudioFrameCount(samples.count)
        try file.write(from: buffer)
    }

    func close() { file = nil }
}

protocol SpeechDecoder {
    func decode(_ packet: MediaPacket, into sink: any SampleSink) throws
    func finish(into sink: any SampleSink) throws
}

/// FFmpeg decoder, with its resampler turning whatever it produces into mono 16 kHz 16-bit.
final class FFmpegDecoder: SpeechDecoder {
    private let context: UnsafeMutablePointer<AVCodecContext>
    private let frame: UnsafeMutablePointer<AVFrame>
    private let input: UnsafeMutablePointer<AVPacket>
    private var swr: OpaquePointer?

    init(parameters: UnsafePointer<AVCodecParameters>, timeBase: Rational) throws {
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id), let context = avcodec_alloc_context3(codec) else {
            throw MediaError.unsupported(detail: "no decoder for this sound")
        }
        self.context = context
        guard avcodec_parameters_to_context(context, parameters) >= 0, avcodec_open2(context, codec, nil) >= 0,
              let frame = av_frame_alloc(), let input = av_packet_alloc() else {
            var pointer: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&pointer)
            throw MediaError.engine(detail: "decoder failed to open")
        }
        context.pointee.pkt_timebase = timeBase.ffmpeg
        self.frame = frame
        self.input = input
    }

    deinit {
        var context: UnsafeMutablePointer<AVCodecContext>? = self.context
        avcodec_free_context(&context)
        var frame: UnsafeMutablePointer<AVFrame>? = self.frame
        av_frame_free(&frame)
        var packet: UnsafeMutablePointer<AVPacket>? = input
        av_packet_free(&packet)
        swr_free(&swr)
    }

    func decode(_ packet: MediaPacket, into sink: any SampleSink) throws {
        guard av_new_packet(input, Int32(packet.data.count)) >= 0 else { return }
        packet.data.copyBytes(to: input.pointee.data, count: packet.data.count)
        input.pointee.pts = packet.pts
        input.pointee.dts = packet.dts
        if packet.skipStart > 0 || packet.skipEnd > 0, let side = av_packet_new_side_data(input, AV_PKT_DATA_SKIP_SAMPLES, 10) {
            UnsafeMutableRawPointer(side).storeBytes(of: UInt32(packet.skipStart).littleEndian, as: UInt32.self)
            UnsafeMutableRawPointer(side).storeBytes(of: UInt32(packet.skipEnd).littleEndian, toByteOffset: 4, as: UInt32.self)
        }
        let sent = avcodec_send_packet(context, input)
        av_packet_unref(input)
        if sent < 0, sent != AVError.again { return }           // a damaged packet is skipped: speech recognition does not need every sample
        try drain(into: sink)
    }

    func finish(into sink: any SampleSink) throws {
        avcodec_send_packet(context, nil)
        try drain(into: sink)
        if let swr {
            // What the resampler still holds.
            var out = [Int16](repeating: 0, count: 4096)
            let count = out.withUnsafeMutableBufferPointer { buffer -> Int32 in
                var plane: UnsafeMutablePointer<UInt8>? = UnsafeMutableRawPointer(buffer.baseAddress!).assumingMemoryBound(to: UInt8.self)
                return swr_convert(swr, &plane, 4096, nil, 0)
            }
            if count > 0 { try out.withUnsafeBufferPointer { try sink.write(UnsafeBufferPointer(rebasing: $0[0..<Int(count)])) } }
        }
    }

    private func drain(into sink: any SampleSink) throws {
        while avcodec_receive_frame(context, frame) >= 0 {
            defer { av_frame_unref(frame) }
            if swr == nil {
                var inLayout = frame.pointee.ch_layout
                if inLayout.order == AV_CHANNEL_ORDER_UNSPEC { av_channel_layout_default(&inLayout, max(inLayout.nb_channels, 1)) }
                var outLayout = AVChannelLayout()
                av_channel_layout_default(&outLayout, 1)
                guard swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_S16, Int32(SpeechAudioExtractor.outputRate), &inLayout,
                                          AVSampleFormat(rawValue: frame.pointee.format), frame.pointee.sample_rate, 0, nil) >= 0,
                      swr_init(swr) >= 0 else { throw MediaError.engine(detail: "resampler failed to start") }
            }
            let capacity = Int(swr_get_out_samples(swr, frame.pointee.nb_samples)) + 64
            var out = [Int16](repeating: 0, count: capacity)
            let produced = out.withUnsafeMutableBufferPointer { buffer -> Int32 in
                var plane: UnsafeMutablePointer<UInt8>? = UnsafeMutableRawPointer(buffer.baseAddress!).assumingMemoryBound(to: UInt8.self)
                let planes = UnsafeRawPointer(frame.pointee.extended_data).assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                return swr_convert(swr, &plane, Int32(capacity), planes, frame.pointee.nb_samples)
            }
            if produced > 0 { try out.withUnsafeBufferPointer { try sink.write(UnsafeBufferPointer(rebasing: $0[0..<Int(produced)])) } }
        }
    }
}

/// AAC, AC-3 and E-AC-3 through AudioToolbox: packets to float sound, every channel mixed to mono and brought to 16 kHz. Sound of more
/// than two channels needs a channel layout on its compressed format (AVFoundation refuses one without), and every channel is mixed in:
/// a film's dialogue is in the centre channel, which a plain conversion to stereo left out (owner, 2026-11-20: Make Subtitles with 5.1).
final class SystemDecoder: SpeechDecoder {
    private let converter: AVAudioConverter
    private let compressed: AVAudioFormat
    private let decoded: AVAudioFormat
    private var toSpeech: AVAudioConverter?
    private let mono: AVAudioFormat
    private let speech: AVAudioFormat

    init(parameters: UnsafePointer<AVCodecParameters>, codecName: String) throws {
        var description = AudioStreamBasicDescription()
        description.mSampleRate = Double(parameters.pointee.sample_rate)
        description.mChannelsPerFrame = UInt32(max(parameters.pointee.ch_layout.nb_channels, 1))
        switch codecName {
        case "aac": description.mFormatID = kAudioFormatMPEG4AAC; description.mFramesPerPacket = 1024
        case "ac3": description.mFormatID = kAudioFormatAC3; description.mFramesPerPacket = 1536
        default: description.mFormatID = kAudioFormatEnhancedAC3; description.mFramesPerPacket = 1536
        }
        let channels = AVAudioChannelCount(description.mChannelsPerFrame)
        let layout = channels > 2 ? AVAudioChannelLayout(layoutTag: Self.layoutTag(channels: channels)) : nil
        let made = layout.map { AVAudioFormat(streamDescription: &description, channelLayout: $0) } ?? AVAudioFormat(streamDescription: &description)
        guard description.mSampleRate > 0, let compressed = made else {
            throw MediaError.unsupported(detail: "this sound has no usable format")
        }
        if codecName == "aac", let extra = parameters.pointee.extradata, parameters.pointee.extradata_size > 0 {
            compressed.magicCookie = Data(bytes: extra, count: Int(parameters.pointee.extradata_size))
        }
        let pcm = layout.map { AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: description.mSampleRate, interleaved: false, channelLayout: $0) }
            ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: description.mSampleRate, channels: channels, interleaved: false)
        guard let decoded = pcm,
              let converter = AVAudioConverter(from: compressed, to: decoded),
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: description.mSampleRate, channels: 1, interleaved: false),
              let speech = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: SpeechAudioExtractor.outputRate, channels: 1, interleaved: true) else {
            throw MediaError.unsupported(detail: "the system cannot decode this sound")
        }
        self.compressed = compressed
        self.decoded = decoded
        self.converter = converter
        self.mono = mono
        self.speech = speech
        toSpeech = AVAudioConverter(from: mono, to: speech)
    }

    func decode(_ packet: MediaPacket, into sink: any SampleSink) throws {
        guard !packet.data.isEmpty else { return }
        let buffer = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: packet.data.count)
        packet.data.copyBytes(to: buffer.data.assumingMemoryBound(to: UInt8.self), count: packet.data.count)
        buffer.byteLength = UInt32(packet.data.count)
        buffer.packetCount = 1
        buffer.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.data.count))
        var given = false
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: decoded, frameCapacity: 4096) else { return }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if given { inputStatus.pointee = .noDataNow; return nil }
                given = true
                inputStatus.pointee = .haveData
                return buffer
            }
            if output.frameLength > 0 { try write(output, into: sink) }
            if status != .haveData || error != nil { break }
        }
    }

    func finish(into sink: any SampleSink) throws {}

    /// A layout for the compressed format: the one the decoder gives 5.1 and 7.1 in (measured for AAC on 2026-11-19: the same levels per
    /// channel whichever layout the input names), else the channels in order. The mix below weighs every channel the same, so the order
    /// does not matter for it.
    static func layoutTag(channels: AVAudioChannelCount) -> AudioChannelLayoutTag {
        switch channels {
        case 6: kAudioChannelLayoutTag_WAVE_5_1_A
        case 8: kAudioChannelLayoutTag_WAVE_7_1
        default: kAudioChannelLayoutTag_DiscreteInOrder | channels
        }
    }

    /// Float sound of any number of channels to mono 16 kHz 16-bit samples: stereo as the mean of its two, more channels added together
    /// at 1/√n each (the centre's dialogue at the level a downmix gives it), clipped to full scale.
    private func write(_ pcm: AVAudioPCMBuffer, into sink: any SampleSink) throws {
        guard let toSpeech, let channels = pcm.floatChannelData, let monoBuffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: pcm.frameLength),
              let target = monoBuffer.floatChannelData?[0] else { return }
        let frames = Int(pcm.frameLength)
        let count = Int(pcm.format.channelCount)
        if count > 2 {
            let weight = 1 / Float(count).squareRoot()
            for index in 0..<frames {
                var sum: Float = 0
                for channel in 0..<count { sum += channels[channel][index] }
                target[index] = min(max(sum * weight, -1), 1)
            }
        } else if count == 2 {
            for index in 0..<frames { target[index] = (channels[0][index] + channels[1][index]) * 0.5 }
        } else {
            target.update(from: channels[0], count: frames)
        }
        monoBuffer.frameLength = pcm.frameLength
        let capacity = AVAudioFrameCount(Double(frames) * SpeechAudioExtractor.outputRate / mono.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: speech, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        toSpeech.convert(to: out, error: &error) { _, inputStatus in
            if given { inputStatus.pointee = .noDataNow; return nil }
            given = true
            inputStatus.pointee = .haveData
            return monoBuffer
        }
        if let samples = out.int16ChannelData?[0], out.frameLength > 0 {
            try sink.write(UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))
        }
    }
}

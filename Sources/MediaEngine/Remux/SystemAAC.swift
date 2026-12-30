import AVFoundation
internal import FFmpegLGPL
import Foundation

/// What Apple's decoder needs to know to decode an AAC track (``SoundProcessing/Route/system``), read from the track's header (the
/// AudioSpecificConfig, ISO/IEC 14496-3, 1.6.2.1): AAC-LC, and HE-AAC with its two additions, SBR (the treble is rebuilt from a few numbers; the
/// sound comes out at twice the rate of what is stored) and, in version 2, PS (the same for the stereo).
///
/// HE-AAC is written in three ways: said first (object type 5 or 29), said behind a header that otherwise reads as AAC-LC, so that old players
/// play it without its treble, or not at all, when only the container's rate is twice the header's. Apple's decoder gives the same samples for each
/// (measured 2026-12-30), once the header says it. The second way was taken for AAC-LC until that day: decoding failed, and a film with such a
/// track did not open while a sound processor was set (the app's Jira EGA-311).
struct SystemAAC: Equatable {
    enum Version { case lc, he, heV2 }

    let version: Version
    /// Of the decoded sound.
    let rate: Int
    let channels: Int
    /// The header for the decoder, in which HE-AAC is always said.
    let header: [UInt8]

    /// `nil`: another kind of AAC, or more channels than were checked.
    init?(_ parameters: UnsafePointer<AVCodecParameters>) {
        guard parameters.pointee.codec_id == AV_CODEC_ID_AAC, let extra = parameters.pointee.extradata, parameters.pointee.extradata_size >= 2 else { return nil }
        self.init(header: Array(UnsafeBufferPointer(start: extra, count: Int(parameters.pointee.extradata_size))),
                  rate: Int(parameters.pointee.sample_rate), channels: Int(parameters.pointee.ch_layout.nb_channels))
    }

    /// `rate` and `channels`: what the container says.
    init?(header: [UInt8], rate: Int, channels: Int) {
        var bits = Bits(header)
        var type = bits.next(5)
        let coreRate = bits.rate()
        // The header's own channels: FFmpeg's decoder, where it is built in, says two for one channel of HE-AAC, which could turn out to be
        // version 2. 0: described elsewhere in the stream, so what the container says.
        let stored = bits.next(4), channels = stored == 0 ? channels : stored == 7 ? 8 : stored
        var sbr = type == 5 || type == 29, ps = type == 29
        var decodedRate = coreRate
        if sbr {
            decodedRate = bits.rate()
            type = bits.next(5)
        }
        // AAC-LC in frames of 1024 samples; one, two or six channels are what was checked.
        guard type == 2, let core = coreRate, bits.next(1) == 0, rate > 0, [1, 2, 6].contains(channels) else { return nil }
        if !sbr {
            // Behind the header: 0x2B7, object type 5, "yes", the rate; 0x548 and "yes" for PS.
            _ = bits.next(1) == 1 ? bits.next(14) : 0
            _ = bits.next(1)
            if bits.next(11) == 0x2B7, bits.next(5) == 5, bits.next(1) == 1 {
                sbr = true
                decodedRate = bits.rate()
                ps = bits.next(11) == 0x548 && bits.next(1) == 1
            }
        }
        var header = header
        if !sbr, rate == 2 * core, let index = Self.rates.firstIndex(of: rate) {
            sbr = true
            decodedRate = rate
            header = Array(header.prefix(2)) + [0x56, 0xE5, 0x80 | UInt8(index) << 3]
        }
        guard let decodedRate, decodedRate == (sbr ? 2 * core : rate) else { return nil }
        version = ps ? .heV2 : sbr ? .he : .lc
        self.rate = decodedRate
        self.channels = ps ? 2 : channels
        self.header = header
    }

    var framesPerPacket: Int { version == .lc ? 1024 : 2048 }

    /// Seconds of sound before a piece that bring a new decoder into step. The numbers SBR needs come with a header that encoders repeat
    /// only now and then: Apple's once a second, and before it the treble is missing (measured 2026-12-30: 0.85 s of sound before left
    /// differences, 1.02 s none but those of the noise that SBR makes up).
    var prerollSeconds: Double { version == .lc ? 0.2 : 1.1 }

    private static let rates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]

    private struct Bits {
        private let bytes: [UInt8]
        private var place = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        /// The next `count` bits; past the end 0.
        mutating func next(_ count: Int) -> Int {
            var value = 0
            for _ in 0..<count {
                value = value << 1 | (place / 8 < bytes.count ? Int(bytes[place / 8] >> UInt8(7 - place % 8) & 1) : 0)
                place += 1
            }
            return value
        }

        mutating func rate() -> Int? {
            let index = next(4)
            return index == 15 ? next(24) : SystemAAC.rates.indices.contains(index) ? SystemAAC.rates[index] : nil
        }
    }
}

/// AAC packets to planar float through Apple's AudioToolbox, in step with them: a packet gives its own samples at once. With HE-AAC the first
/// packet gives 962 samples less, and every later one gives sound that begins that much before it (measured 2026-12-30); ``samplesHeld``
/// counts them. In FFmpeg's channel order (5.1 comes out as L R C LFE Ls Rs whatever layout the input format claims; measured 2026-11-19 for
/// AAC-LC, 2026-12-30 for HE-AAC).
final class SystemAACDecoder {
    private let converter: AVAudioConverter
    private let compressed: AVAudioFormat
    private let decoded: AVAudioFormat
    private let framesPerPacket: Int
    /// Samples of the packets given so far that have not come out yet.
    private(set) var samplesHeld = 0

    init(_ format: SystemAAC) throws {
        framesPerPacket = format.framesPerPacket
        let tag = format.channels == 1 ? kAudioChannelLayoutTag_Mono
            : format.channels == 2 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_WAVE_5_1_A
        var description = AudioStreamBasicDescription()
        description.mSampleRate = Double(format.rate)
        description.mChannelsPerFrame = UInt32(format.channels)
        description.mFormatID = switch format.version {
        case .lc: kAudioFormatMPEG4AAC
        case .he: kAudioFormatMPEG4AAC_HE
        case .heV2: kAudioFormatMPEG4AAC_HE_V2
        }
        description.mFramesPerPacket = UInt32(format.framesPerPacket)
        // A compressed format of more than two channels needs a layout to exist; the decoder takes its own from the stream and maps it
        // to the output's (measured: the same levels per channel whichever 5.1 layout the input names).
        guard let layout = AVAudioChannelLayout(layoutTag: tag),
              let compressed = AVAudioFormat(streamDescription: &description, channelLayout: layout) else {
            throw MediaError.unsupported(detail: "this AAC track has no usable format")
        }
        compressed.magicCookie = Data(format.header)
        let decoded = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: description.mSampleRate, interleaved: false, channelLayout: layout)
        guard let converter = AVAudioConverter(from: compressed, to: decoded) else {
            throw MediaError.unsupported(detail: "the system cannot decode this AAC track")
        }
        self.compressed = compressed
        self.decoded = decoded
        self.converter = converter
    }

    func decode(_ packet: MediaPacket, into sink: (AVAudioPCMBuffer) throws -> Void) throws {
        guard !packet.data.isEmpty else { return }
        let buffer = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: packet.data.count)
        packet.data.copyBytes(to: buffer.data.assumingMemoryBound(to: UInt8.self), count: packet.data.count)
        buffer.byteLength = UInt32(packet.data.count)
        buffer.packetCount = 1
        buffer.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.data.count))
        samplesHeld += framesPerPacket
        var given = false
        try pull(into: sink) { status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
    }

    private func pull(into sink: (AVAudioPCMBuffer) throws -> Void,
                      input: @escaping (UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer?) throws {
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: decoded, frameCapacity: 4096) else { return }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in input(inputStatus) }
            if let error { throw MediaError.corrupt(detail: "audio decode failed: \(error.localizedDescription)") }
            samplesHeld -= Int(output.frameLength)
            if output.frameLength > 0 { try sink(output) }
            if status != .haveData || output.frameLength == 0 { return }
        }
    }
}

import AVFoundation
import FFmpegLGPL
import Foundation
import Testing
@testable import MediaEngine

/// Multiplies every sample by `gain`.
private final class Volume: SoundProcessor, SoundStage {
    let gain: Float
    init(_ gain: Float) { self.gain = gain }
    func makeStage(sampleRate: Double, channels: Int) -> any SoundStage { self }
    func process(_ channels: UnsafeMutableBufferPointer<UnsafeMutablePointer<Float>>, frames: Int) {
        for plane in channels { for index in 0..<frames { plane[index] *= gain } }
    }
}

/// HE-AAC and MP3 through a sound processor (the app's Jira EGA-311), with sound made here (``GeneratedSound``) and added to a film.
@Suite("Sound processor: HE-AAC and MP3", .serialized, .timeLimit(.minutes(3)))
struct SoundProcessorFormatsTests {
    enum Sound: String, CaseIterable, Sendable {
        case heStereo, heMono, heSurround, heVersion2, he44, mp3

        func data() throws -> Data {
            switch self {
            case .heStereo: try GeneratedSound.heAAC()
            case .heMono: try GeneratedSound.heAAC(channels: 1)
            case .heSurround: try GeneratedSound.heAAC(channels: 6)
            case .heVersion2: try GeneratedSound.heAAC(version2: true)
            case .he44: try GeneratedSound.heAAC(rate: 44_100)
            case .mp3: GeneratedSound.mp3()
            }
        }

        var channels: Int { self == .heSurround ? 6 : self == .heMono || self == .mp3 ? 1 : 2 }
    }

    @Test("the header of an AAC track: plain AAC, HE-AAC said first, behind the header or only by the container's rate, and what is left alone", arguments: [
        Header([0x11, 0x90], 48_000, 2, .lc, 48_000, 2), Header([0x11, 0x90, 0x56, 0xE5, 0x00], 48_000, 2, .lc, 48_000, 2),
        Header([0x13, 0x10, 0x56, 0xE5, 0x98], 48_000, 2, .he, 48_000, 2), Header([0x2B, 0x11, 0x88, 0x00], 48_000, 2, .he, 48_000, 2),
        Header([0x13, 0x10], 48_000, 2, .he, 48_000, 2), Header([0x13, 0x90, 0x56, 0xE5, 0xA0], 44_100, 2, .he, 44_100, 2),
        Header([0x13, 0x08, 0x56, 0xE5, 0x9D, 0x48, 0x80], 48_000, 1, .heV2, 48_000, 2), Header([0xEB, 0x09, 0x88, 0x00], 48_000, 1, .heV2, 48_000, 2),
        Header([0x13, 0x10, 0x56, 0xE5, 0x98], 24_000, 2, .he, 48_000, 2),                                // the container names the stored rate
        Header([0x13, 0x08, 0x56, 0xE5, 0x98], 48_000, 2, .he, 48_000, 1),                                // FFmpeg's decoder says two channels
        Header([0x11, 0x80], 48_000, 2, .lc, 48_000, 2),                                                  // the channels are described in the stream
        Header([0x13, 0x10], 24_000, 2, .lc, 24_000, 2), Header([0x13, 0x30, 0x56, 0xE5, 0x98], 48_000, 6, .he, 48_000, 6),
        Header([0x0A, 0x10], 48_000, 2), Header([0x11, 0x94], 48_000, 2), Header([0x11, 0xB8], 48_000, 8), Header([0x11, 0x90], 44_100, 2),
        Header([0x17, 0x80, 0x00], 48_000, 2), Header([0x12], 0, 2), Header([], 48_000, 2),
    ])
    func header(_ header: Header) {
        let read = SystemAAC(header: header.bytes, rate: header.rate, channels: header.channels)
        #expect(read?.version == header.version && read?.rate == header.decodedRate && read?.channels == header.decodedChannels, "\(String(describing: read))")
        #expect(read.map { SystemAAC(header: $0.header, rate: $0.rate, channels: header.channels)?.version == header.version } ?? true, "the decoder's header says it")
    }

    struct Header: Sendable, CustomTestStringConvertible {
        var bytes: [UInt8], rate: Int, channels: Int
        var version: SystemAAC.Version?, decodedRate: Int?, decodedChannels: Int?

        init(_ bytes: [UInt8], _ rate: Int, _ channels: Int, _ version: SystemAAC.Version? = nil, _ decodedRate: Int? = nil, _ decodedChannels: Int? = nil) {
            (self.bytes, self.rate, self.channels, self.version, self.decodedRate, self.decodedChannels) = (bytes, rate, channels, version, decodedRate, decodedChannels)
        }

        var testDescription: String { bytes.map { String($0, radix: 16) }.joined(separator: " ") + " at \(rate) Hz, \(channels)" }
    }

    @Test("pieces made one at a time, with their warm-up, join into the whole: no gap, no sample twice", arguments: [Sound.heStereo, .he44, .heVersion2, .mp3])
    func piecesJoin(sound: Sound) throws {
        let reader = try PacketReader(source: DataByteSource(try sound.data()), cancellation: CancellationFlag())
        var packets: [MediaPacket] = []
        while let packet = try reader.next() { packets.append(packet) }
        let base = reader.timeBase(0)
        let transcoder = try AudioTranscoder(parameters: reader.parameters(0), sourceTimeBase: base, processor: Volume(1), systemAAC: SystemAAC(reader.parameters(0)))
        #expect(transcoder.channels == sound.channels)
        let cut = try #require(packets.firstIndex { base.seconds($0.pts) >= 4 })
        let warmUp = Array(packets[..<cut].filter { base.seconds($0.pts) >= 4 - transcoder.prerollSeconds })
        let whole = try transcoder.transcode(packets, stream: 0)
        let first = try transcoder.transcode(Array(packets[..<cut]), stream: 0), second = try transcoder.transcode(Array(packets[cut...]), preroll: warmUp, stream: 0)
        let firstEnd = try #require(first.last.map { $0.pts + $0.duration }), start = try #require(second.first?.pts)
        #expect(abs(firstEnd - start) <= 1, "the first piece ends at \(firstEnd), the second begins at \(start)")

        let parameters = try transcoder.makeEncodedParameters()
        defer { var pointer: UnsafeMutablePointer<AVCodecParameters>? = parameters; avcodec_parameters_free(&pointer) }
        let all = try decodeToS32(parameters, packets: whole).samples
        let joined = try decodeToS32(parameters, packets: first).samples + decodeToS32(parameters, packets: second).samples
        #expect(all.count == joined.count, "\(all.count) samples in one, \(joined.count) in two")
        let place = Int(start - (whole.first?.pts ?? 0)) * transcoder.channels
        let around = (place - 200)..<min(place + 40_000, all.count, joined.count)
        let level = around.reduce(0.0) { $0 + abs(Double(all[$1])) }, difference = around.reduce(0.0) { $0 + abs(Double(all[$1]) - Double(joined[$1])) }
        #expect(level > 0 && difference / level < 0.02, "\(difference / level) of the sound where the pieces meet is different")
    }

    private func session(_ sound: Sound, gain: Float) async throws -> RemuxSession {
        let track = try await AudioTrack(source: MediaSource(byteSource: DataByteSource(try sound.data())), name: "Sound")
        let info = try await Fixture.probe("fixture-opus-vorbis")                                          // 14 s in three segments
        return try RemuxSession(source: FileByteSource(url: Fixture.url("fixture-opus-vorbis")), info: info, cancellation: CancellationFlag(),
                                externalAudio: [track], soundProcessor: Volume(gain))
    }

    /// A sound file as the system decodes it: planar samples per channel and the time of the first one.
    private func decoded(_ data: Data, named name: String) async throws -> (channels: [[Float]], start: Double, rate: Double) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let asset = AVURLAsset(url: file)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first, "the system finds no sound in \(name)")
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var samples: [Float] = [], start: Double?, width = 1, rate = 0.0
        while let ready = try await provider.next() {
            try ready.withUnsafeSampleBuffer { buffer in
                if start == nil { start = buffer.presentationTimeStamp.seconds }
                if let description = buffer.formatDescription?.audioStreamBasicDescription { (width, rate) = (Int(description.mChannelsPerFrame), description.mSampleRate) }
                guard let block = buffer.dataBuffer else { return }
                var part = [Float](repeating: 0, count: block.dataLength / 4)
                try part.withUnsafeMutableBytes { try block.copyDataBytes(to: $0) }
                samples += part
            }
        }
        let planes = (0..<width).map { channel in stride(from: channel, to: samples.count, by: width).map { samples[$0] } }
        return (planes, try #require(start), rate)
    }

    /// How many samples `other` lies behind `one` around `place`, and how much of the sound is then different.
    private func shift(_ one: [Float], _ other: [Float], at place: Int, reach: Int = 2400) -> (samples: Int, difference: Double) {
        let window = stride(from: place, to: place + 3000, by: 3)
        let level = window.reduce(0.0) { $0 + Double(abs(one[$1])) }
        var best = (0, Double.infinity)
        for step in -reach...reach where place + step >= 0 && place + 3000 + step < other.count {
            let difference = window.reduce(0.0) { $0 + Double(abs(one[$1] - other[$1 + step])) }
            if difference < best.1 { best = (step, difference) }
        }
        return (best.0, best.1 / max(level, 0.001))
    }

    @Test("the track is served through the processor in every piece, with its channels, at half the volume and in time with the file it comes from", arguments: Sound.allCases)
    func reached(sound: Sound) async throws {
        let session = try await session(sound, gain: 0.5)
        defer { session.close() }
        let copy = try #require(session.soundCopy(of: 20_000, slot: 0), "the processor does not reach \(sound)")
        let source = try await decoded(try sound.data(), named: sound == .mp3 ? "sound.mp3" : "sound.m4a")
        let header = try #require(try session.resource(path: "audio-\(copy)-init.mp4")).data
        // Each piece by itself: the second one (from 6 s) with its warm-up, on its own place in time.
        for (piece, seconds) in [(0, 3.0), (1, 6.1), (1, 7.0)] {
            let data = try #require(try session.resource(path: "audio-\(copy)-\(piece).m4s")).data
            let start = Double(try #require(fragmentFacts(data)).baseDecodeTime) / Double(session.timescale(copy)) - session.mediaShift
            let changed = try await decoded(header + data, named: "piece.mp4")                    // its samples from 0 on
            #expect(changed.channels.count == sound.channels && source.channels.count == sound.channels && changed.rate == source.rate, "\(changed.channels.count) channels at \(changed.rate) Hz")
            let place = Int((seconds - source.start) * source.rate)
            let offset = Int(((start - source.start) * source.rate).rounded())
            for channel in 0..<min(source.channels.count, changed.channels.count) {
                // The piece moved to where it belongs, and as loud as the file.
                var moved = [Float](repeating: 0, count: max(offset, 0))
                moved += changed.channels[channel].dropFirst(max(-offset, 0)).map { $0 * 2 }
                let found = shift(source.channels[channel], moved, at: place)
                #expect(found.difference < 0.05, "\(sound), channel \(channel) at \(seconds) s: \(found.difference) of the sound is different")
                // The first piece of a file that begins before 0 (the encoder's run-up) is served up to one packet late.
                #expect(abs(Double(found.samples)) / source.rate < (piece == 0 ? 0.047 : 0.012), "\(sound), channel \(channel) at \(seconds) s: \(found.samples) samples late")
            }
        }
    }

    @Test("a piece after a jump, without the sound before it, is whole and as long as it should be", arguments: [Sound.heStereo, .mp3])
    func coldStart(sound: Sound) throws {
        let reader = try PacketReader(source: DataByteSource(try sound.data()), cancellation: CancellationFlag())
        var packets: [MediaPacket] = []
        while let packet = try reader.next() { packets.append(packet) }
        let base = reader.timeBase(0)
        let transcoder = try AudioTranscoder(parameters: reader.parameters(0), sourceTimeBase: base, processor: Volume(1), systemAAC: SystemAAC(reader.parameters(0)))
        let from = try #require(packets.firstIndex { base.seconds($0.pts) >= 4 })
        let piece = try transcoder.transcode(Array(packets[from...]), stream: 0)
        let start = Double(try #require(piece.first?.pts)) / Double(transcoder.sampleRate)
        let length = Double(piece.reduce(0) { $0 + $1.duration }) / Double(transcoder.sampleRate)
        #expect(abs(start - base.seconds(packets[from].pts)) < 0.03 && abs(length - (base.seconds(packets.last?.pts ?? 0) - base.seconds(packets[from].pts))) < 0.06, "from \(start) s, \(length) s long")
    }
}

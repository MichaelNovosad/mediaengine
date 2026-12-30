import AVFoundation
import Foundation

/// Sound files made for a test, in formats the fixture tools write none of: HE-AAC through Apple's encoder and MP3 frames put together by hand.
/// Both change their tone all the time, so that a shift in time shows.
enum GeneratedSound {
    /// An `.m4a` with HE-AAC (v2: `version2`, from two channels). Every channel has its own tone, the last of six (LFE) a low one.
    static func heAAC(channels: Int = 2, version2: Bool = false, seconds: Double = 8, rate: Double = 48_000) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("generated-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let tag = channels == 1 ? kAudioChannelLayoutTag_Mono : channels == 2 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_MPEG_5_1_D
        guard let layout = AVAudioChannelLayout(layoutTag: tag) else { throw CocoaError(.featureUnsupported) }
        // Closed (and so written) when the scope ends.
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: version2 ? kAudioFormatMPEG4AAC_HE_V2 : kAudioFormatMPEG4AAC_HE, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: version2 || channels == 1 ? 32_000 : channels == 2 ? 64_000 : 160_000,
                AVChannelLayoutKey: Data(bytes: layout.layout, count: MemoryLayout<AudioChannelLayout>.size),
            ])
            let frames = AVAudioFrameCount(seconds * rate)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames), let planes = buffer.floatChannelData else {
                throw CocoaError(.featureUnsupported)
            }
            buffer.frameLength = frames
            for channel in 0..<channels {
                var phase = 0.0
                for index in 0..<Int(frames) {
                    let time = Double(index) / rate
                    // A tone that glides up and down, never twice the same within the file.
                    let tone = channel == 5 ? 60 + 20 * sin(time * 2.1) : 500 + 100 * Double(channel) + 300 * sin(time * 2.1) + 25 * time
                    phase += 2 * .pi * tone / rate
                    planes[channel][index] = Float(0.4 * sin(phase))
                }
            }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    /// Raw MP3 frames (MPEG-1 Layer III, mono, 48 kHz, 128 kbit/s, 24 ms each): one spectral line per frame, a different one each time. The data
    /// of most frames lies up to 500 bytes before their header, in the room the frames before left over (the "bit reservoir"), as encoders do:
    /// a decoder that starts at such a frame has not got its data.
    static func mp3(seconds: Double = 8) -> Data {
        let frameBytes = 384, headerBytes = 4 + 17, room = frameBytes - headerBytes
        let count = Int(seconds / 0.024)
        var stored = [UInt8](repeating: 0, count: count * room + 512)              // the data of all frames, without headers
        var back = 0, end = 0
        var sides: [[UInt8]] = []
        for frame in 0..<count {
            let line = 2 * (8 + (frame * 7) % 31)                                         // even: 340 Hz to 2.9 kHz
            var main = Bits()
            var granules: [Int] = []
            for _ in 0..<2 {
                let before = main.count
                for _ in 0..<(line / 2) { main.put(1, 1) }                                // Huffman table 1: the pair (0, 0)
                main.put(0b010, 3)                                                        // the pair (1, 0) and its sign: plus
                granules.append(main.count - before)
            }
            let bytes = main.bytes
            back = min(500, frame * room - end)
            let start = frame * room - back
            stored.replaceSubrange(start..<(start + bytes.count), with: bytes)
            end = start + bytes.count
            var side = Bits()
            side.put(back, 9); side.put(0, 5); side.put(0, 4)
            for length in granules {
                side.put(length, 12); side.put(line / 2 + 1, 9); side.put(202, 8)         // bits, pairs, gain
                side.put(0, 4); side.put(0, 1)                                            // no scale factors, long blocks
                for _ in 0..<3 { side.put(1, 5) }                                         // table 1 in every region
                side.put(7, 4); side.put(7, 3); side.put(0, 3)
            }
            sides.append(side.bytes)
        }
        var file = Data(capacity: count * frameBytes)
        for frame in 0..<count {
            file.append(contentsOf: [0xFF, 0xFB, 0x94, 0xC0] + sides[frame] + stored[(frame * room)..<((frame + 1) * room)])
        }
        return file
    }

    private struct Bits {
        private(set) var bytes: [UInt8] = []
        private(set) var count = 0

        mutating func put(_ value: Int, _ width: Int) {
            for bit in (0..<width).reversed() {
                if count % 8 == 0 { bytes.append(0) }
                if value >> bit & 1 == 1 { bytes[count / 8] |= 0x80 >> UInt8(count % 8) }
                count += 1
            }
        }
    }
}

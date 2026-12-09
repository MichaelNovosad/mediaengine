import AVFoundation
import Foundation

/// A few seconds of a film's sound, mono, as ``PlaybackSession/soundSample(of:from:duration:)`` decodes it.
public struct SoundSample: Sendable, Equatable {
    /// 16-bit samples, one channel.
    public let samples: [Int16]
    /// Samples a second (16,000).
    public let sampleRate: Double
    /// Where the first sample is on the film's timeline, in seconds.
    public let start: TimeInterval

    public init(samples: [Int16], sampleRate: Double, start: TimeInterval) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.start = start
    }

    /// How long the sample lasts, in seconds.
    public var duration: TimeInterval { sampleRate > 0 ? Double(samples.count) / sampleRate : 0 }

    /// The samples as 32-bit float PCM in one channel (the form ShazamKit's signature generator and most of AVFoundation take); `nil` when
    /// there are none.
    public func floatBuffer() -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        for (index, sample) in samples.enumerated() { channel[index] = Float(sample) / 32_768 }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }
}

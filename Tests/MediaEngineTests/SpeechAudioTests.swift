import AVFoundation
import Foundation
import Testing
@testable import MediaEngine

@Suite("Sound for speech recognition", .serialized)
struct SpeechAudioTests {
    private func temporaryURL() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString).caf") }

    /// Length in seconds and the loudest sample (0 to 1) of a file.
    private func measure(_ url: URL) throws -> (seconds: Double, rate: Double, channels: Int, peak: Float) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        var peak: Float = 0
        if let data = buffer.floatChannelData?[0] { for index in 0..<Int(buffer.frameLength) { peak = max(peak, abs(data[index])) } }
        return (Double(file.length) / file.fileFormat.sampleRate, file.fileFormat.sampleRate, Int(file.fileFormat.channelCount), peak)
    }

    @Test("every sound track the engine can read comes out as mono 16 kHz sound of the right length that is not silent", arguments: [
        "fixture-basic", "fixture-hevc", "fixture-opus-vorbis", "fixture-flac24",
        "fixture-speech-51",                     // 5.1 AC-3, the voice only in the centre channel: refused, then silent, before 2026-11-20
    ])
    func decodes(_ name: String) async throws {
        let session = try await PlaybackSession(url: Fixture.url(name))
        defer { session.close() }
        let choices = session.audioChoices.filter { session.canExtractSpeechAudio(of: $0) }
        #expect(!choices.isEmpty, "\(name): \(session.audioChoices.map(\.codec))")
        for choice in choices {
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let last = Mutex2()
            try await session.extractSpeechAudio(of: choice, to: url) { last.set($0) }
            let result = try measure(url)
            let expected = try #require(session.duration)
            #expect(result.rate == 16_000 && result.channels == 1, "\(name) \(choice.codec): \(result)")
            #expect(abs(result.seconds - expected) < 0.5, "\(name) \(choice.codec): \(result.seconds) s of \(expected) s")
            #expect(result.peak > 0.01, "\(name) \(choice.codec) is silent")
            #expect(last.value == 1, "progress reached the end")
        }
    }

    @Test("a few seconds of a track come from the place asked for, mono 16 kHz, as the whole track has them there (for What Song Is This?)",
          arguments: ["fixture-speech", "fixture-basic", "fixture-speech-51"])
    func stretch(_ name: String) async throws {
        let session = try await PlaybackSession(url: Fixture.url(name))
        defer { session.close() }
        let choice = try #require(session.audioChoices.first { session.canExtractSpeechAudio(of: $0) })
        let duration = try #require(session.duration)
        let start = min(1.0, duration / 3)
        let length = min(2.0, duration - start - 0.2)
        let sample = try await session.soundSample(of: choice, from: start, duration: length)
        #expect(sample.sampleRate == 16_000 && sample.start == start)
        #expect(abs(sample.duration - length) < 0.05, "\(name): \(sample.duration) s for \(length) s")
        #expect(sample.samples.map { abs(Int($0)) }.max() ?? 0 > 300, "\(name): silent")
        let buffer = try #require(sample.floatBuffer())
        #expect(buffer.format.sampleRate == 16_000 && buffer.format.channelCount == 1 && Int(buffer.frameLength) == sample.samples.count)

        // The same seconds cut from the whole track: the stretch lines up with them within 0.1 s. AAC decoded from the start keeps its
        // decoder delay (2112 samples, about 45 ms) and a stretch decoded from the middle does not: fixture-basic's AAC is 58 ms apart.
        // For naming a song a tenth of a second does not matter.
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try await session.extractSpeechAudio(of: choice, to: url)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let whole = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: whole)
        let all = Array(UnsafeBufferPointer(start: whole.int16ChannelData?[0], count: Int(whole.frameLength)))
        let at = Int(start * 16_000)
        func score(_ lag: Int) -> Double {
            var sum = 0.0
            var index = 0
            while index < sample.samples.count {
                let other = at + index + lag
                if other >= 0, other < all.count { sum += Double(sample.samples[index]) * Double(all[other]) }
                index += 4
            }
            return sum
        }
        let lags = stride(from: -3_200, through: 3_200, by: 16).map { $0 }
        let best = try #require(lags.max { score($0) < score($1) })
        #expect(abs(best) <= 1_600, "\(name): the stretch is \(Double(best) / 16_000) s away from its place")
    }

    @Test("near the end of the film the stretch is shorter; one from the start works too")
    func stretchEnds() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-speech"))
        defer { session.close() }
        let choice = try #require(session.audioChoices.first { session.canExtractSpeechAudio(of: $0) })
        let duration = try #require(session.duration)
        let late = try await session.soundSample(of: choice, from: duration - 0.5, duration: 3)
        #expect(late.duration < 0.6, "\(late.duration) s")
        let early = try await session.soundSample(of: choice, from: 0, duration: 1)
        #expect(abs(early.duration - 1) < 0.05)
        let other = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { other.close() }
        let subtitle = try #require(other.subtitleChoices.first)
        await #expect(throws: MediaError.self) { _ = try await other.soundSample(of: subtitle, from: 0, duration: 1) }
    }

    @Test("a sound track that is not the video's own, or that cannot be decoded, is refused")
    func refused() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { session.close() }
        let subtitle = try #require(session.subtitleChoices.first)
        #expect(!session.canExtractSpeechAudio(of: subtitle))
        await #expect(throws: MediaError.self) { try await session.extractSpeechAudio(of: subtitle, to: self.temporaryURL()) }
    }

    @Test("stopping the task stops the decoding and no half-written promise is made")
    func cancelled() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { session.close() }
        let choice = try #require(session.audioChoices.first { session.canExtractSpeechAudio(of: $0) })
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let task = Task { try await session.extractSpeechAudio(of: choice, to: url) }
        task.cancel()
        // Either it was stopped or it was so short that it was done: both leave no error other than cancellation.
        do { try await task.value } catch { #expect(error as? MediaError == .cancelled || error is CancellationError, "\(error)") }
    }
}

/// A number that a background thread writes and a test reads.
private final class Mutex2: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0.0
    func set(_ value: Double) { lock.lock(); stored = value; lock.unlock() }
    var value: Double { lock.lock(); defer { lock.unlock() }; return stored }
}

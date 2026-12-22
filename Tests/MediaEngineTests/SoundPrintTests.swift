import Foundation
import Synchronization
import Testing
@testable import MediaEngine

@Suite("Sound fingerprints")
struct SoundPrintTests {
    /// Sound like music: a new pair of tones every 0.2 s between 300 and 2,000 Hz, picked by a seeded generator.
    static func tune(seconds: Double, seed: UInt64) -> [Float] {
        var random = SplitMix64(state: seed)
        let rate = SoundPrinter.sampleRate
        let total = Int(seconds * rate), note = Int(0.2 * rate)
        var out = [Float](repeating: 0, count: total)
        var index = 0, phase1 = 0.0, phase2 = 0.0
        while index < total {
            let f1 = 300 + Double(random.next() % 1700), f2 = 300 + Double(random.next() % 1700)
            let level = 0.1 + Double(random.next() % 100) / 400
            var k = 0
            while k < note, index < total {
                phase1 += 2 * .pi * f1 / rate
                phase2 += 2 * .pi * f2 / rate
                out[index] = Float(level * (sin(phase1) + 0.6 * sin(phase2)))
                k += 1
                index += 1
            }
        }
        return out
    }

    /// An "episode": its own sound with a shared song placed at `at` seconds.
    static func episode(seconds: Double, seed: UInt64, song: [Float], at: Double) -> [Float] {
        var sound = tune(seconds: seconds, seed: seed)
        let start = Int(at * SoundPrinter.sampleRate)
        sound.replaceSubrange(start..<(start + song.count), with: song)
        return sound
    }

    /// Feeds sound to a printer in pieces of a few seconds, in a shuffled order, as a film read with jumps is heard.
    static func print(_ sound: [Float], duration: Double, shuffled seed: UInt64? = nil) -> SoundPrinter {
        let printer = SoundPrinter(duration: duration)
        let piece = Int(3.7 * SoundPrinter.sampleRate)
        var starts = Array(stride(from: 0, to: sound.count, by: piece))
        if let seed { var random = SplitMix64(state: seed); starts.shuffle(using: &random) }
        for start in starts {
            printer.add(Array(sound[start..<min(start + piece, sound.count)]), at: Double(start) / SoundPrinter.sampleRate)
        }
        return printer
    }

    @Test("two episodes that share a song are matched where it is, to within half a second, whatever order their sound came in")
    func sharedSong() throws {
        let song = Self.tune(seconds: 40, seed: 7)
        let first = Self.print(Self.episode(seconds: 150, seed: 1, song: song, at: 20), duration: 150, shuffled: 3).print
        let second = Self.print(Self.episode(seconds: 150, seed: 2, song: song, at: 75), duration: 150).print
        let found = try #require(SoundPrint.longestShared(first, 0..<150, second, 0..<150))
        #expect(abs(found.a.lowerBound - 20) < 0.5 && abs(found.a.upperBound - 60) < 0.5, "\(found)")
        #expect(abs(found.b.lowerBound - 75) < 0.5 && abs(found.b.upperBound - 115) < 0.5, "\(found)")
        #expect(found.errorRate < 0.2)
        // Only inside the windows asked for.
        #expect(SoundPrint.longestShared(first, 0..<150, second, 0..<70) == nil)
    }

    @Test("episodes that share nothing give no match")
    func nothingShared() {
        let first = Self.print(Self.tune(seconds: 120, seed: 11), duration: 120).print
        let second = Self.print(Self.tune(seconds: 120, seed: 12), duration: 120).print
        #expect(SoundPrint.longestShared(first, 0..<120, second, 0..<120) == nil)
    }

    @Test("sound heard in pieces and in any order gives the frames sound heard at once gives, but for a few where pieces meet")
    func piecesInAnyOrder() {
        let sound = Self.tune(seconds: 60, seed: 5)
        let whole = SoundPrinter(duration: 60)
        whole.add(sound, at: 0)
        let pieces = Self.print(sound, duration: 60, shuffled: 9)
        let expected = whole.print, heard = pieces.print
        #expect(expected.runs.count == 1)
        #expect(expected.frameCount >= Int(59.5 * SoundPrint.framesPerSecond))
        // Pieces heard before the one ahead of them lose the two frames whose window crosses the join, at most.
        #expect(heard.frameCount >= expected.frameCount - 2 * 17, "\(heard.frameCount) of \(expected.frameCount)")
        for run in heard.runs {
            for (index, frame) in run.frames.enumerated() {
                let number = run.first + index
                let other = expected.runs[0].frames[number - expected.runs[0].first]
                #expect(frame == other, "frame \(number)")
            }
        }
    }

    @Test("a fingerprint is written as bytes and read back the same")
    func coding() throws {
        var print = SoundPrint()
        print.add([1, 2, 3], from: 10)
        print.add([7, 8], from: 40)
        print.add([4, 5], from: 13)                                       // touches the first run: one run 10 to 15
        #expect(print.runs.map(\.first) == [10, 40])
        #expect(print.runs[0].frames == [1, 2, 3, 4, 5])
        print.add([9, 9, 9], from: 11)                                    // frames already there stay
        #expect(print.runs[0].frames == [1, 2, 3, 4, 5])
        let data = try JSONEncoder().encode(print)
        #expect(try JSONDecoder().decode(SoundPrint.self, from: data) == print)
        #expect(print.covers(1.25..<1.875) && !print.covers(1.25..<5))
    }

    @Test("a printer listens to the head and the tail of a film only")
    func headAndTail() {
        let printer = SoundPrinter(duration: 1400, head: 480, tail: 300)
        #expect(printer.wants(0..<6) && printer.wants(476..<482))
        #expect(!printer.wants(482..<488) && !printer.wants(1094..<1100))
        #expect(printer.wants(1098..<1104) && printer.wants(1394..<1400))
        #expect(!SoundPrinter(duration: nil).wants(600..<606))
    }

    @Test("the sound of the pieces the remuxer builds for the player reaches the printer, as a whole decode of the track gives it",
          arguments: ["fixture-speech", "fixture-basic"])
    func fromPlayback(_ name: String) async throws {
        let session = try await PlaybackSession(url: Fixture.url(name))
        defer { session.close() }
        let duration = try #require(session.info.duration)
        let printer = SoundPrinter(duration: duration)
        session.soundPrinter = printer
        let remux = try await session.startRemux()
        let feed = try #require(remux.soundPrintFeed)
        for index in remux.plan.segments.indices {
            _ = try #require(try remux.resource(path: "audio-\(feed.stream)-\(index).m4s"))
        }
        feed.drain()
        let heard = printer.print
        #expect(heard.frameCount >= Int((duration - 0.6) * SoundPrint.framesPerSecond), "\(heard.frameCount) frames of \(duration) s")

        let choice = try #require(session.audioChoices.first { $0.id == feed.stream })
        let sample = try await session.soundSample(of: choice, from: 0, duration: duration)
        let reference = SoundPrinter(duration: duration)
        reference.add(sample.samples, at: sample.start)
        // The same sound: fingerprints alike (decoders started in other places differ by a few milliseconds).
        let match = SoundPrint.longestShared(heard, 0..<duration, reference.print, 0..<duration, minimum: 2)
        let found = try #require(match)
        #expect(found.errorRate < 0.15, "\(found)")
        #expect(abs(found.a.lowerBound - found.b.lowerBound) < 0.2, "\(found)")
    }

    @Test("a listener hears every piece the printer is given, with its time")
    func listener() {
        let printer = SoundPrinter(duration: 60)
        let heard = Mutex<[(Int, TimeInterval)]>([])
        printer.listen { samples, start in heard.withLock { $0.append((samples.count, start)) } }
        printer.add([Float](repeating: 0.1, count: 16_000), at: 2)
        printer.add([Int16](repeating: 100, count: 8_000), at: 3)
        #expect(heard.withLock { $0.map(\.0) } == [16_000, 8_000] && heard.withLock { $0.map(\.1) } == [2, 3])
    }

    @Test("a session without a printer reads and decodes nothing for one")
    func withoutPrinter() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { session.close() }
        let remux = try await session.startRemux()
        #expect(remux.soundPrintFeed == nil)
    }
}

import Foundation
import Synchronization
import Testing
@testable import MediaEngine

/// The lines of a film's subtitles as text, for searching them (the app's Search What Is Said, Jira EGA-87).
@Suite("Subtitle lines as text", .timeLimit(.minutes(2)))
struct SubtitleLinesTests {
    /// A film on a network: not a `FileByteSource`, and it counts what is read from it.
    private final class Far: ByteSource, @unchecked Sendable {
        let file: FileByteSource
        private let total = Mutex(0)
        var read: Int { total.withLock { $0 } }
        init(_ url: URL) throws { file = try FileByteSource(url: url) }
        var length: Int64? { file.length }
        var throughput: Double? { 5_000_000 }
        func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            let count = try file.read(at: offset, into: buffer)
            total.withLock { $0 += count }
            return count
        }
    }

    private func texts(_ name: String) async throws -> (session: PlaybackSession, choices: [TrackChoice]) {
        let session = try await PlaybackSession(url: Fixture.url(name))
        return (session, session.subtitleChoices.filter(session.canReadLines))
    }

    @Test("through the file's index and by reading it through: the same lines, in order, as plain text",
          arguments: ["fixture-subs-long", "fixture-basic", "fixture-anime", "fixture-multi", "fixture-ass-fx"])
    func bothWays(name: String) async throws {
        let (session, choices) = try await texts(name)
        defer { session.close() }
        try #require(!choices.isEmpty, "\(name) has text subtitles")
        for choice in choices {
            let codec = try #require(session.info.tracks.first { $0.id == choice.id }?.codec.name)
            let source = try FileByteSource(url: Fixture.url(name))
            let whole = PlaybackSession.lines(try PlaybackSession.readCues(source, stream: choice.id, codec: codec, cancellation: CancellationFlag()))
            let indexed = try PlaybackSession.indexedCues(source, stream: choice.id, codec: codec, cancellation: CancellationFlag()).map { PlaybackSession.lines($0) }
            #expect(!whole.isEmpty, "\(name) \(choice.title)")
            let fast = try #require(indexed, "\(name) \(choice.title): indexed")
            #expect(fast.map(\.text) == whole.map(\.text), "\(name) \(choice.title)")
            #expect(zip(fast, whole).allSatisfy { abs($0.start - $1.start) < 0.01 && abs($0.end - $1.end) < 0.01 })
            #expect(whole.map(\.start) == whole.map(\.start).sorted())
            #expect(whole.allSatisfy { !$0.text.contains("<") && !$0.text.contains("\\N") && !$0.text.contains("{") })
            #expect(try await session.subtitleLines(of: choice) == fast, "what a host gets")
        }
    }

    @Test("a film on a network: only the index and the lines are read")
    func overANetwork() async throws {
        let far = try Far(Fixture.url("fixture-subs-long"))
        let session = try await PlaybackSession(source: MediaSource(byteSource: far))
        defer { session.close() }
        let choice = try #require(session.subtitleChoices.first(where: session.canReadLines))
        let before = far.read
        let reported = Mutex<[Double]>([])
        let lines = try await session.subtitleLines(of: choice) { done in reported.withLock { $0.append(done) } }
        #expect(lines.count == 5)
        #expect(reported.withLock { $0.last } == 1 && reported.withLock { $0 == $0.sorted() })
        let read = far.read - before, length = Int(far.length ?? 0)
        #expect(read < length / 20, "\(read) of \(length) bytes read")
    }

    @Test("an added subtitle file: its lines with its delay; picture tracks and films without text have none")
    func addedFile() async throws {
        let (session, _) = try await texts("fixture-hevc")
        defer { session.close() }
        let srt = "1\n00:00:01,000 --> 00:00:02,000\n<i>Who built</i>\nthe machine?\n\n2\n00:00:03,000 --> 00:00:04,000\nTom & <b>Jerry</b>\n"
        var track = try SubtitleTrack(data: Data(srt.utf8), name: "film.en.srt")
        track.delay = 0.5
        try session.add(track)
        let choice = try #require(session.subtitleChoices.first { $0.isExternal })
        #expect(try await session.subtitleLines(of: choice) == [SubtitleLine(start: 1.5, end: 2.5, text: "Who built the machine?"),
                                                               SubtitleLine(start: 3.5, end: 4.5, text: "Tom & Jerry")])
        let (pictures, _) = try await texts("fixture-bitmap")
        defer { pictures.close() }
        for bitmap in pictures.overlayChoices where bitmap.isBitmap {
            #expect(!pictures.canReadLines(of: bitmap))
            await #expect(throws: MediaError.self) { try await pictures.subtitleLines(of: bitmap) }
        }
    }

    @Test("the film's own lines and an added file's are on the player's timeline; written back as a file they are shown where they were")
    @MainActor
    func playerTimeline() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { session.close() }
        let own = try #require(session.subtitleChoices.first { !$0.isExternal && session.canReadLines(of: $0) })
        let fileTimes = try await session.subtitleLines(of: own)
        // A file with the film's own lines at their own times, added before the player item, as the app adds a made track.
        let srt = fileTimes.enumerated().map { index, line in
            "\(index + 1)\n\(Self.srtTime(line.start)) --> \(Self.srtTime(line.end))\n\(line.text)\n"
        }.joined(separator: "\n")
        try session.add(try SubtitleTrack(data: Data(srt.utf8), name: "copy.srt"))
        let added = try #require(session.subtitleChoices.first { $0.isExternal })
        _ = try await session.makePlayerItem()

        let shifted = try await session.subtitleLines(of: own), addedLines = try await session.subtitleLines(of: added)
        let shift = try #require(shifted.first).start - fileTimes[0].start
        #expect(shift > 0.001, "fixture-basic starts with AAC priming: the player shows its subtitles later (\(shift) s)")
        #expect(abs(session.subtitleShift - shift) < 0.000_001, "\(session.subtitleShift)")
        #expect(zip(shifted, addedLines).allSatisfy { abs($0.start - $1.start) < 0.0015 && abs($0.end - $1.end) < 0.0015 && $0.text == $1.text },
                "the same lines at the same player times: \(shifted) \(addedLines)")
        let back = session.fileTimes(of: shifted)
        #expect(zip(back, fileTimes).allSatisfy { abs($0.start - $1.start) < 0.000_001 && abs($0.end - $1.end) < 0.000_001 }, "\(back)")
        #expect(session.fileTimes(of: [SubtitleLine(start: 0, end: 0.01, text: "early")]).first?.start == 0, "nothing before the start")
    }

    private static func srtTime(_ seconds: TimeInterval) -> String {
        let ms = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    @Test("one line drawn in several layers is one line; the same words later in the film are another")
    func layers() {
        func cue(_ start: Double, _ end: Double, _ text: String) -> SubtitleCue { SubtitleCue(start: start, end: end, text: text) }
        let lines = PlaybackSession.lines([cue(10, 12, "Stop!"), cue(1, 3, "Stop!"), cue(1, 3, "<b>Stop!</b>"), cue(3, 4, "Stop!"), cue(2, 3, "Who?")])
        #expect(lines == [SubtitleLine(start: 1, end: 4, text: "Stop!"), SubtitleLine(start: 2, end: 3, text: "Who?"), SubtitleLine(start: 10, end: 12, text: "Stop!")])
        #expect(PlaybackSession.plain("a &lt; b &amp;&amp; c\n  d") == "a < b && c d")
    }

    @Test("a cut or damaged index is not trusted: no lines from it rather than wrong ones")
    func damaged() throws {
        var data = try Data(contentsOf: Fixture.url("fixture-subs-long"))
        let stream = 2
        #expect(try MatroskaSubtitleIndex.blocks(of: DataByteSource(data), stream: 0, cancellation: CancellationFlag()) == nil, "a picture track")
        #expect(try MatroskaSubtitleIndex.blocks(of: DataByteSource(data), stream: 99, cancellation: CancellationFlag()) == nil)
        var random = SplitMix64(state: 87)
        for _ in 0..<60 {
            data[Int.random(in: 200..<data.count, using: &random)] = UInt8.random(in: 0...255, using: &random)
            _ = try? MatroskaSubtitleIndex.blocks(of: DataByteSource(data), stream: stream, cancellation: CancellationFlag())
        }
        let cut = data.prefix(data.count / 2)
        #expect(try MatroskaSubtitleIndex.blocks(of: DataByteSource(Data(cut)), stream: stream, cancellation: CancellationFlag()) == nil)
        let cancelled = CancellationFlag()
        cancelled.cancel()
        let whole = try Data(contentsOf: Fixture.url("fixture-subs-long"))
        #expect(throws: MediaError.self) { try MatroskaSubtitleIndex.blocks(of: DataByteSource(whole), stream: stream, cancellation: cancelled) }
    }

    @Test("for editing: line breaks, italics and signs as a SubRip file has them, and the same again when it is read back")
    func subRipForm() throws {
        let file = """
            1
            00:00:01,000 --> 00:00:02,500
            <i>Hello,</i> <font color="red">you</font>
            - 3 < 4 & 5

            2
            00:00:03,000 --> 00:00:04,000
            <b>Bye</b>
            """
        let track = try SubtitleTrack(data: Data(file.utf8), name: "a.en.srt")
        let lines = PlaybackSession.lines(track.shiftedCues, form: .subRip)
        #expect(lines.map(\.text) == ["<i>Hello,</i> you\n- 3 < 4 & 5", "<b>Bye</b>"])
        #expect(PlaybackSession.lines(track.shiftedCues).map(\.text) == ["Hello, you - 3 < 4 & 5", "Bye"])
        let again = lines.enumerated().map { "\($0 + 1)\n00:00:0\($0 * 2 + 1),000 --> 00:00:0\($0 * 2 + 2),000\n\($1.text)\n" }.joined(separator: "\n")
        #expect(PlaybackSession.lines(try SubtitleTrack(data: Data(again.utf8), name: "b.srt").shiftedCues, form: .subRip).map(\.text) == lines.map(\.text))
    }
}

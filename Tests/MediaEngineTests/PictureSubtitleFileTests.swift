import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import MediaEngine

private let size = CGSize(width: 640, height: 360)

/// A film with one added file, and the picture its renderer shows.
private func film(_ tracks: [SubtitleTrack]) async throws -> PlaybackSession {
    let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
    for track in tracks { try session.add(track) }
    return session
}

private func added(_ session: PlaybackSession) -> [TrackChoice] { session.overlayChoices.filter(\.isExternal) }

/// Where the picture on screen at `time` is, after everything around it was read; `nil`: none.
private func place(_ renderer: SubtitleRenderer, at time: Double) async throws -> CGPoint? {
    try await renderer.prepare(at: time)
    let frame = renderer.frame(at: time, size: size)
    #expect(frame.images.count <= 1)
    return frame.images.first.map { CGPoint(x: $0.frame.minX.rounded(), y: $0.frame.minY.rounded()) }
}

private func isNear(_ point: CGPoint?, _ x: Int, _ y: Int) -> Bool {
    guard let point else { return false }
    return abs(point.x - CGFloat(x)) <= 1 && abs(point.y - CGFloat(y)) <= 1
}

private func sup(_ data: Data, name: String = "Some Show 01.sup") async throws -> [SubtitleTrack] {
    try await SubtitleTrack.tracks(source: DataByteSource(data), name: name)
}

private func vobSub(_ files: (idx: Data, sub: Data), name: String = "Some Show 01.idx", title: String? = nil) async throws -> [SubtitleTrack] {
    try await SubtitleTrack.tracks(source: DataByteSource(files.idx), name: name, pictures: DataByteSource(files.sub), title: title)
}

private let cues = [BoxCue(start: 1, end: 3, x: 100, y: 300), BoxCue(start: 10, end: 12, x: 200, y: 280), BoxCue(start: 100, end: 102, x: 300, y: 260),
                    BoxCue(start: 1000, end: 1002, x: 400, y: 240)]

@Suite("Subtitle files of pictures (.sup, .idx and .sub)")
struct PictureSubtitleFileTests {
    enum Format: String, CaseIterable, CustomTestStringConvertible {
        case sup, idx
        var testDescription: String { rawValue }
        func tracks(_ cues: [BoxCue]) async throws -> [SubtitleTrack] {
            switch self {
            case .sup: try await MediaEngineTests.sup(SUPMaker.file(cues))
            case .idx: try await vobSub(VobSubMaker.files([.init(tag: "en", cues: cues)]))
            }
        }
    }

    @Test("the right picture shows at the right time, in its colour, and goes when it should", arguments: Format.allCases)
    func shows(format: Format) async throws {
        let session = try await film(try await format.tracks(cues))
        defer { session.close() }
        let choice = try #require(added(session).first)
        #expect(choice.isBitmap && choice.codec == (format == .sup ? "PGS" : "VobSub"))
        #expect(!session.subtitleChoices.contains { $0.isExternal }, "the player cannot show pictures: its menu does not list the file")
        let renderer = try await session.makeSubtitleRenderer(for: choice)
        defer { renderer.close() }
        #expect(try await place(renderer, at: 0.5) == nil)
        #expect(isNear(try await place(renderer, at: 1.1), 100, 300))
        let image = Shot(renderer.frame(at: 1.2, size: size))
        let color = image.color(140, 310)
        #expect(color.r > 200 && color.g < 70 && color.b < 70 && color.a > 200, "\(color)")
        #expect(image.alpha(95, 310) == 0 && image.alpha(185, 310) == 0)
        #expect(renderer.frame(at: 1.3, size: size).changed == false)
        #expect(try await place(renderer, at: 3.2) == nil)
        #expect(isNear(try await place(renderer, at: 11), 200, 280))
        #expect(try await place(renderer, at: 50) == nil)
    }

    @Test("jumps forwards and back show the picture of the new place", arguments: Format.allCases)
    func jumps(format: Format) async throws {
        let session = try await film(try await format.tracks(cues))
        defer { session.close() }
        let renderer = try await session.makeSubtitleRenderer(for: try #require(added(session).first))
        defer { renderer.close() }
        for (time, cue) in [(1001.0, 3), (1.5, 0), (101.0, 2), (11.0, 1), (1001.5, 3), (101.5, 2)] {
            #expect(isNear(try await place(renderer, at: time), cues[cue].x, cues[cue].y), "\(format) at \(time)")
        }
        #expect(try await place(renderer, at: 500) == nil && renderer.frame(at: 5000, size: size).images.isEmpty)
    }

    @Test("a delay of the file and one of the viewer move every picture", arguments: Format.allCases)
    func delay(format: Format) async throws {
        var track = try #require(try await format.tracks(cues).first)
        track.delay = 5
        let session = try await film([track])
        defer { session.close() }
        let renderer = try await session.makeSubtitleRenderer(for: try #require(added(session).first))
        defer { renderer.close() }
        #expect(try await place(renderer, at: 1.5) == nil)
        #expect(isNear(try await place(renderer, at: 6.5), 100, 300))
        renderer.delay = -5.5
        #expect(isNear(try await place(renderer, at: 1), 100, 300))
        #expect(isNear(try await place(renderer, at: 100), 300, 260))
    }

    @Test("a picture that has been on screen for long shows after a jump into its middle", arguments: Format.allCases)
    func longPicture(format: Format) async throws {
        let session = try await film(try await format.tracks([BoxCue(start: 100, end: 190, x: 50, y: 50), BoxCue(start: 300, end: 301, x: 60, y: 60)]))
        defer { session.close() }
        let renderer = try await session.makeSubtitleRenderer(for: try #require(added(session).first))
        defer { renderer.close() }
        #expect(isNear(try await place(renderer, at: 180), 50, 50))
        #expect(try await place(renderer, at: 195) == nil)
    }

    @Test("a display set that shows an earlier one's picture again, long after it, is drawn, also after a jump to it")
    func buildsOnEarlierSets() async throws {
        let cue = BoxCue(start: 20, end: 60, x: 40, y: 300), frame = (640, 360)
        let again = SUPMaker.composition(at: 32, frame: frame, number: 1, state: 0, boxes: [(0, 340, 100)]) + SUPMaker.end(at: 32)
        let data = SUPMaker.file([cues[0]]) + SUPMaker.show(cue, frame: frame, number: 0) + again + SUPMaker.clear(cue, frame: frame, number: 2)
        for order in [[25.0, 40.0], [40.0, 25.0]] {
            let session = try await film(try await sup(data))
            defer { session.close() }
            let renderer = try await session.makeSubtitleRenderer(for: try #require(added(session).first))
            defer { renderer.close() }
            for time in order { #expect(isNear(try await place(renderer, at: time), time < 32 ? 40 : 340, time < 32 ? 300 : 100), "\(order) at \(time)") }
        }
    }

    @Test("every language of an .idx is a track of its own, with its own pictures, and two of them show at the same time")
    func languages() async throws {
        func cue(_ x: Int) -> BoxCue { BoxCue(start: 2, end: 4, x: x, y: 200) }
        let files = VobSubMaker.files([.init(tag: "en", cues: [cue(10)]), .init(tag: "iw", cues: [cue(110)]), .init(tag: "de", cues: []),
                                       .init(tag: "--", cues: [cue(210)]), .init(tag: "fr", cues: [cue(310)], lines: ["alt: Commentary", "# alt: French"]),
                                       .init(tag: "en", cues: [cue(410)])])
        let tracks = try await vobSub(files)
        #expect(tracks.map { $0.language?.languageCode?.identifier } == ["en", "he", nil, "fr", "en"], "\(tracks.map(\.language))")
        #expect(tracks[2].title == "Some Show 01" && tracks[3].title == "Commentary" && tracks.allSatisfy { $0.cueCount == 1 && $0.fileName == "Some Show 01.idx" })
        let session = try await film(tracks)
        defer { session.close() }
        let choices = added(session)
        #expect(choices.count == 5 && Set(choices.map(\.title)).count == 5, "\(choices.map(\.title))")
        var renderers: [SubtitleRenderer] = []
        for choice in choices { renderers.append(try await session.makeSubtitleRenderer(for: choice)) }
        for (index, renderer) in renderers.enumerated() { #expect(isNear(try await place(renderer, at: 3), 10 + index * 100, 200), "\(choices[index].title)") }
        renderers.forEach { $0.close() }
    }

    @Test("the name of the file gives the language and the flags the file does not know; a name for the row stands for every language")
    func names() async throws {
        let one = try #require(try await sup(SUPMaker.file(cues), name: "Some Show 01.de.forced.sup").first)
        #expect(one.language?.languageCode?.identifier == "de" && one.isForced && one.isBitmap && one.format == "PGS")
        let two = try #require(try await vobSub(VobSubMaker.files([.init(tag: "--", cues: cues)]), name: "Some Show 01.ru.idx").first)
        #expect(two.language?.languageCode?.identifier == "ru")
        let named = try await vobSub(VobSubMaker.files([.init(tag: "en", cues: cues), .init(tag: "fr", cues: cues)]), title: "Old Subs")
        #expect(named.map(\.title) == ["Old Subs", "Old Subs"])
    }

    @Test("a \"delay:\" line of the .idx moves the times after it")
    func indexDelay() throws {
        let files = VobSubMaker.files([.init(tag: "en", cues: [cues[0]], lines: ["delay: 00:00:02:500"]), .init(tag: "fr", cues: [cues[1]], lines: ["delay: -00:00:01:000"])])
        let languages = VobSubFile.Index(files.idx).languages
        #expect(languages.map { $0.entries.map(\.time) } == [[3.5], [9]])
    }

    @Test("a picture cut into many packets, with padding and another language between them, is put together")
    func manyPackets() async throws {
        let large = [BoxCue(start: 1, end: 3, x: 20, y: 20, width: 200, height: 300), BoxCue(start: 5, end: 6, x: 30, y: 30)]
        let session = try await film(try await vobSub(VobSubMaker.files([.init(tag: "en", cues: large), .init(tag: "fr", cues: large)], pieces: 7)))
        defer { session.close() }
        for choice in added(session) {
            let renderer = try await session.makeSubtitleRenderer(for: choice)
            defer { renderer.close() }
            try await renderer.prepare(at: 2)
            let bounds = try #require(Shot(renderer.frame(at: 2, size: size)).bounds())
            #expect(abs(bounds.minX - 20) <= 1 && abs(bounds.maxX - 219) <= 1 && abs(bounds.minY - 20) <= 1 && abs(bounds.maxY - 319) <= 1, "\(bounds)")
            #expect(isNear(try await place(renderer, at: 5.5), 30, 30))
        }
    }

    @Test("a DVD picture that does not say when it ends goes when the next one comes, and the last one after a while")
    func noEnd() async throws {
        let session = try await film(try await vobSub(VobSubMaker.files([.init(tag: "en", cues: Array(cues.prefix(2)))], saysItsEnd: false)))
        defer { session.close() }
        let renderer = try await session.makeSubtitleRenderer(for: try #require(added(session).first))
        defer { renderer.close() }
        #expect(isNear(try await place(renderer, at: 9), 100, 300))
        #expect(isNear(try await place(renderer, at: 11), 200, 280))
        #expect(try await place(renderer, at: 10 + PictureSubtitles.openEnd + 1) == nil)
    }

    @Test("a file of pictures has no text: no lines to read or edit, no text encoding, nothing for an MP4 copy", arguments: Format.allCases)
    func noText(format: Format) async throws {
        let track = try #require(try await format.tracks(cues).first)
        let session = try await film([track])
        defer { session.close() }
        let choice = try #require(added(session).first)
        #expect(!session.canReadLines(of: choice) && !session.canCopyToMP4(choice) && session.subtitleFile(of: choice) == track)
        #expect(throws: MediaError.self) { _ = try track.reading(as: .windows1251) }
        #expect(track == track && !track.title.isEmpty && track.byteCount > 0)
    }

    @Test("a text file added after a file of pictures keeps its own row and lines")
    func besideText() async throws {
        let text = try SubtitleTrack(data: Data("1\n00:00:01,000 --> 00:00:02,000\nplain\n".utf8), name: "Some Show 01.fr.srt")
        let session = try await film(try await sup(SUPMaker.file(cues)) + [text])
        defer { session.close() }
        let choice = try #require(session.subtitleChoices.first { $0.isExternal })
        #expect(session.subtitleChoices.count { $0.isExternal } == 1 && choice.id == ServedTracks.externalSubtitleBase + 1 && !choice.isBitmap)
        #expect(session.subtitleFile(of: choice)?.fileName == "Some Show 01.fr.srt")
        #expect(try await session.subtitleLines(of: choice).map(\.text) == ["plain"])
        #expect(added(session).map(\.isBitmap) == [false, true])
    }

    @Test("a file opened later is not touched until its track is shown, and one that is damaged or gone fails then")
    func opensLater() async throws {
        let disc = ReadCounter(SUPMaker.file(cues)), files = VobSubMaker.files([.init(tag: "en", cues: cues), .init(tag: "fr", cues: cues)])
        let sub = ReadCounter(files.sub), noise = ReadCounter(Data(repeating: 7, count: 5000))
        let tracks = try await SubtitleTrack.tracks(source: disc, name: "Some Show 01.en.sup", opensLater: true)
            + SubtitleTrack.tracks(source: DataByteSource(files.idx), name: "Some Show 01.idx", pictures: sub, opensLater: true)
            + SubtitleTrack.tracks(source: noise, name: "Some Show 01.de.sup", opensLater: true)
            + SubtitleTrack.tracks(source: DataByteSource(files.idx), name: "Some Show 01.idx", pictures: noise, opensLater: true)
        #expect(tracks.map(\.format) == ["PGS", "VobSub", "VobSub", "PGS", "VobSub", "VobSub"])
        let session = try await film(tracks)
        defer { session.close() }
        let choices = added(session)
        #expect(choices.count == 6 && disc.reads + sub.reads + noise.reads == 0)
        for choice in choices.prefix(3) {
            let renderer = try await session.makeSubtitleRenderer(for: choice)
            defer { renderer.close() }
            #expect(isNear(try await place(renderer, at: 11), 200, 280))
        }
        for choice in choices.suffix(3) { await #expect(throws: MediaError.self) { _ = try await session.makeSubtitleRenderer(for: choice) } }
    }

    @Test("files on disk: an .idx finds its .sub beside it, whatever the case of the ending")
    func onDisk() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("picture-subs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = VobSubMaker.files([.init(tag: "en", cues: cues), .init(tag: "fr", cues: cues)])
        let idx = folder.appendingPathComponent("Some Show 01.idx"), sub = folder.appendingPathComponent("Some Show 01.sub"), disc = folder.appendingPathComponent("Some Show 01.sup")
        try files.idx.write(to: idx)
        await #expect(throws: MediaError.self, "without its .sub") { _ = try await SubtitleTrack.tracks(url: idx) }
        try files.sub.write(to: sub)
        try SUPMaker.file(cues).write(to: disc)
        #expect(try await SubtitleTrack.tracks(url: idx).count == 2)
        #expect(try await SubtitleTrack(url: idx).language?.languageCode?.identifier == "en")
        #expect(try await SubtitleTrack.tracks(url: disc).map(\.format) == ["PGS"])
        await #expect(throws: MediaError.self, "a .sub alone") { _ = try await SubtitleTrack.tracks(url: sub) }
        try Data("1\n00:00:01,000 --> 00:00:02,000\nplain\n".utf8).write(to: folder.appendingPathComponent("Some Show 01.srt"))
        #expect(try await SubtitleTrack.tracks(url: folder.appendingPathComponent("Some Show 01.srt")).map(\.format) == ["SubRip"])
    }

    @Test("where the pictures go when the film is a copy without the disc's black bars")
    func placing() {
        let line = CGRect(x: 660, y: 950, width: 600, height: 60), title = CGRect(x: 660, y: 30, width: 600, height: 60)
        let disc = CGSize(width: 1920, height: 1080)
        // The disc's own shape, at half the size.
        #expect(BitmapBackend.placed([line], canvas: disc, in: CGSize(width: 960, height: 540)) == [CGRect(x: 330, y: 475, width: 300, height: 30)])
        // 1920 x 800: the bars were 140 rows each; what was on them is inside the film, whole and in its own proportions.
        let wide = CGSize(width: 1920, height: 800)
        let moved = BitmapBackend.placed([line, title], canvas: disc, in: wide)
        #expect(moved.allSatisfy { $0.width == 600 && $0.height == 60 && $0.minX == 660 && $0.minY >= 0 && $0.maxY <= 800 })
        #expect(moved[0].minY > 700 && moved[1].maxY < 100)
        // Two lines above one another keep their distance.
        let two = BitmapBackend.placed([line, line.offsetBy(dx: 0, dy: -70)], canvas: disc, in: wide)
        #expect(abs(two[0].minY - two[1].minY - 70) < 0.01)
        // A line inside the film stays where it is in the picture.
        #expect(BitmapBackend.placed([CGRect(x: 100, y: 500, width: 200, height: 40)], canvas: disc, in: wide) == [CGRect(x: 100, y: 360, width: 200, height: 40)])
        // A 4:3 film out of a 16:9 frame.
        let narrow = BitmapBackend.placed([line], canvas: disc, in: CGSize(width: 1440, height: 1080))
        #expect(narrow == [CGRect(x: 420, y: 950, width: 600, height: 60)])
        // A DVD's pixels are stretched with the film's.
        #expect(BitmapBackend.placed([CGRect(x: 72, y: 288, width: 576, height: 48)], canvas: CGSize(width: 720, height: 576), in: CGSize(width: 1600, height: 900))
                == [CGRect(x: 160, y: 450, width: 1280, height: 75)])
    }
}

@Suite("Damaged subtitle files of pictures")
struct DamagedPictureSubtitleTests {
    /// Opens the file; if it opens, looks at every track all over the film. Whatever is drawn, it must come back.
    private func use(_ open: () async throws -> [SubtitleTrack]) async throws -> Bool {
        let tracks: [SubtitleTrack]
        do { tracks = try await open() } catch {
            #expect(error is MediaError, "\(error)")
            return false
        }
        for track in tracks {
            let pictures = try #require(track.pictures)
            let backend = try #require(pictures.makeBackend())
            let renderer = SubtitleRenderer(backend: backend, loader: pictures.makeEventSource(cancellation: CancellationFlag()), cancellation: CancellationFlag(), offset: { 0 })
            for time in [0.0, 2, 11, 101, 1001, 40_000, 2] {
                try await renderer.prepare(at: time)
                _ = renderer.frame(at: time, size: size)
            }
            renderer.close()
        }
        return true
    }

    @Test("empty files, files of something else and a missing .sub are refused with an error")
    func refused() async throws {
        let good = VobSubMaker.files([.init(tag: "en", cues: cues)])
        await #expect(throws: MediaError.corrupt(detail: "the subtitle file is empty")) { _ = try await sup(Data()) }
        await #expect(throws: MediaError.corrupt(detail: "the subtitle file is empty")) { _ = try await vobSub((Data(), good.sub)) }
        await #expect(throws: MediaError.self) { _ = try await vobSub((good.idx, Data())) }
        await #expect(throws: MediaError.self) { _ = try await vobSub((good.idx, Data("{0}{25}Hello".utf8))) }
        await #expect(throws: MediaError.self) { _ = try await SubtitleTrack.tracks(source: DataByteSource(good.idx), name: "a.idx") }
        await #expect(throws: MediaError.self) { _ = try await SubtitleTrack.tracks(source: DataByteSource(good.sub), name: "a.sub") }
        await #expect(throws: MediaError.self) { _ = try await SubtitleTrack.tracks(source: DataByteSource(Data("{0}{25}Hello".utf8)), name: "a.sub") }
        await #expect(throws: MediaError.self) { _ = try await sup(Data("1\n00:00:01,000 --> 00:00:02,000\nplain\n".utf8)) }
        let clears = cues.enumerated().reduce(into: Data()) { $0 += SUPMaker.clear($1.element, frame: (640, 360), number: $1.offset) }
        await #expect(throws: MediaError.corrupt(detail: "no subtitles found in the file")) { _ = try await sup(clears) }
    }

    @Test("a file cut off anywhere opens with the pictures it still has, or is refused")
    func cutOff() async throws {
        let whole = SUPMaker.file(cues)
        var opened = 0
        for length in stride(from: 0, to: whole.count, by: 11) where try await use({ try await sup(whole.prefix(length)) }) { opened += 1 }
        #expect(opened > 10)
        let files = VobSubMaker.files([.init(tag: "en", cues: cues), .init(tag: "fr", cues: cues)], pieces: 3)
        for length in stride(from: 0, to: files.sub.count, by: 37) { _ = try await use { try await vobSub((files.idx, files.sub.prefix(length))) } }
        for length in stride(from: 0, to: files.idx.count, by: 13) { _ = try await use { try await vobSub((files.idx.prefix(length), files.sub)) } }
    }

    @Test("the last picture of a cut-off file does not stay to the end of the film")
    func cutOffPictureGoes() async throws {
        let frame = (640, 360)
        let data = SUPMaker.show(cues[0], frame: frame, number: 0) + SUPMaker.clear(cues[0], frame: frame, number: 1) + SUPMaker.show(cues[1], frame: frame, number: 2)
        let session = try await film(try await sup(data + SUPMaker.clear(cues[1], frame: frame, number: 3).prefix(20)))
        defer { session.close() }
        let renderer = try await session.makeSubtitleRenderer(for: try #require(added(session).first))
        defer { renderer.close() }
        #expect(isNear(try await place(renderer, at: 12), 200, 280))
        #expect(try await place(renderer, at: 25) == nil && renderer.frame(at: 24, size: size).images.isEmpty)
    }

    @Test("a damaged stretch costs the pictures in it, not those after it")
    func hole() async throws {
        let parts = cues.enumerated().map { SUPMaker.show($1, frame: (640, 360), number: $0 * 2) + SUPMaker.clear($1, frame: (640, 360), number: $0 * 2 + 1) }
        var generator = SplitMix64(state: 7)
        var damaged = parts[1]
        for index in damaged.indices { damaged[index] = UInt8.random(in: 0...255, using: &generator) }
        let session = try await film(try await sup(parts[0] + damaged + parts[2] + parts[3]))
        defer { session.close() }
        let renderer = try await session.makeSubtitleRenderer(for: try #require(added(session).first))
        defer { renderer.close() }
        #expect(isNear(try await place(renderer, at: 1.5), 100, 300))
        #expect(isNear(try await place(renderer, at: 101), 300, 260))
        #expect(isNear(try await place(renderer, at: 1001), 400, 240))
    }

    @Test("random bytes, and good files with random changes, never crash or hang")
    func random() async throws {
        var generator = SplitMix64(state: 235)
        func noise(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }) }
        let files = VobSubMaker.files([.init(tag: "en", cues: cues), .init(tag: "fr", cues: cues)], pieces: 2), disc = SUPMaker.file(cues)
        for _ in 0..<20 {
            let bytes = noise(4000)
            _ = try await use { try await sup(bytes) }
            _ = try await use { try await sup(SUPMaker.file([cues[0]]) + bytes) }
            _ = try await use { try await vobSub((bytes, files.sub)) }
            _ = try await use { try await vobSub((files.idx, Data([0, 0, 1, 0xBA]) + bytes)) }
        }
        for _ in 0..<150 {
            var one = disc, two = files
            for _ in 0..<6 {
                one[Int.random(in: 0..<one.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
                two.sub[Int.random(in: 0..<two.sub.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
                two.idx[Int.random(in: 0..<two.idx.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
            }
            _ = try await use { try await sup(one) }
            _ = try await use { try await vobSub(two) }
        }
    }

    @Test("a file whose every picture has the same time does not fill the memory")
    func sameTime() async throws {
        let one = SUPMaker.show(BoxCue(start: 1, end: 2, x: 10, y: 10), frame: (640, 360), number: 0)
        var data = Data()
        for _ in 0..<5000 { data += one }
        #expect(try await use { try await sup(data) })
    }
}

@Suite("A very long subtitle file of pictures", .serialized)
struct LongPictureSubtitleTests {
    @Test("only what is needed is read of a file of 60 MB: a little to open it and for each jump")
    func reading() async throws {
        let file = LongSUP(lines: 2000, noiseRows: 100)                     // 2 hours 13 minutes
        #expect((file.length ?? 0) > 60_000_000, "\(file.length ?? 0)")
        let started = ContinuousClock.now
        let track = try #require(try await SubtitleTrack.tracks(source: file, name: "Some Show 01.sup").first)
        #expect(file.bytesRead < 1_000_000, "\(file.bytesRead)")
        let session = try await film([track])
        defer { session.close() }
        let renderer = try await session.makeSubtitleRenderer(for: try #require(added(session).first))
        defer { renderer.close() }
        for line in [1900, 3, 1000, 1999, 500] {
            let before = file.bytesRead, reads = file.reads
            #expect(isNear(try await place(renderer, at: LongSUP.start(of: line) + 1), LongSUP.x(of: line), 200), "line \(line)")
            // One window is 60 seconds of film: 15 lines of 30 KB.
            #expect(file.bytesRead - before < 4_000_000 && file.reads - reads < 80, "line \(line): \(file.bytesRead - before) bytes in \(file.reads - reads) reads")
        }
        #expect(ContinuousClock.now - started < .seconds(20 * testPatience))
    }

    @Test("a whole film watched to its end keeps a few megabytes, not every picture as an image", .enabled(if: !underAddressSanitizer && !underThreadSanitizer))
    func memory() async throws {
        let file = LongSUP(lines: 2000, noiseRows: 100)
        let track = try #require(try await SubtitleTrack.tracks(source: file, name: "Some Show 01.sup").first)
        let pictures = try #require(track.pictures), backend = try #require(pictures.makeBackend())
        let renderer = SubtitleRenderer(backend: backend, loader: pictures.makeEventSource(cancellation: CancellationFlag()), cancellation: CancellationFlag(), offset: { 0 })
        defer { renderer.close() }
        let baseline = footprint()
        var shown = 0
        for line in 0..<file.count where isNear(try await place(renderer, at: LongSUP.start(of: line) + 1), LongSUP.x(of: line), 200) { shown += 1 }
        #expect(shown == file.count)
        // As images they are 2000 x 300 x 120 x 4 bytes: 288 MB.
        #expect(footprint() - baseline < 80_000_000, "\((footprint() - baseline) / 1_000_000) MB more")
        #expect(file.bytesRead < Int(file.length ?? 0) * 2, "\(file.bytesRead)")
    }
}

@Suite("Subtitle files of pictures in a player", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct PictureSubtitlePlaybackTests {
    @Test("a film without subtitles of its own shows an added file of pictures, and shows none again", arguments: ["fixture-bframes.mkv", "fixture-native.mp4"])
    func added(film: String) async throws {
        let session = try await PlaybackSession(url: Fixture.root.appendingPathComponent("Fixtures/\(film)"))
        defer { session.close() }
        for track in try await sup(SUPMaker.file([BoxCue(start: 0, end: 60, x: 100, y: 300)])) { try session.add(track) }
        let made = try await session.makeController()
        let controller = try #require(made as? AVPlayerController)
        controller.isMuted = true
        controller.player.volume = 0
        defer { controller.close() }
        #expect(await waitUntil(20) { controller.state != .loading })
        #expect(controller.subtitleChoices.count == 1)
        let choice = try #require(controller.subtitleChoices.first)
        #expect(choice.isBitmap && choice.isExternal)
        await controller.seek(to: 0.5)
        try await controller.select(choice)
        #expect(await waitUntil(5) { controller.subtitleFrame(size: size)?.images.isEmpty == false })
        try await controller.deselectSubtitles()
        #expect(controller.subtitleFrame(size: size) == nil && controller.isMuted)
    }
}

import CoreGraphics
import Foundation
import Testing
@testable import MediaEngine

/// Subtitles still being made while the film plays (the app's Jira EGA-167): a renderer that lines are given to as they come.
@Suite("Subtitles drawn while they are made", .fontsAreReady)
struct LiveSubtitleTests {
    private let size = CGSize(width: 640, height: 360)

    @Test("empty at first; a line shows as soon as it is given, also one from before the others, and only in its time")
    func growing() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { session.close() }
        let renderer = try #require(session.makeLiveSubtitleRenderer())
        #expect(renderer.frame(at: 5, size: size).images.isEmpty)
        renderer.add([SubtitleLine(start: 4, end: 6, text: "First made"), SubtitleLine(start: 8, end: 9, text: "Then this")])
        let shown = renderer.frame(at: 5, size: size)
        #expect(!shown.images.isEmpty && shown.changed)
        #expect(renderer.frame(at: 7, size: size).images.isEmpty && !renderer.frame(at: 8.5, size: size).images.isEmpty)
        #expect(renderer.frame(at: 1.5, size: size).images.isEmpty)
        renderer.add([SubtitleLine(start: 1, end: 2, text: "Made last, said first")])
        #expect(!renderer.frame(at: 1.5, size: size).images.isEmpty)
    }

    @Test("a line without text or length draws nothing, and nothing is drawn after closing")
    func nothing() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { session.close() }
        let renderer = try #require(session.makeLiveSubtitleRenderer())
        renderer.add([SubtitleLine(start: 1, end: 3, text: ""), SubtitleLine(start: 2, end: 2, text: "No length")])
        #expect(renderer.frame(at: 2, size: size).images.isEmpty)
        renderer.add([SubtitleLine(start: 1, end: 3, text: "Shown")])
        renderer.close()
        renderer.add([SubtitleLine(start: 1, end: 3, text: "Too late")])
        #expect(renderer.frame(at: 2, size: size).images.isEmpty)
    }

    private func line(_ words: [(Double, String)], end: Double) -> SpokenLine {
        SpokenLine(words: words.map { SpokenLine.Word(start: $0.0, text: $0.1) }, end: end)
    }

    @Test("a spoken line fills in word by word where its words will stand, and is whole until its end")
    func wordByWord() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { session.close() }
        let renderer = try #require(session.makeLiveSubtitleRenderer())
        renderer.add([line([(1, "Wide "), (1.5, "open "), (2.2, "water")], end: 3)])
        func bounds(_ time: Double) -> (minX: Int, maxX: Int, minY: Int, maxY: Int)? { Shot(renderer.frame(at: time, size: size)).bounds() }
        #expect(bounds(0.9) == nil && bounds(3.01) == nil)
        let one = try #require(bounds(1.2)), two = try #require(bounds(1.7)), whole = try #require(bounds(2.5))
        #expect(one.minX == two.minX && two.minX == whole.minX, "the first word stays where it is: \(one) \(two) \(whole)")
        #expect(one.maxX < two.maxX && two.maxX < whole.maxX)
        let centre = Double(whole.minX + whole.maxX) / 2
        #expect(abs(centre - size.width / 2) < 4, "the whole line is in the middle")
        renderer.appearance = SubtitleAppearance(background: .solid)
        let box = try #require(bounds(1.2)), fullBox = try #require(bounds(2.5))
        #expect(box == fullBox, "a background is there for the whole line from the first word")
        #expect(Shot(renderer.frame(at: 1.2, size: size)).fill > 0.95)
    }

    @Test("the stretches of a spoken line follow each other without a gap, whatever its words' times are")
    func steps() {
        let steps = CueScript.steps(of: line([(1.00049, "One "), (1.3336, "two "), (1.2, "three "), (9, "late")], end: 2))
        #expect(steps.map(\.shown) == ["One ", "One two three "] && steps.map(\.hidden) == ["two three late", "late"], "\(steps)")
        #expect(steps.map(\.start) == [1.0, 1.334] && steps.map(\.end) == [1.334, 2])
        #expect(CueScript.steps(of: line([], end: 2)).isEmpty && CueScript.steps(of: line([(1, " ")], end: 2)).isEmpty)
    }
}

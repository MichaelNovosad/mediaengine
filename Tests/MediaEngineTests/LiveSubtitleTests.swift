import CoreGraphics
import Foundation
import Testing
@testable import MediaEngine

/// Subtitles still being made while the film plays (the app's Jira EGA-167): a renderer that lines are given to as they come.
@Suite("Subtitles drawn while they are made")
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
}

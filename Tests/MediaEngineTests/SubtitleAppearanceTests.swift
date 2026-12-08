import CoreGraphics
import Foundation
import Testing
@testable import MediaEngine

private let frameSize = CGSize(width: 960, height: 540)

@Suite("Subtitle size, colour and background")
struct SubtitleAppearanceTests {
    private func renderer() async throws -> (PlaybackSession, SubtitleRenderer) {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        try session.add(SubtitleTrack(data: Data("1\n00:00:01,000 --> 00:00:05,000\nHello world\n".utf8), name: "Film.en.srt"))
        let choice = try #require(session.overlayChoices.first { $0.isExternal })
        let renderer = try await session.makeSubtitleRenderer(for: choice)
        try await renderer.prepare(at: 2)
        return (session, renderer)
    }

    private func shot(_ renderer: SubtitleRenderer) -> Shot { Shot(renderer.frame(at: 2, size: frameSize)) }

    @Test("the size follows the setting, both ways, and the standard setting gives the file's size back")
    func size() async throws {
        let (session, renderer) = try await renderer()
        defer { renderer.close(); session.close() }
        func dims() throws -> (w: Int, h: Int) {
            let b = try #require(shot(renderer).bounds())
            return (b.maxX - b.minX + 1, b.maxY - b.minY + 1)
        }
        let normal = try dims()
        renderer.appearance = SubtitleAppearance(scale: 2)
        let big = try dims()
        #expect(Double(big.w) > Double(normal.w) * 1.7 && Double(big.h) > Double(normal.h) * 1.7, "normal \(normal), big \(big)")
        renderer.appearance = SubtitleAppearance(scale: 0.5)
        let small = try dims()
        #expect(Double(small.w) < Double(normal.w) * 0.6 && Double(small.h) < Double(normal.h) * 0.7, "normal \(normal), small \(small)")
        renderer.appearance = .standard
        let again = try dims()
        #expect(again.w == normal.w && again.h == normal.h)
    }

    private func count(_ shot: Shot, where match: (Int, Int, Int) -> Bool) -> Int {
        var total = 0
        for y in 0..<shot.height { for x in 0..<shot.width where shot.alpha(x, y) == 255 {
            let c = shot.color(x, y)
            if match(c.r, c.g, c.b) { total += 1 }
        } }
        return total
    }

    @Test("the text takes the colour that was chosen, the outline stays dark, and the file's own colour comes back")
    func color() async throws {
        let (session, renderer) = try await renderer()
        defer { renderer.close(); session.close() }
        let white = { (r: Int, g: Int, b: Int) in r > 235 && g > 235 && b > 235 }
        let yellow = { (r: Int, g: Int, b: Int) in abs(r - 0xFF) < 12 && abs(g - 0xD5) < 12 && abs(b - 0x4F) < 12 }
        let dark = { (r: Int, g: Int, b: Int) in r < 30 && g < 30 && b < 30 }
        #expect(count(shot(renderer), where: white) > 200 && count(shot(renderer), where: yellow) == 0, "plain text is white")
        renderer.appearance = SubtitleAppearance(color: 0xFFD54F)
        let tinted = shot(renderer)
        #expect(count(tinted, where: yellow) > 200 && count(tinted, where: white) == 0, "yellow text")
        #expect(count(tinted, where: dark) > 100, "the outline is still dark")
        renderer.appearance = .standard
        #expect(count(shot(renderer), where: white) > 200)
    }

    @Test("a background puts one box behind the lines, shaded or solid, the text white unless a colour is chosen; none gives the file's look back")
    func background() async throws {
        let (session, renderer) = try await renderer()
        defer { renderer.close(); session.close() }
        let white = { (r: Int, g: Int, b: Int) in r > 235 && g > 235 && b > 235 }
        let yellow = { (r: Int, g: Int, b: Int) in abs(r - 0xFF) < 12 && abs(g - 0xD5) < 12 && abs(b - 0x4F) < 12 }
        let plain = shot(renderer)
        let letters = try #require(plain.bounds())
        #expect(plain.fill < 0.7, "letters with an outline leave most of their box clear")

        renderer.appearance = SubtitleAppearance(background: .solid)
        let solid = shot(renderer)
        let box = try #require(solid.bounds())
        #expect(box.minX < letters.minX - 4 && box.maxX > letters.maxX + 4 && box.minY < letters.minY - 4 && box.maxY > letters.maxY + 4,
                "the box reaches past the letters: letters \(letters), box \(box)")
        #expect(solid.fill > 0.98, "solid: the whole box is opaque")
        #expect(solid.count(alphaIn: 140...180) < 50, "solid: nothing part clear")
        #expect(count(solid, where: white) > 200, "the text is white without a colour of its own")

        renderer.appearance = SubtitleAppearance(background: .shaded)
        let shaded = shot(renderer)
        let shadedBox = try #require(shaded.bounds())
        let area = (shadedBox.maxX - shadedBox.minX + 1) * (shadedBox.maxY - shadedBox.minY + 1)
        #expect(shaded.count(alphaIn: 140...180) > area / 2, "shaded: most of the box lets the picture through")
        #expect(count(shaded, where: white) > 200)

        renderer.appearance = SubtitleAppearance(color: 0xFFD54F, background: .shaded)
        let tinted = shot(renderer)
        #expect(count(tinted, where: yellow) > 200 && count(tinted, where: white) == 0, "a chosen colour over the box")

        renderer.appearance = .standard
        let again = try #require(shot(renderer).bounds())
        #expect(again.minX == letters.minX && again.maxX == letters.maxX && again.minY == letters.minY && again.maxY == letters.maxY)
        #expect(!SubtitleAppearance(background: .shaded).isStandard)
    }

    @Test("a box in any colour and opacity: the presets are black boxes, a clear one is none")
    func boxColour() async throws {
        let (session, renderer) = try await renderer()
        defer { renderer.close(); session.close() }
        #expect(SubtitleAppearance.Background.shaded.box == 0x0000_009F && SubtitleAppearance.Background.solid.box == 0x0000_00FF)
        #expect(SubtitleAppearance(background: .none).box == nil && SubtitleAppearance(box: 0x2060_C000).box == nil, "a wholly clear box is none")
        #expect(ASSRenderCore.libassColour(0x0000_009F) == 0x0000_0060 && ASSRenderCore.libassColour(0x0000_00FF) == 0, "the presets draw as before")

        renderer.appearance = SubtitleAppearance(box: 0x2060_C0FF)
        let blue = shot(renderer)
        let box = try #require(blue.bounds())
        let corner = blue.color(box.minX + 2, box.minY + 2)
        #expect(abs(corner.r - 0x20) < 8 && abs(corner.g - 0x60) < 8 && abs(corner.b - 0xC0) < 8 && corner.a > 250, "an opaque blue box: \(corner)")

        renderer.appearance = SubtitleAppearance(color: 0x111111, box: 0xF0E0_4080)
        let half = shot(renderer)
        let halfBox = try #require(half.bounds(threshold: 100))
        let inside = half.color(halfBox.minX + 2, halfBox.minY + 2)
        #expect(abs(inside.a - 0x80) < 12 && abs(inside.r - 0xF0) < 10 && abs(inside.g - 0xE0) < 10, "a half-clear yellow box: \(inside)")
        #expect(!SubtitleAppearance(box: 0x0000_00FF).isStandard)
    }

    @Test("a sample line without a film: drawn by libass at the bottom in the middle, in the chosen look")
    func sample() throws {
        let renderer = try #require(SubtitleRenderer.sample("Subtitles will look like this."))
        defer { renderer.close() }
        let plain = Shot(renderer.frame(at: 1, size: frameSize))
        let letters = try #require(plain.bounds())
        #expect(letters.minY > Int(frameSize.height) * 3 / 4, "near the bottom: \(letters)")
        #expect(abs((letters.minX + letters.maxX) / 2 - Int(frameSize.width) / 2) < 20, "in the middle: \(letters)")
        #expect(!renderer.frame(at: 3_600, size: frameSize).images.isEmpty, "shown at every time")

        renderer.appearance = SubtitleAppearance(scale: 2, color: 0xFFD54F, background: .solid)
        let styled = Shot(renderer.frame(at: 1, size: frameSize))
        let big = try #require(styled.bounds())
        #expect(big.maxX - big.minX > letters.maxX - letters.minX + 100, "twice the size: \(big) against \(letters)")
        #expect(count(styled, where: { r, g, b in abs(r - 0xFF) < 12 && abs(g - 0xD5) < 12 && abs(b - 0x4F) < 12 }) > 200, "yellow text")
        #expect(styled.fill > 0.98, "on a solid box")
    }

    @Test("a delay moves the subtitles later or earlier, and taking it away puts them back")
    func delay() async throws {
        let (session, renderer) = try await renderer()          // the line is on screen from 1 s to 5 s
        defer { renderer.close(); session.close() }
        func shows(_ time: Double) -> Bool { !Shot(renderer.frame(at: time, size: frameSize)).isEmpty }
        try await renderer.prepare(at: 3)
        #expect(shows(2) && !shows(0.5) && !shows(5.5))
        renderer.delay = 3
        #expect(!shows(2) && shows(4.5) && shows(7) && !shows(8.5), "moved by three seconds")
        renderer.delay = -0.8
        #expect(shows(0.5) && !shows(4.5))
        renderer.delay = 0
        #expect(shows(2) && !shows(0.5))
        renderer.delay = .nan
        #expect(renderer.delay == 0, "a value that is not a number is ignored")
    }

    @Test("sizes are kept inside the range and a value that is not a number counts as the file's size")
    func range() {
        #expect(SubtitleAppearance(scale: 10).scale == 2.5 && SubtitleAppearance(scale: 0.1).scale == 0.5 && SubtitleAppearance(scale: .nan).scale == 1)
        #expect(SubtitleAppearance(color: 0x1_FF8800).color == 0xFF8800)
        #expect(SubtitleAppearance.standard.isStandard && !SubtitleAppearance(scale: 1.2).isStandard && !SubtitleAppearance(color: 0xFFFFFF).isStandard)
    }
}

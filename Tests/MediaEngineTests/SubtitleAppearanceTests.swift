import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import MediaEngine

private let frameSize = CGSize(width: 960, height: 540)

@Suite("Subtitle size, colour, background, font and outline", .fontsAreReady)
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

    @Test("another font draws other letters at nearly the same height, and the standard font gives the first look back (EGA-236)",
          arguments: SubtitleAppearance.Font.allCases.filter { $0 != .helvetica })
    func font(_ font: SubtitleAppearance.Font) async throws {
        let (session, renderer) = try await renderer()
        defer { renderer.close(); session.close() }
        let plain = shot(renderer), letters = try #require(plain.bounds())
        renderer.appearance = SubtitleAppearance(font: font)
        let other = shot(renderer), box = try #require(other.bounds())
        #expect(other.rgba != plain.rgba, "\(font.family) is not Helvetica")
        let height = Double(box.maxY - box.minY + 1) / Double(letters.maxY - letters.minY + 1)
        #expect(height > 0.85 && height < 1.15, "\(font.family) is \(height) as high as Helvetica")
        renderer.appearance = .standard
        #expect(shot(renderer).rgba == plain.rgba)
    }

    /// A collection of the block font (its letters are rectangles) with families, weights and slants of their own. A name is as long as the font's.
    private func collection(_ faces: [(family: String, weight: Int, isSlanted: Bool)]) throws -> Data {
        let block = try Data(contentsOf: Fixture.root.appendingPathComponent("Fixtures/src/BlockFont.ttf"))
        func bytes(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        func number(_ font: Data, _ at: Int, _ count: Int) -> Int { font[at..<at + count].reduce(0) { $0 << 8 | Int($1) } }
        func utf16(_ text: String) -> Data { Data(text.utf16.flatMap { bytes(Int($0), 2) }) }
        let header = 12 + 4 * faces.count, length = (block.count + 3) / 4 * 4
        var file = Data("ttcf".utf8)
        file.append(contentsOf: bytes(0x10000, 4) + bytes(faces.count, 4) + faces.indices.flatMap { bytes(header + $0 * length, 4) })
        for (index, face) in faces.enumerated() {
            var font = block
            while let place = font.range(of: utf16("Media Blocks")) { font.replaceSubrange(place, with: utf16(face.family)) }
            for table in (0..<number(font, 4, 2)).map({ 12 + 16 * $0 }) {
                let start = number(font, table + 8, 4)
                if font[table..<table + 4].elementsEqual("OS/2".utf8) {
                    font.replaceSubrange(start + 4..<start + 6, with: bytes(face.weight, 2))
                    font.replaceSubrange(start + 62..<start + 64, with: bytes(face.isSlanted ? 1 : 0x40, 2))
                }
                font.replaceSubrange(table + 8..<table + 12, with: bytes(start + header + index * length, 4))
            }
            file.append(font)
            file.append(Data(count: length - font.count))
        }
        return file
    }

    @Test("a font file is read by the engine itself; letters it lacks come from the system, and a file that is none or gone changes nothing (EGA-309)")
    func ownFont() async throws {
        let file = Fixture.root.appendingPathComponent("Fixtures/src/BlockFont.ttf")
        let (session, renderer) = try await renderer()
        defer { renderer.close(); session.close() }
        let plain = shot(renderer).rgba
        renderer.appearance = SubtitleAppearance(font: .georgia)
        let georgia = shot(renderer).rgba
        renderer.appearance = SubtitleAppearance(font: .georgia, fontFile: file)
        let blocks = shot(renderer).rgba
        #expect(blocks != plain && blocks != georgia && !renderer.appearance.isStandard)
        renderer.appearance = SubtitleAppearance(bold: true, fontFile: file)
        #expect(shot(renderer).rgba != blocks, "bold")
        for none in [Fixture.root.appendingPathComponent("Fixtures/src/subtitle-en.srt"), Fixture.root.appendingPathComponent("no such font.ttf")] {
            #expect(!SubtitleAppearance.isFont(none))
            renderer.appearance = SubtitleAppearance(font: .georgia, fontFile: none)
            #expect(shot(renderer).rgba == georgia)
        }
        renderer.appearance = .standard
        #expect(shot(renderer).rgba == plain)
        let core = try #require(ASSRenderCore(fonts: [], storageSize: nil))
        core.isPlain = true
        core.setAppearance(SubtitleAppearance(fontFile: file))
        #expect(core.loadScript(Data(CueScript.script(cues: [SubtitleCue(start: 0, end: 2, text: "Привет")]).utf8)))
        #expect(core.render(atMilliseconds: 1000, width: 960, height: 540).rendered != nil)
    }

    @Test("of a file with several fonts the upright one nearest to the regular weight is taken, and a broken file is no font")
    func fontCollection() async throws {
        let faces = [("Harbour Thin", 100, false), ("Harbour Slan", 400, true), ("Harbour Book", 500, false), ("Harbour Bold", 700, false)]
        let file = try collection(faces)
        #expect(FontFile.family(in: file) == "Harbour Book")
        #expect(FontFile.family(in: try collection([faces[0]])) == "Harbour Thin")
        for length in stride(from: 0, to: file.count, by: 97) { _ = FontFile.family(in: file.prefix(length)) }
        #expect(FontFile.family(in: file.prefix(40)) == nil && FontFile.family(in: Data()) == nil)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).ttc")
        defer { try? FileManager.default.removeItem(at: url) }
        try file.write(to: url)
        let (session, renderer) = try await renderer()
        defer { renderer.close(); session.close() }
        renderer.appearance = SubtitleAppearance(fontFile: Fixture.root.appendingPathComponent("Fixtures/src/BlockFont.ttf"))
        let blocks = shot(renderer).rgba
        renderer.appearance = SubtitleAppearance(fontFile: url)
        #expect(shot(renderer).rgba == blocks, "the same rectangles")
    }

    @Test("bold makes the letters heavier, and a line that ends its own bold goes on in the person's weight (EGA-236)")
    func bold() async throws {
        let (session, renderer) = try await renderer()
        defer { renderer.close(); session.close() }
        let white = { (r: Int, g: Int, b: Int) in r > 235 && g > 235 && b > 235 }
        let regular = count(shot(renderer), where: white)
        renderer.appearance = SubtitleAppearance(bold: true)
        #expect(Double(count(shot(renderer), where: white)) > Double(regular) * 1.2)

        func drawn(_ text: String, bold: Bool) throws -> [UInt8] {
            let sample = try #require(SubtitleRenderer.sample(text))
            defer { sample.close() }
            sample.appearance = SubtitleAppearance(bold: bold)
            return Shot(sample.frame(at: 1, size: frameSize)).rgba
        }
        #expect(try drawn("<b>Hello</b> world", bold: true) == drawn("Hello world", bold: true))
        #expect(try drawn("<b>Hello</b> world", bold: false) != drawn("<b>Hello world</b>", bold: false), "without it, bold ends where the line says")
    }

    @Test("the outline can be taken away or made strong, with a box too (EGA-236)")
    func outline() async throws {
        let (session, renderer) = try await renderer()
        defer { renderer.close(); session.close() }
        let dark = { (r: Int, g: Int, b: Int) in r < 30 && g < 30 && b < 30 }
        let white = { (r: Int, g: Int, b: Int) in r > 235 && g > 235 && b > 235 }
        let thin = shot(renderer), edge = count(thin, where: dark)
        renderer.appearance = SubtitleAppearance(outline: .none)
        let none = shot(renderer)
        #expect(count(none, where: dark) == 0 && count(none, where: white) > 200, "only the white letters are left")
        renderer.appearance = SubtitleAppearance(outline: .strong)
        #expect(Double(count(shot(renderer), where: dark)) > Double(edge) * 1.2)
        renderer.appearance = SubtitleAppearance(outline: .thin)
        #expect(shot(renderer).rgba == thin.rgba)

        let box = SubtitleAppearance(background: .solid).box
        for outline in SubtitleAppearance.Outline.allCases {
            renderer.appearance = SubtitleAppearance(box: box, outline: outline)
            #expect(shot(renderer).fill > 0.98, "the box stays whole, outline \(outline)")
        }
    }

    @Test("an ASS file keeps the font, the weight and the outline its author chose (EGA-236)")
    func styledFile() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { session.close() }
        let script = assScript(["Dialogue: 0,0:00:01.00,0:00:09.00,Default,,0,0,0,,Hello world"], font: "Helvetica", size: 40)
        try session.add(SubtitleTrack(data: Data(script.utf8), name: "Film.en.ass"))
        let renderer = try await session.makeSubtitleRenderer(for: try #require(session.overlayChoices.first { $0.isExternal }))
        defer { renderer.close() }
        try await renderer.prepare(at: 2)
        let own = shot(renderer)
        #expect(!own.isEmpty)
        renderer.appearance = SubtitleAppearance(font: .georgia, bold: true, outline: .strong)
        #expect(shot(renderer).rgba == own.rgba)
    }

    /// Words in the alphabets of the languages the app speaks, made up for the test.
    static let greetings = ["Ελληνικά άήώ", "Русский ёъ", "Українська ґєії", "Polski ąćęłńśźż", "Magyar őű", "Türkçe ğışİ", "Română șț", "简体中文们这", "繁體中文們這",
                            "日本語のテキスト", "한국어 자막", "हिन्दी उपशीर्षक"]

    @Test("every font shows every language the app speaks, with the system's fonts for what it lacks (EGA-236)", arguments: SubtitleAppearance.Font.allCases)
    func alphabets(_ font: SubtitleAppearance.Font) throws {
        for text in Self.greetings {
            let core = try #require(ASSRenderCore(fonts: [], storageSize: nil))
            #expect(core.loadScript(Data(CueScript.script(cues: [SubtitleCue(start: 0, end: 10, text: text)]).utf8)))
            core.isPlain = true
            core.setAppearance(SubtitleAppearance(font: font, bold: true))
            let shot = Shot(core.render(atMilliseconds: 1000, width: 960, height: 540).rendered, frame: (960, 540))
            let box = try #require(shot.bounds(), "\(font.family): \(text)")
            #expect(box.maxX - box.minX > 60 && shot.fill < 0.9, "\(font.family): \(text), \(box), fill \(shot.fill)")
            #expect(!core.log.all.contains { $0.contains("failed to find any fallback") }, "\(font.family): \(text): \(core.log.all)")
        }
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
        #expect(!SubtitleAppearance(font: .verdana).isStandard && !SubtitleAppearance(bold: true).isStandard && !SubtitleAppearance(outline: .none).isStandard)
    }
}

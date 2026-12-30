import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import MediaEngine

/// Letters the system has only in a font libass cannot open: Chinese ones, and Japanese ones beside them.
@Suite("Letters of the system's Chinese font", .fontsAreReady)
struct SystemLettersTests {
    private func core(_ text: String, font: String = "Helvetica", fonts: [(name: String, data: Data)] = []) throws -> ASSRenderCore {
        let core = try #require(ASSRenderCore(fonts: fonts, storageSize: nil))
        let script = assScript(["Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,{\\pos(0,0)}\(text)"], font: font, size: 100)
        #expect(core.loadScript(Data(script.utf8)))
        return core
    }

    private func shot(_ core: ASSRenderCore, at milliseconds: Int64 = 1000) -> Shot {
        Shot(core.render(atMilliseconds: milliseconds, width: 640, height: 360).rendered, frame: (640, 360))
    }

    private func isAllThere(_ core: ASSRenderCore) -> Bool { !core.log.all.contains { $0.contains("failed to find any fallback") } }

    @Test("every letter has a shape of its own, not the same empty box", arguments: ["Helvetica", "Georgia", "PingFang SC", "No Such Font"])
    func shapes(font: String) throws {
        var seen: Set<[UInt8]> = []
        let letters = ["们", "这", "們", "這", "语", "語", "日", "の", "，"]
        for letter in letters {
            let core = try core(letter, font: font)
            let shot = shot(core)
            #expect(shot.bounds() != nil && isAllThere(core), "\(letter): \(core.log.all.suffix(3))")
            seen.insert(shot.rgba)
        }
        #expect(seen.count == letters.count)
    }

    @Test("the letters of later lines are drawn too, those of the first stay as they were, and an attached font stays in use")
    func laterLines() throws {
        let core = try #require(ASSRenderCore(fonts: try blockFont(), storageSize: nil))
        #expect(core.startTrack(header: Data(assScript([]).utf8)))
        func add(_ text: String, second: Int64, order: Int, font: String = "Helvetica") {
            core.addEvent(Data("\(order),0,Default,,0,0,0,,{\\pos(0,0)\\fn\(font)}\(text)".utf8), start: second * 1000, duration: 1000)
        }
        add("你好", second: 0, order: 0)
        let first = shot(core, at: 500)
        #expect(!first.isEmpty && isAllThere(core))
        for second in 1...12 { add(["天地", "山水", "风雨", "花鸟", "春夏", "秋冬", "东西", "南北", "上下", "左右", "大小", "多少"][second - 1], second: Int64(second), order: second) }
        for second in 1...12 {
            let line = shot(core, at: Int64(second) * 1000 + 500)
            #expect(!line.isEmpty && line.fill < 0.7)
        }
        for second in 13...26 {
            // One at a time, as a film's lines come while it plays: more batches than libass takes fonts.
            add(String(try #require(Unicode.Scalar(0x4E00 + second * 37))), second: Int64(second), order: second)
            #expect(!shot(core, at: Int64(second) * 1000 + 500).isEmpty)
        }
        add("AAA", second: 30, order: 30, font: "Media Blocks")
        #expect(shot(core, at: 30_500).columnRuns().count == 3, "three solid blocks")
        #expect(shot(core, at: 500).rgba == first.rgba)
        #expect(isAllThere(core))
    }

    @Test("Japanese characters stand as high as the kana beside them, in their Japanese shapes")
    func japanese() throws {
        let kanji = try #require(shot(try core("国のの")).bounds()), kana = try #require(shot(try core("ののの")).bounds())
        let height = Double(kanji.maxY - kanji.minY) / Double(kana.maxY - kana.minY)
        #expect(height > 0.95 && height < 1.4, "\(height)")

        let hiragino = CTFontCreateWithName("HiraginoSans-W4" as CFString, 1000, nil)
        try #require(CTFontCopyFamilyName(hiragino) as String == "Hiragino Sans")
        func alone(_ text: String) -> CGRect? {
            var letters = SystemLetters()
            letters.add(Data(text.utf8))
            return letters.data().flatMap { Self.bounds("直", in: $0) }
        }
        guard let japanese = alone("直の") else { return }                 // the system's fonts serve libass by themselves here
        let own = Self.bounds("直", of: hiragino)
        #expect(abs(japanese.width - own.width) < 6 && abs(japanese.height - own.height) < 6, "\(japanese), \(own)")
        #expect(alone("直の们") != japanese, "with a letter only Chinese has, the text is Chinese")
    }

    private static func bounds(_ letter: Unicode.Scalar, in data: Data) -> CGRect? {
        guard let descriptor = CTFontManagerCreateFontDescriptorFromData(data as CFData) else { return nil }
        return bounds(letter, of: CTFontCreateWithFontDescriptor(descriptor, 1000, nil))
    }

    private static func bounds(_ letter: Unicode.Scalar, of font: CTFont) -> CGRect {
        OutlineFont.glyph(letter.value, in: font).flatMap { CTFontCreatePathForGlyph(font, $0, nil)?.boundingBoxOfPath } ?? .null
    }

    @Test("the font made in memory is one the system reads, with the same shapes", arguments: ["Helvetica", "HiraginoSans-W4"])
    func font(_ name: String) throws {
        let source = CTFontCreateWithName(name as CFString, CGFloat(OutlineFont.unitsPerEm), nil)
        var font = OutlineFont()
        let added = "ABgß& 8".unicodeScalars.map { font.add($0.value, from: source) }, unknown = font.add(0x10FFFD, from: source)
        #expect(added.allSatisfy(\.self) && !unknown, "all but the letter the font does not have")
        let data = font.data(families: ["Made Here", "Made There"])
        for letter in "ABgß&8".unicodeScalars {
            let made = try #require(Self.bounds(letter, in: data)), own = Self.bounds(letter, of: source)
            #expect(abs(made.minX - own.minX) < 3 && abs(made.maxX - own.maxX) < 3 && abs(made.minY - own.minY) < 3 && abs(made.maxY - own.maxY) < 3,
                    "\(letter): \(made), \(own)")
        }
    }

    @Test("text in letters libass finds by itself needs no font")
    func none() {
        var letters = SystemLetters()
        letters.add(Data("Hello, Привет, Ελληνικά, naïve".utf8))
        #expect(!letters.isChanged)
        let font = letters.data()
        #expect(font == nil)
        letters.add(Data([0xE4, 0xBB]))                                    // cut off in the middle of a letter
        #expect(!letters.isChanged)
    }
}

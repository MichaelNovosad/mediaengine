import CoreGraphics
import CoreText
import Foundation

/// The letters of a track that libass cannot get from the system by itself (found 2026-12-23). Since iOS 18 and macOS 15 the system's Chinese font,
/// PingFang, keeps its outlines only in a table of Apple's own (`hvgl`), which FreeType does not read: libass found the font, could not open it,
/// and drew an empty box for every Chinese character, and for the Japanese ones the system also takes from PingFang. CoreText can draw them, so
/// the engine makes a small font of just the letters a track uses, in memory, and gives it to libass under PingFang's names.
struct SystemLetters {
    /// The families the system's Chinese font answers to; libass asks for one of them, by the languages of the device.
    private static let chinese = ["PingFang SC", "PingFang TC", "PingFang HK", "PingFang MO"]

    /// There are letters the font handed out last does not have.
    private(set) var isChanged = false
    private var scalars: Set<UInt32> = []
    private var font = OutlineFont()
    private var families = Set(Self.chinese)
    /// A family's fonts share their format: by PostScript name, whether libass can open the file.
    private var readable: [String: Bool] = [:]
    private var sawKana = false
    /// An ideograph the Japanese font does not have: the text is Chinese, or Chinese beside Japanese.
    private var sawChinese = false

    private let plain = CTFontCreateWithName("Helvetica" as CFString, CGFloat(OutlineFont.unitsPerEm), nil)
    private let pingFang = Self.font("PingFangSC-Regular", of: "PingFang SC")
    private let hiragino = Self.font("HiraginoSans-W4", of: "Hiragino Sans") ?? Self.font("HiraginoSans-W3", of: "Hiragino Sans")

    /// `nil` when the device does not have it: CoreText gives another font then.
    private static func font(_ name: String, of family: String) -> CTFont? {
        let font = CTFontCreateWithName(name as CFString, CGFloat(OutlineFont.unitsPerEm), nil)
        return CTFontCopyFamilyName(font) as String == family ? font : nil
    }

    /// Takes the letters of a script or of one line of it (UTF-8).
    mutating func add(_ text: Data) {
        var new: [UInt32] = []
        text.withUnsafeBytes { bytes in
            var index = 0
            while index < bytes.count {
                let lead = bytes[index]
                index += 1
                if lead < 0xC2 { continue }                     // ASCII, which every font has, or the middle of a letter
                let more = lead < 0xE0 ? 1 : lead < 0xF0 ? 2 : 3
                guard index + more <= bytes.count else { break }
                var value = UInt32(lead) & (0x3F >> UInt32(more))
                for offset in 0..<more { value = value << 6 | UInt32(bytes[index + offset] & 0x3F) }
                index += more
                if scalars.insert(value).inserted { new.append(value) }
            }
        }
        guard !new.isEmpty else { return }
        let wasJapanese = isJapanese
        if !sawKana { sawKana = new.contains(where: Self.isKana) }
        if !sawChinese, let hiragino {
            sawChinese = new.contains { Self.isIdeograph($0) && OutlineFont.glyph($0, in: hiragino) == nil }
        }
        if isJapanese != wasJapanese {
            // Now the other font's shapes are the right ones, also for the letters before.
            font = OutlineFont()
            new = Array(scalars)
        }
        for value in new { take(value) }
    }

    /// The font with all letters so far; `nil` when libass needs none.
    mutating func data() -> Data? {
        isChanged = false
        return font.isEmpty ? nil : font.data(families: families.sorted())
    }

    /// Kana and nothing the Japanese font lacks: its characters stand beside its kana then, in their Japanese shapes.
    private var isJapanese: Bool { sawKana && !sawChinese }

    private static func isKana(_ value: UInt32) -> Bool { (0x3041...0x30FF).contains(value) || (0xFF66...0xFF9D).contains(value) }

    private static func isIdeograph(_ value: UInt32) -> Bool {
        (0x3400...0x9FFF).contains(value) || (0xF900...0xFAFF).contains(value) || (0x20000...0x3FFFF).contains(value)
    }

    private mutating func take(_ value: UInt32) {
        guard let scalar = Unicode.Scalar(value) else { return }
        let text = String(scalar) as CFString
        let found = CTFontCreateForString(plain, text, CFRange(location: 0, length: CFStringGetLength(text)))
        var source: CTFont?
        if !isReadable(found) {
            source = found
            families.insert(CTFontCopyFamilyName(found) as String)
        } else if value >= 0x2E80, let pingFang, !isReadable(pingFang) {
            // Another font of the script (a serif one, PingFang itself) can lead to PingFang where Helvetica does not.
            source = pingFang
        }
        guard let source else { return }
        if isJapanese, value >= 0x2E80, let hiragino, font.add(value, from: hiragino) { isChanged = true; return }
        if font.add(value, from: source) { isChanged = true }
    }

    /// Whether FreeType can open the font's file. Only outlines in Apple's own table are the trouble; pictures (emoji) stay as they are.
    private mutating func isReadable(_ font: CTFont) -> Bool {
        let name = CTFontCopyPostScriptName(font) as String
        if let known = readable[name] { return known }
        let own = CTFontHasTable(font, CTFontTableTag(0x6876_676C))                                          // hvgl
        let common = [0x676C_7966, 0x4346_4620, 0x4346_4632].contains { CTFontHasTable(font, CTFontTableTag($0)) }     // glyf, CFF, CFF2
        readable[name] = !own || common
        return !own || common
    }
}

/// A TrueType font made in memory of outlines CoreText draws.
struct OutlineFont {
    static let unitsPerEm = 1000
    /// The lines' measures: those of the system's Japanese font, whose kana stand beside these letters. libass takes the size of a letter from the
    /// "win" pair, so another pair would make them larger or smaller than the kana.
    private static let ascent = 880, descent = 120, winAscent = 1015, winDescent = 242

    private struct Glyph {
        /// As the `glyf` table wants it; empty for a blank.
        var outline: [UInt8]
        var advance: Int
        var left: Int
        var points: Int
        var contours: Int
    }

    private var glyphs: [UInt32: Glyph] = [:]

    var isEmpty: Bool { glyphs.isEmpty }

    static func glyph(_ value: UInt32, in font: CTFont) -> CGGlyph? {
        guard let scalar = Unicode.Scalar(value) else { return nil }
        let units = Array(String(scalar).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        guard CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count), glyphs[0] != 0 else { return nil }
        return glyphs[0]
    }

    /// Takes a letter from a font made at `unitsPerEm` points; `false` when the font does not have it.
    mutating func add(_ value: UInt32, from font: CTFont) -> Bool {
        guard var glyph = Self.glyph(value, in: font) else { return false }
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
        let shape = CTFontCreatePathForGlyph(font, glyph, nil).map(Self.contours) ?? []
        glyphs[value] = Self.encoded(shape, advance: Int(advance.width.rounded()))
        return true
    }

    // MARK: Outlines

    private struct Point: Equatable {
        var x: Int, y: Int
        var isOn: Bool
    }

    private static func contours(_ path: CGPath) -> [[Point]] {
        var contours: [[Point]] = [], open: [Point] = [], last = CGPoint.zero
        func point(_ at: CGPoint, _ isOn: Bool) -> Point { Point(x: Int(at.x.rounded()), y: Int(at.y.rounded()), isOn: isOn) }
        func close() {
            // The way back to the start is drawn by itself.
            if open.count > 1, open.first == open.last { open.removeLast() }
            if open.count > 2 { contours.append(open) }
            open = []
        }
        path.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                close()
                last = points[0]
                open = [point(last, true)]
            case .addLineToPoint:
                last = points[0]
                open.append(point(last, true))
            case .addQuadCurveToPoint:
                last = points[1]
                open += [point(points[0], false), point(last, true)]
            case .addCurveToPoint:
                for quad in quads(from: last, points[0], points[1], to: points[2]) { open += [point(quad.control, false), point(quad.end, true)] }
                last = points[2]
            case .closeSubpath: close()
            @unknown default: break
            }
        }
        close()
        return contours
    }

    /// TrueType has only curves with one control point: three of them follow a letter's curve with two to within a unit or so.
    private static func quads(from start: CGPoint, _ first: CGPoint, _ second: CGPoint, to end: CGPoint) -> [(control: CGPoint, end: CGPoint)] {
        func at(_ t: CGFloat) -> (place: CGPoint, slope: CGPoint) {
            let u = 1 - t
            func value(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat { u * u * u * a + 3 * u * u * t * b + 3 * u * t * t * c + t * t * t * d }
            func slope(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat { 3 * u * u * (b - a) + 6 * u * t * (c - b) + 3 * t * t * (d - c) }
            return (CGPoint(x: value(start.x, first.x, second.x, end.x), y: value(start.y, first.y, second.y, end.y)),
                    CGPoint(x: slope(start.x, first.x, second.x, end.x), y: slope(start.y, first.y, second.y, end.y)))
        }
        let parts = 3, half = 0.5 / CGFloat(parts)
        return (0..<parts).map { part in
            let from = at(CGFloat(part) / CGFloat(parts)), to = at(CGFloat(part + 1) / CGFloat(parts))
            let control = CGPoint(x: (from.place.x + from.slope.x * half + to.place.x - to.slope.x * half) / 2,
                                  y: (from.place.y + from.slope.y * half + to.place.y - to.slope.y * half) / 2)
            return (control, to.place)
        }
    }

    private static func encoded(_ contours: [[Point]], advance: Int) -> Glyph {
        let points = contours.flatMap(\.self)
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(), let minY = points.map(\.y).min(), let maxY = points.map(\.y).max()
        else { return Glyph(outline: [], advance: advance, left: 0, points: 0, contours: 0) }
        var bytes = Bytes()
        bytes.add16(contours.count, minX, minY, maxX, maxY)
        var end = -1
        for contour in contours { end += contour.count; bytes.add16(end) }
        bytes.add16(0)                                                   // no instructions
        bytes.all += points.map { $0.isOn ? 1 : 0 }
        var before = 0
        for point in points { bytes.add16(point.x - before); before = point.x }
        before = 0
        for point in points { bytes.add16(point.y - before); before = point.y }
        bytes.pad()
        return Glyph(outline: bytes.all, advance: advance, left: minX, points: points.count, contours: contours.count)
    }

    // MARK: The file

    private struct Bytes {
        var all: [UInt8] = []

        mutating func add16(_ values: Int...) { for value in values { all.append(UInt8(truncatingIfNeeded: value >> 8)); all.append(UInt8(truncatingIfNeeded: value)) } }
        mutating func add32(_ values: Int...) { for value in values { add16(value >> 16, value) } }
        mutating func pad() { while all.count % 4 != 0 { all.append(0) } }
    }

    /// The font as a file; every name in `families` finds it.
    func data(families: [String]) -> Data {
        let letters = glyphs.sorted { $0.key < $1.key }.prefix(65_000)
        let count = letters.count + 1                                    // glyph 0 is the empty "not there"
        let widest = max(letters.map(\.value.advance).max() ?? 0, Self.unitsPerEm)

        var outlines: [UInt8] = [], places = Bytes(), widths = Bytes(), map = Bytes()
        places.add32(0, 0)
        widths.add16(Self.unitsPerEm, 0)
        for letter in letters {
            outlines += letter.value.outline
            places.add32(outlines.count)
            widths.add16(letter.value.advance, letter.value.left)
        }
        // One table of ranges, each a single letter.
        map.add16(0, 1, 3, 10)
        map.add32(12)
        map.add16(12, 0)
        map.add32(16 + 12 * letters.count, 0, letters.count)
        for (index, letter) in letters.enumerated() { map.add32(Int(letter.key), Int(letter.key), index + 1) }

        var head = Bytes(), hhea = Bytes(), maxp = Bytes(), os2 = Bytes(), post = Bytes()
        head.add32(0x0001_0000, 0x0001_0000, 0, 0x5F0F_3CF5)
        head.add16(0, Self.unitsPerEm)
        head.add32(0, 0, 0, 0)                                           // made and changed: not said
        head.add16(-Self.unitsPerEm, -Self.unitsPerEm, 2 * Self.unitsPerEm, 2 * Self.unitsPerEm, 0, 8, 2, 1, 0)
        hhea.add32(0x0001_0000)
        hhea.add16(Self.ascent, -Self.descent, 0, widest, 0, 0, widest, 1, 0, 0, 0, 0, 0, 0, 0, count)
        maxp.add32(0x0001_0000)
        maxp.add16(count, letters.map(\.value.points).max() ?? 0, letters.map(\.value.contours).max() ?? 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0)
        os2.add16(0, Self.unitsPerEm, 400, 5, 0)
        os2.add16(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)                       // sub- and superscripts, strike-out, class
        os2.all += [UInt8](repeating: 0, count: 30)                      // the look in numbers, Unicode ranges, vendor
        os2.add16(0x40, Int(letters.first?.key ?? 0) & 0xFFFF, 0xFFFF, Self.ascent, -Self.descent, 0, Self.winAscent, Self.winDescent)
        post.add32(0x0003_0000, 0, 0, 0, 0, 0, 0, 0)

        let tables: [(name: String, bytes: [UInt8])] = [
            ("OS/2", os2.all), ("cmap", map.all), ("glyf", outlines), ("head", head.all), ("hhea", hhea.all), ("hmtx", widths.all), ("loca", places.all),
            ("maxp", maxp.all), ("name", Self.names(families)), ("post", post.all),
        ]
        var file = Bytes()
        file.add32(0x0001_0000)
        file.add16(tables.count, 128, 3, tables.count * 16 - 128)
        var place = 12 + 16 * tables.count
        for table in tables {
            file.all += Array(table.name.utf8)
            file.add32(0, place, table.bytes.count)                      // FreeType does not look at the check sums
            place += (table.bytes.count + 3) / 4 * 4
        }
        for table in tables {
            file.all += table.bytes
            file.pad()
        }
        return Data(file.all)
    }

    private static func names(_ families: [String]) -> [UInt8] {
        // A family's name can stand once per language; which language does not matter here.
        var records = families.enumerated().map { (language: 0x0409 + $0.offset * 0x0400, id: 1, text: $0.element) }
        records += [(0x0409, 2, "Regular"), (0x0409, 4, "MediaEngine System Letters"), (0x0409, 6, "SystemLetters-Regular")]
        records.sort { ($0.language, $0.id) < ($1.language, $1.id) }
        var table = Bytes(), texts = Bytes()
        table.add16(0, records.count, 6 + 12 * records.count)
        for record in records {
            let units = Array(record.text.utf16)
            table.add16(3, 1, record.language, record.id, 2 * units.count, texts.all.count)
            for unit in units { texts.add16(Int(unit)) }
        }
        return table.all + texts.all
    }
}

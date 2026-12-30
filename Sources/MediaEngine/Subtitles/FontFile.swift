import Foundation

/// A font file of the person's own (``SubtitleAppearance/fontFile``), given to libass as it is.
///
/// Why not by its name through the system: a font the app registers for its process (`CTFontManagerRegisterFontsForURL`) while other threads look
/// fonts up can leave every one of them waiting for an answer of macOS's font service for good (2026-12-30: 9 of 24 test runs), and libass
/// knows a file only by the names it has for Windows, which the system does not always show ("Family Light" is "Family" there).
struct FontFile {
    let url: URL
    let data: Data
    /// The family name libass finds the font by: of the upright face nearest to the regular weight, in a file with several.
    let family: String

    /// `nil`: there is no font in the file that libass could find.
    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), let family = Self.family(in: data) else { return nil }
        self.url = url
        self.data = data
        self.family = family
    }

    static func family(in data: Data) -> String? {
        let font = Reader(data: data)
        let faces = font.tag(0) == "ttcf" ? (0..<min(font.long(8), 256)).map { font.long(12 + 4 * $0) } : [0]
        var best: (family: String, distance: Int)?
        for face in faces {
            guard ["\0\u{1}\0\0", "OTTO", "true"].contains(font.tag(face)), let family = font.family(face) else { continue }
            let style = font.table("OS/2", face)
            let weight = style.map { font.short($0 + 4) } ?? 400, isSlanted = style.map { font.short($0 + 62) & 1 == 1 } ?? false
            let distance = abs(weight - 400) + (isSlanted ? 1000 : 0)
            if distance < best?.distance ?? .max { best = (family, distance) }
        }
        return best?.family
    }

    /// Reads the file's tables; what lies outside it counts as 0.
    private struct Reader {
        let data: Data

        private func byte(_ at: Int) -> Int { at >= 0 && at < data.count ? Int(data[data.startIndex + at]) : 0 }
        func short(_ at: Int) -> Int { byte(at) << 8 | byte(at + 1) }
        func long(_ at: Int) -> Int { short(at) << 16 | short(at + 2) }
        func tag(_ at: Int) -> String { String((0..<4).map { Character(UnicodeScalar(UInt8(byte(at + $0)))) }) }

        func table(_ name: String, _ face: Int) -> Int? {
            (0..<short(face + 4)).lazy.map { face + 12 + 16 * $0 }.first { tag($0) == name }.map { long($0 + 8) }
        }

        /// The family name (1) for Windows, as libass reads it.
        func family(_ face: Int) -> String? {
            guard let names = table("name", face) else { return nil }
            let texts = names + short(names + 4)
            for record in (0..<short(names + 2)).lazy.map({ names + 6 + 12 * $0 }) where short(record) == 3 && short(record + 6) == 1 {
                let start = texts + short(record + 10), end = start + short(record + 8)
                guard start < end, end <= data.count else { continue }
                let text = String(bytes: data[data.startIndex + start..<data.startIndex + end], encoding: .utf16BigEndian)
                if let text, !text.isEmpty { return text }
            }
            return nil
        }
    }
}

import CoreText
import Foundation

/// The name libass knows a family of fonts by. libass compares only the names a font file has for Windows: the old family name (1), which for a
/// weight of its own is "Family Light", and the full name (4). The system calls all of them "Family" (16), so that a family with only a light
/// file, or one variable file that starts at Thin, was not found and the lines came in Helvetica (2026-12-30).
enum FontNames {
    /// `family` where a file has it as its own name or none is found; else the full name of the upright font nearest to the regular weight.
    static func forLibass(_ family: String) -> String {
        let wanted = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        guard let found = CTFontDescriptorCreateMatchingFontDescriptors(wanted, NSSet(object: kCTFontFamilyNameAttribute)) as? [CTFontDescriptor]
        else { return family }
        var best: (name: String, distance: Double)?
        for descriptor in found {
            let names = windowsNames(CTFontCreateWithFontDescriptor(descriptor, 12, nil))
            if names.contains(where: { $0.id == 1 && $0.text.caseInsensitiveCompare(family) == .orderedSame }) { return family }
            guard let name = (names.first { $0.id == 4 } ?? names.first { $0.id == 1 })?.text else { continue }
            let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any]
            let weight = (traits?[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0, slant = (traits?[kCTFontSlantTrait] as? NSNumber)?.doubleValue ?? 0
            let distance = abs(weight) + (slant == 0 ? 0 : 10)
            if distance < best?.distance ?? .infinity { best = (name, distance) }
        }
        return best?.name ?? family
    }

    /// The family (1) and full names (4) for Windows in the font's `name` table, as libass reads them.
    private static func windowsNames(_ font: CTFont) -> [(id: Int, text: String)] {
        guard let table = CTFontCopyTable(font, CTFontTableTag(kCTFontTableName), []) as Data? else { return [] }
        let bytes = [UInt8](table)
        func number(_ at: Int) -> Int { at + 1 < bytes.count ? Int(bytes[at]) << 8 | Int(bytes[at + 1]) : 0 }
        let texts = number(4)
        return (0..<number(2)).compactMap { index in
            let record = 6 + 12 * index, id = number(record + 6)
            guard number(record) == 3, id == 1 || id == 4 else { return nil }
            let start = texts + number(record + 10), end = start + number(record + 8)
            guard start < end, end <= bytes.count, let text = String(bytes: bytes[start..<end], encoding: .utf16BigEndian) else { return nil }
            return (id, text)
        }
    }
}

import Foundation

/// How large a script's dialogue is and how far from the bottom it stands, as most of its lines have it. Signs (text with a place or a shape
/// of its own) do not count.
struct DialogueLines {
    /// As shares of the frame's height. A font size counts the whole height of a line in ASS.
    struct Look: Hashable {
        var height: Double
        var margin: Double
    }

    private var counts: [Look: Int] = [:]
    /// The look most lines have; of two with as many, the one that had them first.
    private(set) var usual: Look?

    mutating func add(_ look: Look) {
        let count = counts[look, default: 0] + 1
        counts[look] = count
        if count > usual.flatMap({ counts[$0] }) ?? 0 { usual = look }
    }

    /// The tags that make libass take a line as a sign and leave it alone (`ass_event_has_hard_overrides`; `p` stands for `\pos`, `\pbo` and
    /// the drawings too).
    private static let signs = ["p", "move", "clip", "iclip", "org"].map { Array($0.utf8) }

    /// Whether a line's text makes it a sign, and the font size it sets before its first letter, if it does.
    static func read(_ text: UnsafeBufferPointer<UInt8>) -> (isSign: Bool, size: Double?) {
        var index = 0, size: Double?, hasLetters = false
        while index < text.count {
            if text[index] == UInt8(ascii: "{") {
                let end = text[index...].firstIndex(of: UInt8(ascii: "}")) ?? text.count
                // What stands before the first backslash is a note of the author's.
                for tag in text[(index + 1)..<end].split(separator: UInt8(ascii: "\\"), omittingEmptySubsequences: false).dropFirst() {
                    if signs.contains(where: { tag.starts(with: $0) }) { return (true, nil) }
                    if !hasLetters, tag.starts(with: "fs".utf8), let value = Double(String(decoding: tag.dropFirst(2), as: UTF8.self)), value > 0,
                       tag.dropFirst(2).first != UInt8(ascii: "+") { size = value }
                }
                index = end + 1
            } else {
                // "\{" is a brace to read, not the start of tags.
                index += text[index] == UInt8(ascii: "\\") ? 2 : 1
                hasLetters = true
            }
        }
        return (false, size)
    }
}

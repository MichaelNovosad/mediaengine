import CoreGraphics
import Foundation

/// The subtitles of a DVD in two files: `.idx`, a text with the size of the picture, the 16 colours and, for each language, the time of every
/// subtitle and its place in the `.sub`; and `.sub`, the pictures as the disc has them, in an MPEG program stream (private stream 1, one
/// substream for each language).
struct VobSubFile: Sendable, Equatable {
    struct Entry: Equatable {
        var time: Double
        var offset: Int64
    }

    struct Language: Sendable {
        /// As the file says it: "en", "--".
        var tag: String
        /// A name given by a person ("alt:").
        var name: String?
        /// The substream: 0 to 31.
        var stream: Int
        /// By time.
        var entries: [Entry]
    }

    let pictures: any ByteSource
    let canvas: CGSize
    /// The size and the colours, in the words of the `.idx`, for the decoder.
    let decoderSetup: Data
    /// Those that have subtitles, in the order of the file.
    let languages: [Language]
    /// The `.sub` was looked at (``opened()``).
    private let isChecked: Bool
    private let identity = UUID()

    static func == (one: VobSubFile, other: VobSubFile) -> Bool { one.identity == other.identity }

    /// Whether data begins like an `.idx`.
    static func isRecognized(_ head: Data) -> Bool {
        String(decoding: head.prefix(256), as: UTF8.self).range(of: "VobSub index file", options: .caseInsensitive) != nil
    }

    /// Whether data begins like a `.sub` of pictures (an MPEG program stream); other files with that ending are text.
    static func isPictures(_ head: Data) -> Bool { head.starts(with: [0, 0, 1, 0xBA]) }

    /// - Parameters:
    ///   - index: The whole `.idx`.
    ///   - pictures: The `.sub`.
    ///   - opensLater: Reads nothing of the `.sub` yet.
    init(index: Data, pictures: any ByteSource, opensLater: Bool = false) throws {
        let read = Index(index)
        guard !read.languages.isEmpty else {
            throw index.isEmpty ? MediaError.corrupt(detail: "the subtitle file is empty") : MediaError.corrupt(detail: "no subtitles found in the file")
        }
        self.pictures = pictures
        canvas = read.size
        decoderSetup = Data(("size: \(Int(read.size.width))x\(Int(read.size.height))\n" + (read.palette.map { "palette: \($0)\n" } ?? "")).utf8)

        // The two belong together, and the `.sub` may have been cut off: a language keeps what lies inside it, and a picture must be there.
        guard let length = pictures.length else { throw MediaError.unsupported(detail: "the length of the subtitle file is not known") }
        languages = read.languages.compactMap { language in
            var kept = language
            kept.entries.removeAll { $0.offset >= length }
            return kept.entries.isEmpty ? nil : kept
        }
        guard !languages.isEmpty else { throw MediaError.corrupt(detail: "no subtitles found in the file") }
        isChecked = !opensLater
        if !opensLater { try check() }
    }

    /// The file, its `.sub` looked at if it was not yet.
    func opened() throws -> VobSubFile {
        if !isChecked { try check() }
        return self
    }

    private func check() throws {
        let reader = try ChunkReader(pictures)
        guard Self.isPictures(try reader.bytes(at: 0, count: 4)) else { throw MediaError.corrupt(detail: "the .sub file has no pictures") }
        let packets = VobSubPackets(reader)
        let isReadable = try languages.contains { language in
            try language.entries.indices.prefix(5).contains { try packets.picture(at: $0, of: language) != nil }
        }
        guard isReadable else { throw MediaError.corrupt(detail: "no subtitles found in the file") }
    }

    /// What the `.idx` says.
    struct Index {
        var size = CGSize(width: 720, height: 576)
        var palette: String?
        var languages: [Language] = []

        init(_ data: Data) {
            var byStream: [Int: Int] = [:]                            // the substream: its place in `languages`
            var tag = "", name: String?, stream: Int?, delay = 0.0
            for line in data.split(whereSeparator: { $0 == 0x0A || $0 == 0x0D }) {
                guard let colon = line.firstIndex(of: 0x3A), line.first != 0x23 else { continue }         // "#": a remark
                let key = String(decoding: line[..<colon], as: UTF8.self).trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[(colon + 1)...]
                switch key {
                case "timestamp":
                    // "00:01:02:345, filepos: 00001a800"
                    var scanner = Scanner(value)
                    guard let stream, let time = scanner.time(), scanner.skip(past: 0x3A), let offset = scanner.hexadecimal() else { continue }
                    let place = byStream[stream] ?? languages.count
                    if place == languages.count {
                        byStream[stream] = place
                        languages.append(Language(tag: tag, name: name, stream: stream, entries: []))
                    }
                    languages[place].entries.append(Entry(time: time + delay, offset: offset))
                case "id":
                    // "en, index: 0"
                    let parts = String(decoding: value, as: UTF8.self).split(separator: ",", maxSplits: 1)
                    tag = parts.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                    let number = parts.count > 1 ? parts[1].split(separator: ":").last.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } : 0
                    stream = number.flatMap { (0..<32).contains($0) ? $0 : nil }
                    name = nil
                case "alt":
                    let text = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    name = text.isEmpty ? nil : text
                case "delay":
                    var scanner = Scanner(value)
                    if let time = scanner.time() { delay = time }
                case "size":
                    let sides = String(decoding: value, as: UTF8.self).lowercased().split(separator: "x").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
                    if sides.count == 2, sides.allSatisfy({ (16...8192).contains($0) }) { size = CGSize(width: sides[0], height: sides[1]) }
                case "palette":
                    // Only what a palette is made of goes on to the decoder.
                    let colours = String(decoding: value, as: UTF8.self).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    if colours.count == 16, colours.allSatisfy({ $0.count == 6 && $0.allSatisfy(\.isHexDigit) }) { palette = colours.joined(separator: ", ") }
                default:
                    continue
                }
            }
            for place in languages.indices {
                languages[place].entries = languages[place].entries.enumerated()
                    .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
            }
        }
    }

    /// Reads the numbers of a line.
    private struct Scanner {
        private var rest: Data.SubSequence

        init(_ line: Data.SubSequence) { rest = line }

        mutating func skip(past byte: UInt8) -> Bool {
            guard let place = rest.firstIndex(of: byte) else { return false }
            rest = rest[(place + 1)...]
            return true
        }

        private mutating func skipSpaces() { rest = rest.drop { $0 == 0x20 || $0 == 0x09 } }

        private mutating func number() -> Int? {
            let digits = rest.prefix { (0x30...0x39).contains($0) }
            guard (1...9).contains(digits.count) else { return nil }
            rest = rest[digits.endIndex...]
            return digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        }

        /// "[-]hours:minutes:seconds:milliseconds", in seconds.
        mutating func time() -> Double? {
            skipSpaces()
            var sign = 1.0
            if let first = rest.first, first == 0x2D || first == 0x2B {
                if first == 0x2D { sign = -1 }
                rest = rest.dropFirst()
            }
            var parts: [Int] = []
            while parts.count < 4, let part = number() {
                parts.append(part)
                guard parts.count < 4, let next = rest.first, next == 0x3A || next == 0x2C || next == 0x2E else { break }
                rest = rest.dropFirst()
            }
            guard parts.count == 4 else { return nil }
            return sign * (Double(parts[0] * 3600 + parts[1] * 60 + parts[2]) + Double(parts[3]) / 1000)
        }

        mutating func hexadecimal() -> Int64? {
            skipSpaces()
            let digits = String(decoding: rest.prefix { Character(UnicodeScalar($0)).isHexDigit }, as: UTF8.self)
            guard (1...15).contains(digits.count) else { return nil }
            return Int64(digits, radix: 16)
        }
    }
}

/// Puts the pictures of a `.sub` file together from its packets. Used from one thread at a time.
final class VobSubPackets {
    private let reader: ChunkReader
    var fetched: Int64 { reader.fetched }
    /// The furthest a picture's packets are followed (other languages' packets and padding may lie between them), and the largest picture.
    private static let reach: Int64 = 4 << 20

    init(_ reader: ChunkReader) { self.reader = reader }

    /// The picture at `index` of a language, as the decoder takes it; `nil` when it is damaged or cut off.
    func picture(at index: Int, of language: VobSubFile.Language) throws -> Data? {
        let entry = language.entries[index]
        var limit = min(reader.length, entry.offset.addingReportingOverflow(Self.reach).partialValue)
        // The next picture of the language begins where this one is over.
        if language.entries.indices.contains(index + 1), language.entries[index + 1].offset > entry.offset { limit = min(limit, language.entries[index + 1].offset) }
        var place = entry.offset
        var picture = Data()
        while place < limit {
            // Enough for every header: a pack's, or a packet's with the longest header data it can have.
            let head = try reader.bytes(at: place, count: 300)
            guard head.count >= 6, head[0] == 0, head[1] == 0, head[2] == 1 else { return nil }
            switch head[3] {
            case 0xB9:                                                // the end of the stream
                place += 4
            case 0xBA:                                                // a pack: MPEG-2 (14 bytes and stuffing) or MPEG-1 (12)
                if head[4] & 0xC0 == 0x40 {
                    guard head.count >= 14 else { return nil }
                    place += 14 + Int64(head[13] & 7)
                } else {
                    place += 12
                }
            case 0xBD:
                let end = place + 6 + Int64(head.number(at: 4, bytes: 2))
                if let payload = Self.payload(of: head), payload < head.count, head[payload] == UInt8(0x20 + language.stream) {
                    let start = place + Int64(payload) + 1
                    if end > start { picture += try reader.bytes(at: start, count: Int(end - start)) }
                    if let size = Self.size(of: picture) {
                        guard (4...Int(Self.reach)).contains(size) else { return nil }
                        if picture.count >= size { return picture.count == size ? picture : picture.subdata(in: 0..<size) }
                    }
                }
                place = end
            case 0xBB...0xFF:                                         // a system header, padding, sound, video
                place += 6 + Int64(head.number(at: 4, bytes: 2))
            default:
                return nil
            }
        }
        return nil
    }

    /// Where the data of a packet begins, after its header.
    private static func payload(of head: Data) -> Int? {
        guard head.count > 9 else { return nil }
        if head[6] & 0xC0 == 0x80 { return 9 + Int(head[8]) }         // MPEG-2
        // MPEG-1: stuffing, a buffer size, times.
        var place = 6
        while place < head.count, head[place] == 0xFF { place += 1 }
        if place < head.count, head[place] & 0xC0 == 0x40 { place += 2 }
        guard place < head.count else { return nil }
        switch head[place] & 0xF0 {
        case 0x20: return place + 5
        case 0x30: return place + 10
        default: return head[place] == 0x0F ? place + 1 : nil
        }
    }

    /// The size a picture gives itself in its first bytes: 16 bits, or, when those are 0, the 32 bits after them (HD DVD).
    private static func size(of picture: Data) -> Int? {
        guard picture.count >= 2 else { return nil }
        let short = picture.number(at: 0, bytes: 2)
        if short != 0 { return short }
        return picture.count >= 6 ? picture.number(at: 2, bytes: 4) : nil
    }
}

/// The pictures of one language of an `.idx` and `.sub`, a window of time at a time.
final class VobSubEventSource: OverlayEventSource {
    private let language: VobSubFile.Language
    private let packets: Result<VobSubPackets, any Error>
    /// Bytes read from the `.sub` so far (tests).
    var fetched: Int64 { (try? packets.get())?.fetched ?? 0 }

    init(file: VobSubFile, language: Int, cancellation: CancellationFlag) {
        self.language = file.languages[language]
        packets = Result { VobSubPackets(try ChunkReader(file.pictures, cancellation: cancellation)) }
    }

    /// The pictures that start in `[from, to)`, and the one before them, which may still be on screen. Each lasts as long as it says itself,
    /// or until the next one.
    func events(from: Double, to: Double) throws -> [OverlayEvent] {
        let packets = try packets.get()
        let entries = language.entries
        var low = 0, high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].time < from { low = middle + 1 } else { high = middle }
        }
        var events: [OverlayEvent] = []
        for index in max(low - 1, 0)..<entries.count {
            let entry = entries[index]
            guard entry.time < to, events.count < PictureSubtitles.windowBlocks else { break }
            guard let picture = try packets.picture(at: index, of: language) else { continue }
            let next = entries[(index + 1)...].first { $0.time > entry.time }?.time
            events.append(OverlayEvent(data: picture, start: entry.time, duration: next.map { $0 - entry.time } ?? PictureSubtitles.openEnd))
        }
        return events
    }
}

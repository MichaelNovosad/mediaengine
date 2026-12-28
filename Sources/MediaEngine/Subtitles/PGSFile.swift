import CoreGraphics
import Foundation

/// A Blu-ray subtitle stream in a file of its own (`.sup`).
///
/// The file is a row of segments, each with a header of 13 bytes: the letters "PG", the time it is shown and the time it is decoded
/// (32 bits each, 90 kHz), its type and the length of what follows. Segments make up display sets: a composition (what is where on the
/// screen, possibly nothing), windows, palettes, pictures and an end. A display set shows until the next one. The file has no index, so a
/// place in time is found by halving the file and looking for the next composition there.
struct PGSFile: Sendable, Equatable {
    let source: any ByteSource
    /// The disc's frame; empty until the file was looked at (``opened()``).
    let canvas: CGSize
    /// Two readings of one file are two files.
    private let identity = UUID()

    static func == (one: PGSFile, other: PGSFile) -> Bool { one.identity == other.identity }

    /// Opens the file: its beginning must be a segment, and a picture must follow soon.
    init(source: any ByteSource) throws {
        let segments = PGSSegments(try ChunkReader(source))
        guard try segments.header(at: 0) != nil else {
            throw segments.reader.length == 0 ? MediaError.corrupt(detail: "the subtitle file is empty") : MediaError.unsupported(detail: "not a subtitle file")
        }
        var offset: Int64 = 0
        while offset < Self.openingLimit, let set = try segments.displaySet(from: offset) {
            if set.showsPicture, set.isComplete, set.canvas.width > 0, set.canvas.height > 0 {
                self.source = source
                canvas = set.canvas
                return
            }
            offset = set.next
        }
        throw MediaError.corrupt(detail: "no subtitles found in the file")
    }

    /// A file nothing is read of yet.
    init(unopened source: any ByteSource) {
        self.source = source
        canvas = .zero
    }

    /// The file, looked at if it was not yet.
    func opened() throws -> PGSFile { canvas == .zero ? try PGSFile(source: source) : self }

    /// How far into the file the first picture is looked for.
    private static let openingLimit: Int64 = 4 << 20

    /// Whether data begins like such a file.
    static func isRecognized(_ head: Data) -> Bool {
        head.count >= PGSSegments.headerLength && head.prefix(2).elementsEqual(PGSSegments.magic) && PGSSegments.kinds.contains(head[head.startIndex + 10])
    }
}

/// Walks the segments of a `.sup` file. Used from one thread at a time.
final class PGSSegments {
    static let magic: [UInt8] = [0x50, 0x47]                          // "PG"
    static let headerLength = 13
    private static let palette: UInt8 = 0x14, object: UInt8 = 0x15, composition: UInt8 = 0x16, window: UInt8 = 0x17, end: UInt8 = 0x80
    static let kinds: Set<UInt8> = [palette, object, composition, window, end]
    /// A damaged stretch longer than this ends the reading: the file is not looked through for the next segment to its end.
    private static let damageLimit: Int64 = 4 << 20
    /// The largest display set taken (a full screen in two pictures is far below it).
    private static let setLimit = 16 << 20

    struct Header {
        var kind: UInt8
        var time: Double
        var size: Int
    }

    struct Composition {
        var offset: Int64
        var time: Double
        /// It builds on nothing before it: the decoder can start here.
        var startsAfresh: Bool
        var next: Int64
    }

    struct DisplaySet {
        var offset: Int64
        var time: Double
        var startsAfresh: Bool
        var showsPicture: Bool
        var isComplete: Bool
        var canvas: CGSize
        /// Its segments without their "PG" headers, as Matroska stores them and the decoder takes them.
        var data: Data
        /// Where the next one can begin.
        var next: Int64
    }

    let reader: ChunkReader

    init(_ reader: ChunkReader) { self.reader = reader }

    /// The segment header at `offset`; `nil` when there is none, or when the file ends before the segment does.
    func header(at offset: Int64, isProbe: Bool = false) throws -> Header? {
        let bytes = try reader.bytes(at: offset, count: Self.headerLength, isProbe: isProbe)
        guard bytes.count == Self.headerLength, bytes[0] == Self.magic[0], bytes[1] == Self.magic[1], Self.kinds.contains(bytes[10]) else { return nil }
        let size = bytes.number(at: 11, bytes: 2)
        guard offset + Int64(Self.headerLength + size) <= reader.length else { return nil }
        return Header(kind: bytes[10], time: Double(bytes.number(at: 2, bytes: 4)) / 90_000, size: size)
    }

    /// The first segment at or after `offset`, which may lie in the middle of one, or in a damaged stretch. The letters "PG" can come up in a
    /// picture too: a segment found by them counts only when another one (or the end of the file) follows it.
    func segment(atOrAfter offset: Int64, isProbe: Bool = false) throws -> (offset: Int64, header: Header)? {
        if offset == 0, let first = try header(at: 0, isProbe: isProbe) { return (0, first) }
        var place = offset
        let limit = min(reader.length, offset.addingReportingOverflow(Self.damageLimit).partialValue)
        while place < limit {
            let stretch = try reader.bytes(at: place, count: ChunkReader.probe, isProbe: isProbe)
            guard stretch.count >= Self.magic.count else { return nil }
            var searched = stretch.startIndex
            while let found = stretch.range(of: Data(Self.magic), in: searched..<stretch.endIndex) {
                let candidate = place + Int64(found.lowerBound)
                if let header = try header(at: candidate, isProbe: isProbe) {
                    let next = candidate + Int64(Self.headerLength + header.size)
                    if next == reader.length { return (candidate, header) }
                    if try self.header(at: next, isProbe: isProbe) != nil { return (candidate, header) }
                }
                searched = found.lowerBound + 1
            }
            place += Int64(stretch.count - 1)                          // a "P" at the very end may begin the next one
        }
        return nil
    }

    /// The segment that should begin at `offset`, or, when the file is damaged there, the next one that can be found.
    private func following(_ offset: Int64, isProbe: Bool = false) throws -> (offset: Int64, header: Header)? {
        if let header = try header(at: offset, isProbe: isProbe) { return (offset, header) }
        return offset < reader.length ? try segment(atOrAfter: offset, isProbe: isProbe) : nil
    }

    /// The first composition at or after `offset` that begins before `limit`.
    func composition(atOrAfter offset: Int64, before limit: Int64, isProbe: Bool = false) throws -> Composition? {
        var found = try segment(atOrAfter: offset, isProbe: isProbe)
        while let (place, header) = found, place < limit {
            let next = place + Int64(Self.headerLength + header.size)
            if header.kind == Self.composition {
                let body = try reader.bytes(at: place + Int64(Self.headerLength), count: min(header.size, 11), isProbe: isProbe)
                return Composition(offset: place, time: header.time, startsAfresh: body.count > 7 && body[7] & 0xC0 != 0, next: next)
            }
            found = try following(next, isProbe: isProbe)
        }
        return nil
    }

    /// The first display set at or after `offset`. One without its end segment ends where the next one begins, or with the file.
    func displaySet(from offset: Int64) throws -> DisplaySet? {
        guard let first = try composition(atOrAfter: offset, before: .max) else { return nil }
        let body = try reader.bytes(at: first.offset + Int64(Self.headerLength), count: Int(first.next - first.offset) - Self.headerLength)
        var set = DisplaySet(offset: first.offset, time: first.time, startsAfresh: first.startsAfresh, showsPicture: body.count > 10 && body[10] > 0,
                             isComplete: false, canvas: body.count >= 4 ? CGSize(width: body.number(at: 0, bytes: 2), height: body.number(at: 2, bytes: 2)) : .zero,
                             data: Data([Self.composition, UInt8(body.count >> 8 & 0xFF), UInt8(body.count & 0xFF)]) + body, next: first.next)
        while let (place, header) = try following(set.next), header.kind != Self.composition {
            set.next = place + Int64(Self.headerLength + header.size)
            if set.data.count <= Self.setLimit {
                set.data += try reader.bytes(at: place + 10, count: 3 + header.size)
            }
            if header.kind == Self.end {
                set.isComplete = set.data.count <= Self.setLimit
                break
            }
        }
        return set
    }

    /// Where to begin reading so that everything shown from `time` on is drawn: the last display set at or before it that builds on
    /// nothing before it. The beginning of the file when there is none.
    func start(for time: Double) throws -> Int64 {
        guard time > 0 else { return 0 }
        var low: Int64 = 0, high = reader.length
        while high - low > Self.nearby {
            let middle = low + (high - low) / 2
            if let found = try composition(atOrAfter: middle, before: high, isProbe: true), found.time <= time {
                low = found.offset
            } else {
                high = middle
            }
        }
        // From there on, one after another; further back while only sets are found that build on earlier ones.
        var from = low, step = Self.nearby
        while true {
            var place = from
            var start: Int64?
            while let found = try composition(atOrAfter: place, before: .max, isProbe: true), found.time <= time {
                if found.startsAfresh { start = found.offset }
                place = found.next
            }
            if let start { return start }
            guard from > 0, step <= Self.furthest else { return from }
            from = max(0, low - step)
            step *= 4
        }
    }

    private static let nearby: Int64 = 128 * 1024
    /// How far back a display set that builds on nothing is looked for. A disc has one with nearly every line.
    static let furthest: Int64 = 4 << 20
}

/// The display sets of a `.sup` file, a window of time at a time.
final class PGSEventSource: OverlayEventSource {
    private let segments: Result<PGSSegments, any Error>
    /// The end of the window read last, and where to begin so that the next one is drawn right.
    private var stopped: (time: Double, offset: Int64)?
    /// Bytes read from the file so far (tests).
    var fetched: Int64 { (try? segments.get())?.reader.fetched ?? 0 }

    init(file: PGSFile, cancellation: CancellationFlag) {
        segments = Result { PGSSegments(try ChunkReader(file.source, cancellation: cancellation)) }
    }

    /// The display sets that start in `[from, to)`, and before them those the first ones build on, and the one on screen at `from`. Each
    /// lasts until the next one starts.
    func events(from: Double, to: Double) throws -> [OverlayEvent] {
        let segments = try segments.get()
        let start = if let stopped, abs(stopped.time - from) < 0.01 { stopped.offset } else { try segments.start(for: from) }
        var events: [OverlayEvent] = []
        var place = start, afresh = start
        /// The set read last is a picture: nothing has said when it goes.
        var isOpen = false
        var bytes = 0
        while events.count < PictureSubtitles.windowBlocks, bytes < PictureSubtitles.windowBytes, let set = try segments.displaySet(from: place) {
            if isOpen { events[events.count - 1].duration = max(set.time - events[events.count - 1].start, 0) }
            isOpen = false
            guard set.time < to else {
                stopped = (to, max(afresh, set.offset - PGSSegments.furthest))
                return events
            }
            if set.startsAfresh { afresh = set.offset }
            // A set cut off by the end of the file, or damaged: the decoder draws only whole ones.
            if set.isComplete {
                events.append(OverlayEvent(data: set.data, start: set.time, duration: 0, followsOn: !events.isEmpty))
                isOpen = set.showsPicture
                bytes += set.data.count
            }
            place = set.next
        }
        if isOpen { events[events.count - 1].duration = PictureSubtitles.openEnd }
        stopped = (to, max(afresh, place - PGSSegments.furthest))
        return events
    }
}

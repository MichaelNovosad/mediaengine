import CoreGraphics
import Foundation
import Synchronization
@testable import MediaEngine

/// One made-up picture subtitle: a box of one colour. The place tells which one is on screen.
struct BoxCue {
    var start: Double
    var end: Double
    var x: Int
    var y: Int
    var width = 80
    var height = 20
}

/// Makes Blu-ray subtitle files (`.sup`).
enum SUPMaker {
    static func segment(_ kind: UInt8, at time: Double, _ payload: [UInt8]) -> Data {
        let pts = UInt32((time * 90_000).rounded())
        var data = Data([0x50, 0x47])
        for shift in [24, 16, 8, 0] as [UInt32] { data.append(UInt8(pts >> shift & 0xFF)) }
        data += [0, 0, 0, 0, kind, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
        return data + payload
    }

    static func pair(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }

    /// A composition. `state`: 0x80 begins an epoch, 0 builds on what came before. `boxes`: (object, x, y).
    static func composition(at time: Double, frame: (Int, Int), number: Int, state: UInt8, boxes: [(object: Int, x: Int, y: Int)]) -> Data {
        var body = pair(frame.0) + pair(frame.1) + [0x10] + pair(number) + [state, 0, 0, UInt8(boxes.count)]
        for box in boxes { body += pair(box.object) + [0, 0] + pair(box.x) + pair(box.y) }
        return segment(0x16, at: time, body)
    }

    static func window(at time: Double, _ cue: BoxCue) -> Data {
        segment(0x17, at: time, [1, 0] + pair(cue.x) + pair(cue.y) + pair(cue.width) + pair(cue.height))
    }

    /// Colour 1 is red.
    static func palette(at time: Double) -> Data { segment(0x14, at: time, [0, 0, 1, 63, 240, 102, 255]) }

    /// A box of colour 1. `noise`: that many more bytes in the picture's data, each a pixel coded by itself, below the box.
    static func object(_ number: Int, at time: Double, width: Int, height: Int, noiseRows: Int = 0) -> Data {
        var rows: [UInt8] = []
        for _ in 0..<height { rows += [0, 0xC0 | UInt8(width >> 8), UInt8(width & 0xFF), 1, 0, 0] }
        for _ in 0..<noiseRows { rows += [UInt8](repeating: 1, count: width) + [0, 0] }
        let size = rows.count + 4
        return segment(0x15, at: time, pair(number) + [0, 0xC0, UInt8(size >> 16 & 0xFF)] + pair(size & 0xFFFF) + pair(width) + pair(height + noiseRows) + rows)
    }

    static func end(at time: Double) -> Data { segment(0x80, at: time, []) }

    static func show(_ cue: BoxCue, frame: (Int, Int), number: Int, noiseRows: Int = 0) -> Data {
        composition(at: cue.start, frame: frame, number: number, state: 0x80, boxes: [(0, cue.x, cue.y)]) + window(at: cue.start, cue)
            + palette(at: cue.start) + object(0, at: cue.start, width: cue.width, height: cue.height, noiseRows: noiseRows) + end(at: cue.start)
    }

    static func clear(_ cue: BoxCue, frame: (Int, Int), number: Int) -> Data {
        composition(at: cue.end, frame: frame, number: number, state: 0, boxes: []) + window(at: cue.end, cue) + end(at: cue.end)
    }

    static func file(_ cues: [BoxCue], frame: (Int, Int) = (640, 360)) -> Data {
        cues.enumerated().reduce(into: Data()) { $0 += show($1.element, frame: frame, number: $1.offset * 2) + clear($1.element, frame: frame, number: $1.offset * 2 + 1) }
    }
}

/// Makes a DVD's subtitle files (`.idx` and `.sub`).
enum VobSubMaker {
    struct Language {
        var tag: String
        var cues: [BoxCue]
        /// Lines before its times ("alt: ...", "delay: ...").
        var lines: [String] = []
    }

    /// One field of a box of colour 1, `rows` rows.
    private static func field(rows: Int, width: Int) -> [UInt8] {
        // A run of up to 255 pixels takes 16 bits: 0000 00nn nnnn nncc.
        (0..<rows).flatMap { _ in [UInt8(width >> 6), UInt8((width & 0x3F) << 2 | 1)] }
    }

    static func picture(_ cue: BoxCue, saysItsEnd: Bool = true) -> [UInt8] {
        let top = field(rows: (cue.height + 1) / 2, width: cue.width), bottom = field(rows: cue.height / 2, width: cue.width)
        let control = 4 + top.count + bottom.count
        let (x1, x2, y1, y2) = (cue.x, cue.x + cue.width - 1, cue.y, cue.y + cue.height - 1)
        var commands: [UInt8] = [0x01, 0x03, 0x32, 0x10, 0x04, 0xFF, 0xF0, 0x05]
        commands += [UInt8(x1 >> 4), UInt8((x1 & 0xF) << 4 | x2 >> 8), UInt8(x2 & 0xFF), UInt8(y1 >> 4), UInt8((y1 & 0xF) << 4 | y2 >> 8), UInt8(y2 & 0xFF)]
        commands += [0x06] + SUPMaker.pair(4) + SUPMaker.pair(4 + top.count) + [0xFF]
        let second = control + 4 + commands.count
        var body = top + bottom + SUPMaker.pair(0) + SUPMaker.pair(saysItsEnd ? second : control) + commands
        if saysItsEnd { body += SUPMaker.pair(Int(((cue.end - cue.start) * 90_000 / 1024).rounded())) + SUPMaker.pair(second) + [0x02, 0xFF] }
        return SUPMaker.pair(body.count + 4) + SUPMaker.pair(control) + body
    }

    static func pack(stuffing: Int = 0) -> [UInt8] {
        [0, 0, 1, 0xBA, 0x44, 0, 4, 0, 4, 1, 1, 0x89, 0xC3, 0xF8 | UInt8(stuffing)] + [UInt8](repeating: 0xFF, count: stuffing)
    }

    static func packet(stream: Int, _ data: ArraySlice<UInt8>, isFirst: Bool) -> [UInt8] {
        let header: [UInt8] = isFirst ? [0x81, 0x80, 5, 0x21, 0, 1, 0, 1] : [0x81, 0, 0]
        let inner = header + [UInt8(0x20 + stream)] + data
        return [0, 0, 1, 0xBD] + SUPMaker.pair(inner.count) + inner
    }

    static func padding(_ count: Int) -> [UInt8] { [0, 0, 1, 0xBE] + SUPMaker.pair(count) + [UInt8](repeating: 0xFF, count: count) }

    static func stamp(_ time: Double) -> String {
        let ms = Int((time * 1000).rounded())
        return String(format: "%02d:%02d:%02d:%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    /// `pieces`: into how many packets each picture is cut, with padding and a packet of another language between them.
    static func files(_ languages: [Language], frame: (Int, Int) = (640, 360), pieces: Int = 1, saysItsEnd: Bool = true) -> (idx: Data, sub: Data) {
        var sub: [UInt8] = []
        var idx = "# VobSub index file, v7 (do not modify this line!)\nsize: \(frame.0)x\(frame.1)\norg: 0, 0\n"
            + "palette: 000000, ff0000, ffffff, 808080" + String(repeating: ", 000000", count: 12) + "\n# forced subs: OFF\nlangidx: 0\n"
        for (number, language) in languages.enumerated() {
            idx += "\n# language \(number)\nid: \(language.tag), index: \(number)\n" + language.lines.map { $0 + "\n" }.joined()
            for cue in language.cues {
                idx += "timestamp: \(stamp(cue.start)), filepos: \(String(format: "%09x", sub.count))\n"
                let data = picture(cue, saysItsEnd: saysItsEnd), size = (data.count + pieces - 1) / pieces
                for piece in 0..<pieces {
                    sub += pack(stuffing: piece % 8)
                    sub += packet(stream: number, data[(piece * size)..<min((piece + 1) * size, data.count)], isFirst: piece == 0)
                    if pieces > 1 {
                        sub += packet(stream: (number + 1) % 32, [0xAB, 0xCD, 0xEF][...], isFirst: false) + padding(40)
                    }
                }
            }
        }
        return (Data(idx.utf8), Data(sub))
    }
}

/// A `.sup` of any length, made as it is read: one line every `spacing` seconds, each a set of the same size, at a place that goes with its
/// number. It counts what is read.
final class LongSUP: ByteSource {
    static let spacing = 4.0
    let count: Int
    private let template: Data
    /// Where in a line's bytes the times are, and the place of the picture.
    private let shown: [Int], cleared: [Int], place: Int
    private let state = Mutex((bytes: 0, reads: 0))
    var bytesRead: Int { state.withLock { $0.bytes } }
    var reads: Int { state.withLock { $0.reads } }
    var length: Int64? { Int64(count) * Int64(template.count) }

    init(lines: Int, noiseRows: Int) {
        count = lines
        let cue = BoxCue(start: 0, end: 0, x: 0, y: 200, width: 300)
        let show = SUPMaker.show(cue, frame: (640, 360), number: 0, noiseRows: noiseRows), clear = SUPMaker.clear(cue, frame: (640, 360), number: 1)
        template = show + clear
        func headers(in data: Data) -> [Int] {
            var places: [Int] = [], offset = 0
            while offset + 13 <= data.count {
                places.append(offset)
                offset += 13 + Int(data[offset + 11]) << 8 + Int(data[offset + 12])
            }
            return places
        }
        shown = headers(in: show)
        cleared = headers(in: clear).map { $0 + show.count }
        place = 13 + 11 + 4
    }

    static func start(of line: Int) -> Double { Double(line) * spacing + 1 }
    static func x(of line: Int) -> Int { line % 340 }

    private func bytes(of line: Int) -> Data {
        var data = template
        func put(_ time: Double, at headers: [Int]) {
            let pts = UInt32((time * 90_000).rounded())
            for header in headers { for index in 0..<4 { data[header + 2 + index] = UInt8(pts >> UInt32(24 - index * 8) & 0xFF) } }
        }
        put(Self.start(of: line), at: shown)
        put(Self.start(of: line) + 2, at: cleared)
        data[place] = UInt8(Self.x(of: line) >> 8)
        data[place + 1] = UInt8(Self.x(of: line) & 0xFF)
        return data
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let size = Int64(template.count), total = Int64(count) * size
        guard let base = buffer.baseAddress, offset < total else { return 0 }
        let wanted = Int(min(Int64(buffer.count), total - offset))
        var filled = 0
        while filled < wanted {
            let at = offset + Int64(filled), line = bytes(of: Int(at / size)), within = Int(at % size)
            let part = min(line.count - within, wanted - filled)
            line.copyBytes(to: (base + filled).assumingMemoryBound(to: UInt8.self), from: within..<(within + part))
            filled += part
        }
        state.withLock { $0.bytes += wanted; $0.reads += 1 }
        return wanted
    }
}

/// Data that counts how often it is read.
final class ReadCounter: ByteSource {
    private let data: DataByteSource
    private let count = Mutex(0)
    var reads: Int { count.withLock { $0 } }
    var length: Int64? { data.length }

    init(_ data: Data) { self.data = DataByteSource(data) }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        count.withLock { $0 += 1 }
        return try data.read(at: offset, into: buffer)
    }
}

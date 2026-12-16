import Foundation
import Synchronization

/// A disc title read as one file from several parts, and what its readers ask about it: which part a byte belongs to, where a part goes on
/// the title's timeline, and where a jump can start. A DVD's parts are cells (``DVDTitleLayout``), a Blu-ray's play items
/// (``BlurayTitleLayout``).
protocol DiscTitleLayout: Sendable {
    var chapters: [TimeInterval] { get }
    func cellIndex(containingLogical position: Int64) -> Int?
    func seekPoint(atOrBefore seconds: TimeInterval, read: (Int64, Int) -> Data?) -> (time: TimeInterval, logical: Int64)
    func titleSeekPoints(read: (Int64, Int) -> Data?) -> [(time: TimeInterval, logical: Int64)]
    func placement(cell index: Int, fallback: Int64, read: (Int64, Int) -> Data?) -> DVDTitleLayout.Placement
    /// Whether a packet shown at `ticks` (the part's own clock, unwrapped) is played: a part can be a stretch of its file.
    func plays(_ ticks: Int64, cell index: Int) -> Bool
    func titleTime(ofDiscTime time: TimeInterval, read: (Int64, Int) -> Data?) -> TimeInterval
    func titleDuration(read: (Int64, Int) -> Data?) -> TimeInterval
}

protocol DiscTitleSource: ByteSource {
    var titleLayout: any DiscTitleLayout { get }
}

extension DVDTitleLayout: DiscTitleLayout {
    func plays(_ ticks: Int64, cell index: Int) -> Bool { true }
}

extension DVDTitleByteSource: DiscTitleSource {
    var titleLayout: any DiscTitleLayout { layout }
}

/// A Blu-ray playlist of several stream files read as one file, on one timeline from 0 with the playlist's length and chapters. Every stream
/// file has a clock of its own; the playlist says where each part starts and ends on it, and the clip information files where its
/// keyframes are.
public final class BlurayTitleByteSource: ByteSource, DiscTitleSource {
    /// The playlist this source plays.
    public let playlist: BlurayPlaylist
    let layout: BlurayTitleLayout
    var titleLayout: any DiscTitleLayout { layout }
    private let files: [any ByteSource]
    private let lastFile = Mutex(0)

    /// `clips`: for each play item its stream file, which must know its length, and its keyframes
    /// (``DiscInfo/entryPoints(blurayClipInfo:)``). Throws when a file or its keyframes are missing.
    public init(playlist: BlurayPlaylist, clips: [(file: any ByteSource, entryPoints: [DiscInfo.EntryPoint])]) throws {
        guard clips.count == playlist.items.count, !clips.isEmpty,
              let layout = BlurayTitleLayout(playlist: playlist, clips: clips.map { ($0.file.length ?? 0, $0.entryPoints) }) else {
            throw MediaError.unreadable(detail: "the Blu-ray's stream files do not hold the playlist")
        }
        self.playlist = playlist
        self.layout = layout
        files = clips.map(\.file)
    }

    public var length: Int64? { layout.length }

    public func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int { try read(at: offset, into: buffer, sparse: false) }

    public func readSparse(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int { try read(at: offset, into: buffer, sparse: true) }

    public var throughput: Double? { files[lastFile.withLock { $0 }].throughput }
    public func cancelPendingReads() { files.forEach { $0.cancelPendingReads() } }
    public func close() { files.forEach { $0.close() } }
    public func notePlaying() { files[lastFile.withLock { $0 }].notePlaying() }

    private func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer, sparse: Bool) throws -> Int {
        var done = 0, position = offset
        while done < buffer.count, let index = layout.cellIndex(containingLogical: position) {
            let part = layout.parts[index], within = position - part.logicalStart
            let wanted = Int(min(Int64(buffer.count - done), part.byteLength - within))
            let slice = UnsafeMutableRawBufferPointer(rebasing: buffer[done..<(done + wanted)])
            lastFile.withLock { $0 = index }
            let got = sparse ? try files[index].readSparse(at: part.fileStart + within, into: slice) : try files[index].read(at: part.fileStart + within, into: slice)
            done += got
            position += Int64(got)
            if got < wanted { break }
        }
        return done
    }
}

/// Where the parts of a Blu-ray playlist lie in the title's own byte stream (one after another) and on its timeline.
final class BlurayTitleLayout: DiscTitleLayout {
    struct Part: Sendable {
        let logicalStart: Int64
        let byteLength: Int64
        let fileStart: Int64                // in its stream file
        let start: TimeInterval             // on the title's timeline
        let first: Int64                    // the part's start and end on its file's clock
        let end: Int64
    }

    let parts: [Part]
    let length: Int64
    let chapters: [TimeInterval]
    private let duration: TimeInterval
    private let points: [(time: TimeInterval, logical: Int64)]

    /// A clip file rounds a keyframe's time down to this many ticks (5.7 ms).
    private static let rounding: Int64 = 512
    private static let packet: Int64 = 192
    private static let ticks = Double(DVDTitleLayout.ticksPerSecond)

    init?(playlist: BlurayPlaylist, clips: [(length: Int64, entryPoints: [DiscInfo.EntryPoint])]) {
        var parts: [Part] = [], points: [(time: TimeInterval, logical: Int64)] = []
        var logical: Int64 = 0, start: TimeInterval = 0
        for (item, clip) in zip(playlist.items, clips) {
            let whole = clip.length / Self.packet * Self.packet
            let keyframes = clip.entryPoints.filter { $0.pid == clip.entryPoints.first?.pid && $0.offset < whole }
                .map { (time: DVDTitleLayout.unwrap($0.time, near: item.start), offset: $0.offset) }.sorted { $0.offset < $1.offset }
            guard whole > 0, let earliest = keyframes.first else { return nil }
            // From the keyframe the part starts with (the file's very start for its first one: the stream's tables come before it) to
            // the first keyframe past its end.
            let from = keyframes.last { $0.time <= item.start } ?? earliest
            let fileStart = from.offset == earliest.offset ? 0 : from.offset
            let fileEnd = keyframes.first { $0.time >= item.end }?.offset ?? whole
            guard fileEnd > fileStart else { return nil }
            parts.append(Part(logicalStart: logical, byteLength: fileEnd - fileStart, fileStart: fileStart, start: start, first: item.start, end: item.end))
            points.append((start, logical))
            for keyframe in keyframes where keyframe.offset > from.offset && keyframe.time > item.start && keyframe.time < item.end - Self.rounding {
                points.append((start + Double(keyframe.time - item.start) / Self.ticks, logical + keyframe.offset - fileStart))
            }
            logical += fileEnd - fileStart
            start += item.duration
        }
        guard !parts.isEmpty else { return nil }
        self.parts = parts
        self.points = points
        length = logical
        duration = start
        chapters = playlist.chapters
    }

    func cellIndex(containingLogical position: Int64) -> Int? {
        guard position >= 0, position < length else { return nil }
        return parts.lastIndex { $0.logicalStart <= position }
    }

    func seekPoint(atOrBefore seconds: TimeInterval, read: (Int64, Int) -> Data?) -> (time: TimeInterval, logical: Int64) {
        points.last { $0.time <= seconds } ?? points[0]
    }

    func titleSeekPoints(read: (Int64, Int) -> Data?) -> [(time: TimeInterval, logical: Int64)] { points }

    func placement(cell index: Int, fallback: Int64, read: (Int64, Int) -> Data?) -> DVDTitleLayout.Placement {
        let part = parts[index]
        return DVDTitleLayout.Placement(anchor: part.first, offset: Int64((part.start * Self.ticks).rounded()) - part.first)
    }

    /// A millisecond of room: the playlist counts in 45 kHz.
    func plays(_ ticks: Int64, cell index: Int) -> Bool { ticks >= parts[index].first - 90 && ticks < parts[index].end - 90 }

    func titleTime(ofDiscTime time: TimeInterval, read: (Int64, Int) -> Data?) -> TimeInterval { time }
    func titleDuration(read: (Int64, Int) -> Data?) -> TimeInterval { duration }
}

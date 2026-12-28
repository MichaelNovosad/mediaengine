import CoreGraphics
internal import FFmpegLGPL
import Foundation

/// The pictures of one track of a subtitle file: a Blu-ray `.sup`, or one language of a DVD's `.idx` and `.sub`.
///
/// Opening such a file reads its beginning (and the whole `.idx`, which is a short text). The pictures themselves are read a window of
/// time at a time while the film plays, by each renderer for itself (``SubtitleRenderer``), so that a file of 60 MB is never in memory.
struct PictureSubtitles: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case pgs(PGSFile)
        /// The language's place in ``VobSubFile/languages``.
        case vobSub(VobSubFile, language: Int)
    }

    let kind: Kind
    /// The file, its pictures looked at if they were not yet: one that is damaged or gone fails here.
    func opened() throws -> PictureSubtitles {
        switch kind {
        case .pgs(let file): PictureSubtitles(kind: .pgs(try file.opened()))
        case .vobSub(let file, let language): PictureSubtitles(kind: .vobSub(try file.opened(), language: language))
        }
    }

    /// The frame the pictures were made for.
    var canvas: CGSize {
        switch kind {
        case .pgs(let file): file.canvas
        case .vobSub(let file, _): file.canvas
        }
    }

    /// Reads the track's blocks. One for each renderer: it remembers where it stopped.
    func makeEventSource(cancellation: CancellationFlag) -> any OverlayEventSource {
        switch kind {
        case .pgs(let file): PGSEventSource(file: file, cancellation: cancellation)
        case .vobSub(let file, let language): VobSubEventSource(file: file, language: language, cancellation: cancellation)
        }
    }

    /// The decoder for the track's blocks; `nil` when this build has none.
    func makeBackend() -> BitmapBackend? {
        switch kind {
        case .pgs: BitmapBackend(codec: AV_CODEC_ID_HDMV_PGS_SUBTITLE, setup: Data(), canvas: canvas)
        case .vobSub(let file, _): BitmapBackend(codec: AV_CODEC_ID_DVD_SUBTITLE, setup: file.decoderSetup, canvas: canvas)
        }
    }

    private var sources: [any ByteSource] {
        switch kind {
        case .pgs(let file): [file.source]
        case .vobSub(let file, _): [file.pictures]
        }
    }

    /// The pictures come from a server rather than from this device.
    var isOverNetwork: Bool { sources.contains { !($0 is FileByteSource || $0 is DataByteSource) } }

    func close() { sources.forEach { $0.close() } }

    /// How long the last picture of a file stays when nothing says when it goes: a file that was cut off lost what ended it.
    static let openEnd = 10.0
    /// The most blocks, and bytes of them, one window takes: a damaged file can give everything in it the same time.
    static let windowBlocks = 2000, windowBytes = 64 << 20
}

/// Reads a ``ByteSource`` at absolute offsets, a chunk at a time. Used from one thread at a time.
final class ChunkReader {
    /// What one read of the source brings: when reading on, and when looking for a place in the file.
    static let chunk = 256 * 1024
    static let probe = 32 * 1024

    let length: Int64
    private let source: any ByteSource
    private let cancellation: CancellationFlag?
    private var held = Data()
    private var heldAt: Int64 = 0
    /// Bytes asked of the source so far (tests).
    private(set) var fetched: Int64 = 0

    init(_ source: any ByteSource, cancellation: CancellationFlag? = nil) throws {
        guard let length = source.length else { throw MediaError.unsupported(detail: "the length of the subtitle file is not known") }
        self.source = source
        self.length = length
        self.cancellation = cancellation
    }

    /// `count` bytes at `offset`; fewer only where the file ends. The result's indices start at 0. `isProbe`: a place far from the last
    /// one, of which little is needed.
    func bytes(at offset: Int64, count: Int, isProbe: Bool = false) throws -> Data {
        guard offset >= 0, offset < length, count > 0 else { return Data() }
        let wanted = Int(min(Int64(count), length - offset))
        if offset < heldAt || offset + Int64(wanted) > heldAt + Int64(held.count) {
            let size = Int(min(Int64(max(wanted, isProbe ? Self.probe : Self.chunk)), length - offset))
            held = try fetch(at: offset, count: size, isProbe: isProbe)
            heldAt = offset
        }
        let start = Int(offset - heldAt)
        return held.subdata(in: start..<min(start + wanted, held.count))
    }

    private func fetch(at offset: Int64, count: Int, isProbe: Bool) throws -> Data {
        var data = Data(count: count)
        var filled = 0
        while filled < count {
            if cancellation?.isCancelled == true { throw MediaError.cancelled }
            let read: Int
            do {
                read = try data.withUnsafeMutableBytes { raw in
                    let rest = UnsafeMutableRawBufferPointer(rebasing: raw[filled...])
                    return try isProbe ? source.readSparse(at: offset + Int64(filled), into: rest) : source.read(at: offset + Int64(filled), into: rest)
                }
            } catch let error as MediaError {
                throw error
            } catch {
                throw MediaError.unreadable(detail: "the subtitle file could not be read")
            }
            guard read > 0 else { break }                              // shorter than it said
            filled += min(read, count - filled)
        }
        fetched += Int64(filled)
        return filled == count ? data : data.subdata(in: 0..<filled)
    }
}

extension Data {
    /// Big-endian numbers at a place counted from the first byte; the caller has checked the length.
    func number(at place: Int, bytes: Int) -> Int {
        self[(startIndex + place)..<(startIndex + place + bytes)].reduce(0) { $0 << 8 | Int($1) }
    }
}

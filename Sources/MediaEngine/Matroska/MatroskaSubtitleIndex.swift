import Compression
import Foundation

/// The lines of one subtitle track of a Matroska file, fetched through the file's own index (Cues): mkvmerge and FFmpeg list every subtitle
/// block there with its place, so a film's lines cost a few hundred bytes each instead of a read of the whole film, which over a network
/// is what makes searching them possible at all.
enum MatroskaSubtitleIndex {
    struct Block: Equatable {
        /// Seconds on the file's own timeline.
        var start: Double
        var duration: Double
        var data: Data
    }

    private enum ID {
        static let info: UInt32 = 0x1549A966, scale: UInt32 = 0x2AD7B1
        static let tracks: UInt32 = 0x1654AE6B, entry: UInt32 = 0xAE, number: UInt32 = 0xD7, type: UInt32 = 0x83
        static let encodings: UInt32 = 0x6D80, encoding: UInt32 = 0x6240, compression: UInt32 = 0x5034, algorithm: UInt32 = 0x4254, settings: UInt32 = 0x4255
        static let encryption: UInt32 = 0x5035
        static let cues: UInt32 = 0x1C53BB6B, point: UInt32 = 0xBB, time: UInt32 = 0xB3, positions: UInt32 = 0xB7, track: UInt32 = 0xF7
        static let cluster: UInt32 = 0xF1, relative: UInt32 = 0xF0, duration: UInt32 = 0xB2
        static let clusterElement: UInt32 = 0x1F43B675, group: UInt32 = 0xA0, block: UInt32 = 0xA1, blockDuration: UInt32 = 0x9B, simple: UInt32 = 0xA3
    }

    private enum Packing { case none, zlib, header(Data) }
    private struct Place { var time: UInt64, duration: UInt64?, cluster: Int64, relative: Int64 }

    /// An index of a long film is a few hundred kilobytes; a damaged file can claim any size.
    private static let largestIndex: Int64 = 48 << 20
    /// Read for one line at first: nearly every line fits.
    private static let usual = 1024

    /// Every block of the track, in the order of the film; `nil` when the file has no index of it that can be used (then only reading the
    /// file through finds its lines). `stream` is FFmpeg's number, the place of the track among the file's tracks.
    static func blocks(of source: any ByteSource, stream: Int, cancellation: CancellationFlag, progress: (@Sendable (Double) -> Void)? = nil) throws -> [Block]? {
        let reader = EBMLReader(source: source)
        guard let (dataStart, positions) = MatroskaChapters.layout(of: reader), let cuesAt = positions[ID.cues],
              let (number, packing) = track(stream, reader, at: positions[ID.tracks]),
              let index = element(reader, at: cuesAt), index.id == ID.cues else { return nil }
        let scale = Double(uint(ID.scale, reader, in: positions[ID.info]) ?? 1_000_000) / 1_000_000_000
        let places = places(in: index.data, track: number)
        guard !places.isEmpty else { return nil }

        var headers: [Int64: Int64] = [:]                                // a cluster's header length, read once
        var blocks: [Block] = []
        var reported = 0.0
        for (count, place) in places.enumerated() {
            if cancellation.isCancelled { throw MediaError.cancelled }
            let cluster = dataStart + place.cluster
            if headers[cluster] == nil {
                guard let head = try sparse(source, at: cluster, count: 12), let header = EBMLReader(source: DataByteSource(head)).header(at: 0),
                      header.id == ID.clusterElement else { return nil }
                headers[cluster] = Int64(header.headerLength)
            }
            // The index does not fit the file (a copy that was cut or changed): do not trust the rest of it either.
            guard let found = try block(source, at: cluster + (headers[cluster] ?? 0) + place.relative, track: number) else { return nil }
            if let data = unpacked(found.data, packing) {
                let ticks = found.duration ?? place.duration
                blocks.append(Block(start: Double(place.time) * scale, duration: ticks.map { Double($0) * scale } ?? 0, data: data))
            }
            let done = Double(count + 1) / Double(places.count)
            if done - reported >= 0.01 { reported = done; progress?(done) }
        }
        return blocks
    }

    // MARK: The header

    /// The number of the track that is FFmpeg's stream `stream`, when it is a subtitle track, and how its blocks are packed.
    private static func track(_ stream: Int, _ reader: EBMLReader, at offset: Int64?) -> (number: UInt64, packing: Packing)? {
        guard let offset, let header = reader.header(at: offset), header.id == ID.tracks, let size = header.size else { return nil }
        // FFmpeg makes a stream of every track that is video (1), sound (2), subtitles (0x11) or metadata (0x21), in the file's order.
        var index = -1
        for entry in reader.children(from: offset + Int64(header.headerLength), size: size) where entry.header.id == ID.entry {
            var number: UInt64?, type: UInt64?, packing: Packing? = Packing.none
            for field in reader.children(from: entry.offset + Int64(entry.header.headerLength), size: entry.header.size) {
                let at = field.offset + Int64(field.header.headerLength), length = Int(field.header.size ?? 0)
                switch field.header.id {
                case ID.number: number = reader.uint(at: at, size: length)
                case ID.type: type = reader.uint(at: at, size: length)
                case ID.encodings: packing = self.packing(reader, at: at, size: field.header.size)
                default: break
                }
            }
            guard let type, [1, 2, 0x11, 0x21].contains(type) else { continue }
            index += 1
            if index == stream { return type == 0x11 ? number.flatMap { number in packing.map { (number, $0) } } : nil }
        }
        return nil
    }

    /// How the blocks are packed; `nil` when they are encrypted or packed in a way that is not read here.
    private static func packing(_ reader: EBMLReader, at offset: Int64, size: Int64?) -> Packing? {
        let encodings = reader.children(from: offset, size: size).filter { $0.header.id == ID.encoding }
        guard let encoding = encodings.first else { return Packing.none }
        guard encodings.count == 1 else { return nil }
        let parts = reader.children(from: encoding.offset + Int64(encoding.header.headerLength), size: encoding.header.size)
        guard !parts.contains(where: { $0.header.id == ID.encryption }), let compression = parts.first(where: { $0.header.id == ID.compression }) else { return nil }
        var algorithm: UInt64 = 0, settings = Data()
        for field in reader.children(from: compression.offset + Int64(compression.header.headerLength), size: compression.header.size) {
            let at = field.offset + Int64(field.header.headerLength), length = Int(field.header.size ?? 0)
            if field.header.id == ID.algorithm { algorithm = reader.uint(at: at, size: length) ?? 0 }
            if field.header.id == ID.settings { settings = reader.bytes(at: at, count: length).map { Data($0) } ?? Data() }
        }
        switch algorithm {
        case 0: return .zlib
        case 3: return .header(settings)
        default: return nil
        }
    }

    /// A number directly inside the top-level element at `offset`.
    private static func uint(_ id: UInt32, _ reader: EBMLReader, in offset: Int64?) -> UInt64? {
        guard let offset, let header = reader.header(at: offset), let size = header.size,
              let field = reader.children(from: offset + Int64(header.headerLength), size: size).first(where: { $0.header.id == id }) else { return nil }
        return reader.uint(at: field.offset + Int64(field.header.headerLength), size: Int(field.header.size ?? 0))
    }

    // MARK: The index

    /// A whole element read into memory at once (its small parts would be a read each).
    private static func element(_ reader: EBMLReader, at offset: Int64) -> (id: UInt32, data: Data)? {
        guard let header = reader.header(at: offset), let size = header.size, size > 0, size <= largestIndex else { return nil }
        var data = Data(capacity: Int(size)), at = offset + Int64(header.headerLength)
        while Int64(data.count) < size {
            let count = Int(min(size - Int64(data.count), Int64(EBMLReader.largestRead)))
            guard let piece = reader.bytes(at: at, count: count) else { return nil }
            data.append(contentsOf: piece)
            at += Int64(count)
        }
        return (header.id, data)
    }

    private static func places(in index: Data, track: UInt64) -> [Place] {
        let reader = EBMLReader(source: DataByteSource(index))
        var places: [Place] = []
        for point in reader.children(from: 0, size: Int64(index.count), limit: 1_000_000) where point.header.id == ID.point {
            let fields = reader.children(from: point.offset + Int64(point.header.headerLength), size: point.header.size)
            guard let stamp = fields.first(where: { $0.header.id == ID.time }),
                  let time = reader.uint(at: stamp.offset + Int64(stamp.header.headerLength), size: Int(stamp.header.size ?? 0)) else { continue }
            for position in fields where position.header.id == ID.positions {
                var values: [UInt32: UInt64] = [:]
                for field in reader.children(from: position.offset + Int64(position.header.headerLength), size: position.header.size) {
                    values[field.header.id] = reader.uint(at: field.offset + Int64(field.header.headerLength), size: Int(field.header.size ?? 0))
                }
                guard values[ID.track] == track, let cluster = values[ID.cluster].flatMap({ Int64(exactly: $0) }),
                      let relative = values[ID.relative].flatMap({ Int64(exactly: $0) }), cluster < 1 << 60, relative < 1 << 40 else { continue }
                places.append(Place(time: time, duration: values[ID.duration], cluster: cluster, relative: relative))
            }
        }
        return places.sorted { $0.time < $1.time }
    }

    // MARK: The blocks

    private static func block(_ source: any ByteSource, at offset: Int64, track: UInt64) throws -> (data: Data, duration: UInt64?)? {
        guard var bytes = try sparse(source, at: offset, count: usual),
              let header = EBMLReader(source: DataByteSource(bytes)).header(at: 0), header.id == ID.group || header.id == ID.simple,
              let size = header.size, size < Int64(EBMLReader.largestRead) else { return nil }
        let whole = header.headerLength + Int(size)
        if bytes.count < whole {
            guard let more = try sparse(source, at: offset, count: whole), more.count == whole else { return nil }
            bytes = more
        }
        let reader = EBMLReader(source: DataByteSource(bytes))
        var payload: (at: Int64, size: Int)?, duration: UInt64?
        if header.id == ID.simple {
            payload = (Int64(header.headerLength), Int(size))
        } else {
            for child in reader.children(from: Int64(header.headerLength), size: size) {
                let at = child.offset + Int64(child.header.headerLength), length = Int(child.header.size ?? 0)
                if child.header.id == ID.block { payload = (at, length) }
                if child.header.id == ID.blockDuration { duration = reader.uint(at: at, size: length) }
            }
        }
        // The block's own header: the track's number (as EBML writes sizes), a time of two bytes, the flags.
        guard let payload, let raw = reader.bytes(at: payload.at, count: payload.size), let first = raw.first, first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard raw.count >= length + 3 else { return nil }
        let number = raw[1..<length].reduce(UInt64(first & UInt8(0xFF >> length))) { $0 << 8 | UInt64($1) }
        guard number == track, raw[length + 2] & 0x06 == 0 else { return nil }        // another track's, or several frames in one block
        return (Data(raw[(length + 3)...]), duration)
    }

    private static func unpacked(_ data: Data, _ packing: Packing) -> Data? {
        switch packing {
        case .none: return data
        case .header(let start): return start + data
        case .zlib:
            guard data.count > 6 else { return nil }
            // Apple's "zlib" is the bare deflate stream: without zlib's two bytes in front.
            let deflated = Data(data.dropFirst(2))
            return try? (deflated as NSData).decompressed(using: .zlib) as Data
        }
    }

    private static func sparse(_ source: any ByteSource, at offset: Int64, count: Int) throws -> Data? {
        guard offset >= 0, count > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: count), filled = 0
        while filled < count {
            let read = try buffer.withUnsafeMutableBytes { try source.readSparse(at: offset + Int64(filled), into: UnsafeMutableRawBufferPointer(rebasing: $0[filled...])) }
            if read <= 0 { break }
            filled += read
        }
        return filled > 0 ? Data(buffer[0..<filled]) : nil
    }
}

import Foundation

/// A disc image (`.iso`): the files of a DVD or Blu-ray kept as one file, read in place through its ``ByteSource``.
///
/// The image's file system is read from its first few hundred kilobytes: UDF first (DVDs carry UDF 1.02 with an ISO 9660 copy, Blu-ray
/// discs UDF 2.50 and later with a metadata partition), else ISO 9660. Every file of the image is listed with its path ("VIDEO_TS/VTS_01_1.VOB"),
/// and ``byteSource(for:)`` reads one of them through the image, so a DVD title or a Blu-ray playlist built from those files plays without
/// anything being copied. The layouts follow the published standards (ECMA-119 for ISO 9660, OSTA UDF 2.60 with ECMA-167); copy-protected
/// images and sparable or virtual UDF partitions (rewritable and recordable discs) are not read.
public final class DiscImage: Sendable {
    /// A file inside the image.
    public struct File: Sendable, Equatable {
        /// Its path from the image's root, with "/" between folders.
        public let path: String
        /// Its size in bytes.
        public let size: Int64
        /// Where its bytes are in the image, in order: an offset in the image, or `nil` for a stretch that holds only zeros.
        let extents: [Extent]
    }

    struct Extent: Sendable, Equatable {
        let offset: Int64?
        let length: Int64
    }

    /// Why an image cannot be read.
    public enum ReadError: Error, Equatable {
        /// Neither a UDF nor an ISO 9660 file system was found.
        case notADiscImage
    }

    private let image: any ByteSource
    /// Every file of the image (folders are not listed).
    public let files: [File]

    /// Reads the image's file system. Throws ``ReadError/notADiscImage`` when it has none Eiga reads, and the source's own errors.
    public init(source: any ByteSource) throws {
        image = source
        if let udf = try? UDFReader(image: source).files(), !udf.isEmpty {
            files = udf
        } else if let iso = try ISO9660Reader(image: source).files(), !iso.isEmpty {
            files = iso
        } else {
            throw ReadError.notADiscImage
        }
    }

    /// The file at a path, its letters' case ignored ("video_ts/video_ts.ifo" finds "VIDEO_TS/VIDEO_TS.IFO").
    public func file(_ path: String) -> File? {
        files.first { $0.path.caseInsensitiveCompare(path) == .orderedSame }
    }

    /// The files in a folder (not below it), by path.
    public func files(in folder: String) -> [File] {
        let prefix = folder.isEmpty ? "" : folder.lowercased() + "/"
        return files.filter { $0.path.lowercased().hasPrefix(prefix) && !$0.path.dropFirst(prefix.count).contains("/") }
    }

    /// Reads a whole file (an information or playlist file: a few kilobytes). Refuses files over `limit` bytes.
    public func data(of file: File, limit: Int64 = 16_000_000) throws -> Data {
        guard file.size <= limit else { throw MediaError.unsupported(detail: "file in the image too large to read whole") }
        let source = byteSource(for: file)
        var data = Data(count: Int(file.size))
        var done = 0
        try data.withUnsafeMutableBytes { buffer in
            while done < buffer.count {
                let count = try source.read(at: Int64(done), into: UnsafeMutableRawBufferPointer(rebasing: buffer[done...]))
                guard count > 0 else { break }
                done += count
            }
        }
        return data.prefix(done)
    }

    /// A byte source over one file of the image: reads go to the image, at the file's places in it.
    public func byteSource(for file: File) -> any ByteSource { DiscImageFileSource(image: image, file: file) }
}

/// One file of an image as a ``ByteSource``.
final class DiscImageFileSource: ByteSource {
    private let image: any ByteSource
    private let extents: [DiscImage.Extent]
    /// Where each extent starts in the file.
    private let starts: [Int64]
    let length: Int64?

    init(image: any ByteSource, file: DiscImage.File) {
        self.image = image
        extents = file.extents
        var position: Int64 = 0
        var starts: [Int64] = []
        for extent in file.extents {
            starts.append(position)
            position += extent.length
        }
        self.starts = starts
        length = file.size
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try read(at: offset, into: buffer, sparse: false)
    }

    func readSparse(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try read(at: offset, into: buffer, sparse: true)
    }

    private func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer, sparse: Bool) throws -> Int {
        guard let length, offset >= 0, offset < length, buffer.count > 0 else { return 0 }
        // The extent that holds the offset: the last one starting at or before it.
        var low = 0, high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        let extent = extents[low]
        let inside = offset - starts[low]
        let count = Int(min(Int64(buffer.count), extent.length - inside, length - offset))
        guard count > 0 else { return 0 }
        let part = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<count])
        guard let place = extent.offset else {
            part.initializeMemory(as: UInt8.self, repeating: 0)
            return count
        }
        return sparse ? try image.readSparse(at: place + inside, into: part) : try image.read(at: place + inside, into: part)
    }

    var throughput: Double? { image.throughput }
    func cancelPendingReads() { image.cancelPendingReads() }
    func close() { image.close() }
    func notePlaying() { image.notePlaying() }
}

// MARK: - Reading the image

/// The image's sectors: 2048 bytes for every DVD and Blu-ray.
private let sector: Int64 = 2048

private extension ByteSource {
    func bytes(at offset: Int64, count: Int) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: count)
        var done = 0
        try result.withUnsafeMutableBytes { buffer in
            while done < count {
                let read = try self.read(at: offset + Int64(done), into: UnsafeMutableRawBufferPointer(rebasing: buffer[done...]))
                guard read > 0 else { break }
                done += read
            }
        }
        return Array(result.prefix(done))
    }
}

private extension Array where Element == UInt8 {
    func u16(_ at: Int) -> Int { at + 2 <= count ? Int(self[at]) | Int(self[at + 1]) << 8 : 0 }
    func u32(_ at: Int) -> Int64 { at + 4 <= count ? Int64(self[at]) | Int64(self[at + 1]) << 8 | Int64(self[at + 2]) << 16 | Int64(self[at + 3]) << 24 : 0 }
    func u64(_ at: Int) -> Int64 { at + 8 <= count ? u32(at) | u32(at + 4) << 32 : 0 }
}

/// The most a listing walks: folders deep, and entries in all.
private let deepest = 12
private let mostEntries = 100_000

/// ISO 9660 (ECMA-119): the primary volume descriptor's root folder, folders of records, files in one extent or several (multi-extent).
private struct ISO9660Reader {
    let image: any ByteSource

    func files() throws -> [DiscImage.File]? {
        for index in 16..<32 {
            let descriptor = try image.bytes(at: Int64(index) * sector, count: Int(sector))
            guard descriptor.count == Int(sector), Array(descriptor[1...5]) == Array("CD001".utf8) else { return nil }
            if descriptor[0] == 255 { return nil }
            guard descriptor[0] == 1 else { continue }
            let root = Array(descriptor[156..<190])
            var result: [DiscImage.File] = []
            var seen = 0
            try walk(extent: root.u32(2), size: root.u32(10), path: "", depth: 0, into: &result, seen: &seen)
            return result
        }
        return nil
    }

    private func walk(extent: Int64, size: Int64, path: String, depth: Int, into result: inout [DiscImage.File], seen: inout Int) throws {
        guard depth < deepest, size > 0, size < 64_000_000 else { return }
        let data = try image.bytes(at: extent * sector, count: Int(size))
        var position = 0
        var pending: (name: String, extents: [DiscImage.Extent])?
        while position < data.count, seen < mostEntries {
            let length = Int(data[position])
            if length == 0 {
                // The rest of this sector is empty: records do not cross sectors.
                position = (position / Int(sector) + 1) * Int(sector)
                continue
            }
            guard length >= 34, position + length <= data.count else { break }
            let record = Array(data[position..<position + length])
            position += length
            seen += 1
            let nameLength = Int(record[32])
            guard 33 + nameLength <= record.count else { continue }
            let raw = Array(record[33..<33 + nameLength])
            if raw == [0] || raw == [1] { continue }                           // "." and ".."
            var name = String(decoding: raw, as: UTF8.self)
            if let version = name.lastIndex(of: ";") { name = String(name[..<version]) }
            if name.hasSuffix(".") { name.removeLast() }
            let flags = record[25]
            let full = path.isEmpty ? name : path + "/" + name
            if flags & 0x02 != 0 {
                try walk(extent: record.u32(2), size: record.u32(10), path: full, depth: depth + 1, into: &result, seen: &seen)
                continue
            }
            let piece = DiscImage.Extent(offset: record.u32(2) * sector, length: record.u32(10))
            var extents = (pending?.name == full ? pending?.extents : nil) ?? []
            extents.append(piece)
            if flags & 0x80 != 0 {
                pending = (full, extents)                                     // more extents of this file follow
            } else {
                pending = nil
                result.append(DiscImage.File(path: full, size: extents.reduce(0) { $0 + $1.length }, extents: extents))
            }
        }
    }
}

/// UDF (OSTA UDF 2.60 over ECMA-167): the anchor at sector 256, the volume descriptors (partitions, the logical volume and its partition
/// maps), the file set, then folders of file identifiers and files described by file entries. A metadata partition (UDF 2.50 and later)
/// holds the file entries in its own file.
private struct UDFReader {
    let image: any ByteSource

    private struct Partition {
        let start: Int64                // sector of the partition's first block
    }

    private enum Map {
        case physical(partition: Int)
        /// Blocks of the metadata partition are blocks of its metadata file, which lies in a physical partition.
        case metadata(partition: Int, extents: [DiscImage.Extent])
    }

    private struct Volume {
        var partitions: [Int: Partition] = [:]
        var maps: [Map] = []
        var fileSet: (block: Int64, map: Int)?
        var blockSize: Int64 = sector
    }

    func files() throws -> [DiscImage.File]? {
        let anchor = try image.bytes(at: 256 * sector, count: 512)
        guard anchor.u16(0) == 2 else { return nil }
        let length = anchor.u32(16), location = anchor.u32(20)
        var volume = Volume()
        var mapBytes: [UInt8] = []
        var mapCount = 0
        for index in 0..<min(length / sector, 64) {
            let descriptor = try image.bytes(at: (location + index) * sector, count: Int(sector))
            switch descriptor.u16(0) {
            case 5:
                volume.partitions[descriptor.u16(22)] = Partition(start: descriptor.u32(188))
            case 6:
                volume.blockSize = descriptor.u32(212)
                volume.fileSet = (descriptor.u32(252), descriptor.u16(256))
                let tableLength = Int(descriptor.u32(264))
                mapCount = Int(descriptor.u32(268))
                mapBytes = Array(descriptor[440..<min(440 + tableLength, descriptor.count)])
            case 8: break
            default: continue
            }
            if descriptor.u16(0) == 8 { break }
        }
        guard volume.blockSize == sector, !volume.partitions.isEmpty else { return nil }
        // The partition maps: physical ones, and a metadata partition's.
        var position = 0
        for _ in 0..<mapCount where position + 2 <= mapBytes.count {
            let type = mapBytes[position], size = Int(mapBytes[position + 1])
            guard size >= 6, position + size <= mapBytes.count else { break }
            let map = Array(mapBytes[position..<position + size])
            if type == 1 {
                volume.maps.append(.physical(partition: map.u16(4)))
            } else if type == 2, String(decoding: map[5..<28], as: UTF8.self).hasPrefix("*UDF Metadata Partition") {
                let partition = map.u16(38)
                let fileEntry = map.u32(40)
                let extents = try entry(at: fileEntry, map: .physical(partition: partition), volume: volume)?.extents ?? []
                volume.maps.append(.metadata(partition: partition, extents: extents))
            } else {
                return nil                                                      // sparable or virtual: not read
            }
            position += size
        }
        guard let fileSet = volume.fileSet, volume.maps.indices.contains(fileSet.map) else { return nil }
        let fsd = try block(fileSet.block, map: volume.maps[fileSet.map], volume: volume)
        guard fsd.u16(0) == 256 else { return nil }
        let rootBlock = fsd.u32(404), rootMap = fsd.u16(408)
        guard volume.maps.indices.contains(rootMap), let root = try entry(at: rootBlock, map: volume.maps[rootMap], volume: volume), root.isFolder else { return nil }
        var result: [DiscImage.File] = []
        var seen = 0
        try walk(root, mapIndex: rootMap, path: "", depth: 0, volume: volume, into: &result, seen: &seen)
        return result
    }

    /// Where a block of a partition map is in the image.
    private func offset(of block: Int64, map: Map, volume: Volume) -> Int64? {
        switch map {
        case .physical(let partition):
            return volume.partitions[partition].map { ($0.start + block) * sector }
        case .metadata(_, let extents):
            var position = block * sector
            for extent in extents {
                if position < extent.length { return extent.offset.map { $0 + position } }
                position -= extent.length
            }
            return nil
        }
    }

    private func block(_ number: Int64, map: Map, volume: Volume) throws -> [UInt8] {
        guard let place = offset(of: number, map: map, volume: volume) else { return [] }
        return try image.bytes(at: place, count: Int(sector))
    }

    private struct Entry {
        let isFolder: Bool
        let size: Int64
        let extents: [DiscImage.Extent]
        /// The data of a small file or folder kept in the entry itself.
        let embedded: [UInt8]?
    }

    /// A file entry (tag 261) or extended file entry (tag 266) and where its data is.
    private func entry(at number: Int64, map: Map, volume: Volume) throws -> Entry? {
        let data = try block(number, map: map, volume: volume)
        let tag = data.u16(0)
        guard tag == 261 || tag == 266, data.count == Int(sector) else { return nil }
        let isFolder = data[27] == 4
        let kind = data.u16(34) & 7
        let size = data.u64(56)
        let attributes = Int(tag == 261 ? data.u32(168) : data.u32(208))
        let descriptors = Int(tag == 261 ? data.u32(172) : data.u32(212))
        let start = (tag == 261 ? 176 : 216) + attributes
        guard start + descriptors <= data.count else { return nil }
        let area = Array(data[start..<start + descriptors])
        if kind == 3 { return Entry(isFolder: isFolder, size: size, extents: [], embedded: Array(area.prefix(Int(size)))) }
        var extents: [DiscImage.Extent] = []
        let step = kind == 0 ? 8 : 16
        var position = 0
        while position + step <= area.count {
            let raw = area.u32(position)
            let length = raw & 0x3FFF_FFFF, type = raw >> 30
            guard length > 0, type != 3 else { break }                          // the end, or a continuation (not followed: rare)
            let blockNumber = area.u32(position + 4)
            let place: Int64?
            if type == 0 {
                let target = kind == 0 ? map : volume.maps[safe: area.u16(position + 8)] ?? map
                place = offset(of: blockNumber, map: target, volume: volume)
            } else {
                place = nil                                                     // allocated or not, nothing recorded: zeros
            }
            extents.append(DiscImage.Extent(offset: place, length: length))
            position += step
        }
        return Entry(isFolder: isFolder, size: size, extents: extents, embedded: nil)
    }

    private func walk(_ folder: Entry, mapIndex: Int, path: String, depth: Int, volume: Volume, into result: inout [DiscImage.File], seen: inout Int) throws {
        guard depth < deepest, folder.size < 64_000_000 else { return }
        let data: [UInt8]
        if let embedded = folder.embedded {
            data = embedded
        } else {
            var bytes: [UInt8] = []
            for extent in folder.extents {
                guard let place = extent.offset else { bytes += [UInt8](repeating: 0, count: Int(extent.length)); continue }
                bytes += try image.bytes(at: place, count: Int(extent.length))
            }
            data = Array(bytes.prefix(Int(folder.size)))
        }
        var position = 0
        while position + 38 <= data.count, seen < mostEntries {
            guard data.u16(position) == 257 else { break }
            let characteristics = data[position + 18]
            let nameLength = Int(data[position + 19])
            let block = data.u32(position + 24), map = data.u16(position + 28)
            let use = data.u16(position + 36)
            let nameStart = position + 38 + use
            let total = (38 + use + nameLength + 3) & ~3
            defer { position += total }
            seen += 1
            guard characteristics & 0x08 == 0, nameLength > 0, nameStart + nameLength <= data.count,
                  let entryMap = volume.maps[safe: map] else { continue }      // the parent folder's entry
            let name = Self.name(Array(data[nameStart..<nameStart + nameLength]))
            guard !name.isEmpty, let entry = try entry(at: block, map: entryMap, volume: volume) else { continue }
            let full = path.isEmpty ? name : path + "/" + name
            if entry.isFolder || characteristics & 0x02 != 0 {
                try walk(entry, mapIndex: map, path: full, depth: depth + 1, volume: volume, into: &result, seen: &seen)
            } else if entry.embedded == nil {
                result.append(DiscImage.File(path: full, size: entry.size, extents: entry.extents))
            }
        }
    }

    /// A UDF name: 8 bits a letter, or 16 (big-endian), after the byte that says which.
    private static func name(_ bytes: [UInt8]) -> String {
        guard let kind = bytes.first else { return "" }
        let rest = Array(bytes.dropFirst())
        if kind == 16 {
            var units: [UInt16] = []
            var index = 0
            while index + 1 < rest.count {
                units.append(UInt16(rest[index]) << 8 | UInt16(rest[index + 1]))
                index += 2
            }
            return String(decoding: units, as: UTF16.self)
        }
        return String(rest.map { Character(Unicode.Scalar($0)) })
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

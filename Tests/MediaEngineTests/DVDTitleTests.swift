import Foundation
import Testing
@testable import MediaEngine

/// A DVD title read as one file from its stream files, its seek points and its timeline, on a made-up title (no disc needed).
@Suite("DVD titles")
struct DVDTitleTests {
    private static let sector = DVDStructure.sectorSize
    private static let ticks = Double(DVDTitleLayout.ticksPerSecond)

    private func title(_ cells: [DVDStructure.Cell], step: Int = 0, map: [Int] = [], palette: [UInt32] = []) -> DVDStructure.Title {
        DVDStructure.Title(number: 1, titleSet: 1, duration: cells.map(\.duration).reduce(0, +), chapters: [0], cells: cells,
                           palette: palette, timeMapStep: step, timeMap: map, subtitleStreams: [], pictureHeight: 576)
    }

    private func cell(_ sectors: ClosedRange<Int>, start: TimeInterval, duration: TimeInterval) -> DVDStructure.Cell {
        DVDStructure.Cell(firstSector: sectors.lowerBound, lastSector: sectors.upperBound, duration: duration, start: start)
    }

    /// Stream files of `count` sectors each, every byte of a sector holding the sector's number on the title set.
    private func files(_ counts: [Int]) -> [any ByteSource] {
        var first = 0
        return counts.map { count in
            defer { first += count }
            return DataByteSource(Data((first..<(first + count)).flatMap { [UInt8](repeating: UInt8($0), count: Self.sector) }))
        }
    }

    @Test("the cells in play order as one file, across the end of a VOB file, in one read and in pieces")
    func playOrder() throws {
        // Two files of four sectors; the second cell starts in the first file and ends in the second.
        let source = try DVDTitleByteSource(title: title([cell(5...6, start: 0, duration: 2), cell(2...4, start: 2, duration: 3),
                                                          cell(0...0, start: 5, duration: 1)]), files: files([4, 4]))
        #expect(source.length == Int64(6 * Self.sector))
        var all = [UInt8](repeating: 0xEE, count: 6 * Self.sector)
        let read = try all.withUnsafeMutableBytes { try source.read(at: 0, into: $0) }
        #expect(read == all.count)
        #expect(stride(from: 0, to: all.count, by: Self.sector).map { all[$0] } == [5, 6, 2, 3, 4, 0])
        #expect(stride(from: 0, to: all.count, by: Self.sector).allSatisfy { Set(all[$0..<($0 + Self.sector)]).count == 1 })

        var edge = [UInt8](repeating: 0xEE, count: 20)
        let got = try edge.withUnsafeMutableBytes { try source.readSparse(at: Int64(2 * Self.sector - 10), into: $0) }
        #expect(got == 20 && edge == [UInt8](repeating: 6, count: 10) + [UInt8](repeating: 2, count: 10), "from one cell into the next")
        var past = [UInt8](repeating: 0, count: 8)
        #expect(try past.withUnsafeMutableBytes { try source.read(at: Int64(6 * Self.sector), into: $0) } == 0, "nothing after the end")
    }

    @Test("a title whose last stream file is short plays what is there; files without a length or without the title are refused")
    func partialAndRefused() throws {
        let cells = [cell(0...9, start: 0, duration: 10), cell(10...19, start: 10, duration: 10), cell(20...29, start: 20, duration: 10)]
        let short = try DVDTitleByteSource(title: title(cells), files: files([8, 7]))
        #expect(short.length == Int64(15 * Self.sector))
        #expect(short.layout.cells.count == 2 && short.layout.cells[1].byteLength == Int64(5 * Self.sector))

        #expect(throws: MediaError.self) { try DVDTitleByteSource(title: self.title(cells), files: [LengthlessSource()]) }
        #expect(throws: MediaError.self) { try DVDTitleByteSource(title: self.title([self.cell(100...110, start: 0, duration: 5)]), files: self.files([8])) }
        #expect(throws: MediaError.self) { try DVDTitleByteSource(title: self.title(cells), files: []) }
    }

    @Test("seek points from the cells and the time map, in step with the positions; entries outside the title are left out")
    func seekPoints() throws {
        // Every 3 s: the entry for 9 s points back (dropped), the one for 21 s to a sector of no cell (left out).
        let layout = try #require(DVDTitleLayout(title: title([cell(0...9, start: 0, duration: 10), cell(10...19, start: 10, duration: 10)],
                                                             step: 3, map: [1, 3, 2, 12, 15, 17, 50]),
                                                 totalBytes: Int64(20 * Self.sector)))
        #expect(layout.seekPoints.map(\.time) == [0, 3, 6, 10, 12, 15, 18])
        #expect(layout.seekPoints.map { Int($0.logical) / Self.sector } == [0, 1, 3, 10, 12, 15, 17])
        let jump = layout.seekPoint(atOrBefore: 11) { _, _ in nil }
        #expect(jump.time == 10 && jump.logical == Int64(10 * Self.sector), "a later cell is reached by its own start")
        #expect(layout.cellIndex(containingLogical: Int64(10 * Self.sector) - 1) == 0)
        #expect(layout.cellIndex(containingLogical: Int64(10 * Self.sector)) == 1)
        #expect(layout.cellIndex(containingLogical: Int64(20 * Self.sector)) == nil)
    }

    @Test("timeline: a cell whose timestamps run on keeps its drift from the listed times, one that restarts follows the one before")
    func timeline() throws {
        let layout = try #require(DVDTitleLayout(title: title([cell(0...9, start: 0, duration: 10), cell(10...19, start: 10, duration: 10),
                                                              cell(20...29, start: 20, duration: 10)]),
                                                 totalBytes: Int64(30 * Self.sector)))
        // The second cell's pictures start 0.3 s later than the information file says; the third restarts its clock at 1 s.
        let first: Int64 = 5_000_000
        let packs: [Int64: Data] = [0: Self.navigationPack(first),
                                    Int64(10 * Self.sector): Self.navigationPack(first + Int64(10.3 * Self.ticks)),
                                    Int64(20 * Self.sector): Self.navigationPack(90_000)]
        let read: (Int64, Int) -> Data? = { offset, _ in packs[offset] }
        #expect(abs(layout.drift(cell: 0, read: read)) < 0.001)
        #expect(abs(layout.drift(cell: 1, read: read) - 0.3) < 0.001)
        #expect(abs(layout.drift(cell: 2, read: read) - 0.3) < 0.001, "placed where the cell before it ends")
        #expect(abs(layout.titleDuration(read: read) - 30.3) < 0.001)
        #expect(abs(layout.titleTime(ofDiscTime: 15, read: read) - 15.3) < 0.001)
    }

    @Test("33-bit timestamps unwrap to the side of their neighbour")
    func unwrap() {
        let wrap: Int64 = 1 << 33
        #expect(DVDTitleLayout.unwrap(100, near: wrap - 50) == wrap + 100)
        #expect(DVDTitleLayout.unwrap(wrap - 10, near: 5) == -10)
        #expect(DVDTitleLayout.unwrap(1_000, near: 900) == 1_000)
    }

    @Test("a navigation pack's start time; anything shorter or without one gives nothing")
    func navigation() {
        #expect(DVDTitleLayout.presentationStart(navigationPack: Self.navigationPack(0x1234_5678)) == 0x1234_5678)
        #expect(DVDTitleLayout.presentationStart(navigationPack: Data(count: 2_048)) == nil)
        #expect(DVDTitleLayout.presentationStart(navigationPack: Self.navigationPack(7).prefix(40)) == nil)
    }

    @Test("the subtitle setup gives the canvas and the 16 colours in RGB")
    func subtitleSetup() throws {
        let palette: [UInt32] = [0x00EB_8080, 0x0010_8080] + [UInt32](repeating: 0x0080_8080, count: 14)  // white, black, grey
        let layout = try #require(DVDTitleLayout(title: title([cell(0...1, start: 0, duration: 1)], palette: palette),
                                                 totalBytes: Int64(2 * Self.sector)))
        #expect(layout.subtitleSetup.hasPrefix("size: 720x576\npalette: ffffff, 000000, "))
    }

    /// A pack header, then the private stream 2 whose substream 0 (the presentation control information) holds the start time.
    private static func navigationPack(_ ticks: Int64) -> Data {
        var bytes = [UInt8](repeating: 0, count: sector)
        bytes.replaceSubrange(0..<4, with: [0x00, 0x00, 0x01, 0xBA])
        bytes.replaceSubrange(14..<20, with: [0x00, 0x00, 0x01, 0xBF, 0x03, 0xD4])
        for index in 0..<4 { bytes[21 + 12 + index] = UInt8(truncatingIfNeeded: ticks >> (8 * (3 - index))) }
        return Data(bytes)
    }
}

private struct LengthlessSource: ByteSource {
    var length: Int64? { nil }
    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int { 0 }
}

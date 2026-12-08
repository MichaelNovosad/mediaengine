import Foundation
import Testing
@testable import MediaEngine

/// The seeker that finds a cluster for a jump where a Matroska file's index (Cues) does not reach.
@Suite("Matroska seeker")
struct MatroskaSeekerTests {
    @Test("the last real cluster at or before each time, past cluster bytes inside the data, in any order of jumps")
    func clusters() throws {
        let file = ClusterFile()
        let seeker = try #require(MatroskaSeeker(source: DataByteSource(file.data), scale: 0.001, duration: file.duration,
                                                 cancellation: CancellationFlag()))
        for target in [455.0, 95.0, 300.0, 880.0, 899.0, 456.0, 600.5, 200.0] {
            let spot = try #require(try seeker.cluster(atOrBefore: target), "nothing found for \(target) s")
            let index = Int(target / ClusterFile.spacing)
            #expect(spot.time == Double(index) * ClusterFile.spacing, "\(spot.time) s for \(target) s")
            #expect(spot.position == file.positions[index], "a real cluster, not the same bytes inside the data")
        }
    }

    @Test("near the start it gives the right cluster or leaves the jump to the demuxer, never a wrong one")
    func nearTheStart() throws {
        let file = ClusterFile()
        let seeker = try #require(MatroskaSeeker(source: DataByteSource(file.data), scale: 0.001, duration: file.duration,
                                                 cancellation: CancellationFlag()))
        for target in [0.0, 15.0, 42.0] {
            guard let spot = try seeker.cluster(atOrBefore: target) else { continue }
            #expect(spot.position == file.positions[Int(target / ClusterFile.spacing)], "\(spot.time) s for \(target) s")
        }
    }

    @Test("a source without a length is not searched")
    func noLength() {
        #expect(MatroskaSeeker(source: LengthlessSource(), scale: 0.001, duration: nil, cancellation: CancellationFlag()) == nil)
    }
}

/// A film-sized Matroska stream of clusters only (the seeker needs nothing else): a cluster every 10 s, each holding about
/// 200 KB of filler in which, every 16 KB, stand the bytes of a cluster with a timestamp that is not one.
private struct ClusterFile {
    static let spacing = 10.0
    let data: Data
    /// Where cluster `i` (at `i` × 10 s) starts.
    let positions: [Int64]
    let duration: Double

    init(clusters: Int = 90, filler: Int = 200_000) {
        // A Void element with a fresh identifier first: the seeker shares what it found per file, and each test starts empty.
        let mark = Array(UUID().uuidString.utf8)
        var bytes: [UInt8] = [0xEC, 0x80 | UInt8(mark.count)] + mark
        var positions: [Int64] = []
        var fill = [UInt8](repeating: 0, count: filler)
        for at in stride(from: 1_000, to: filler - 16, by: 16_384) {
            fill.replaceSubrange(at..<(at + 8), with: [0x1F, 0x43, 0xB6, 0x75, 0x88, 0xE7, 0x81, 0x05])
        }
        for index in 0..<clusters {
            positions.append(Int64(bytes.count))
            let ticks = UInt32(Double(index) * Self.spacing * 1_000)
            let body = [0xE7, 0x84] + withUnsafeBytes(of: ticks.bigEndian) { Array($0) } + [0xEC] + Self.size(filler) + fill
            bytes += [0x1F, 0x43, 0xB6, 0x75] + Self.size(body.count) + body
        }
        data = Data(bytes)
        self.positions = positions
        duration = Double(clusters) * Self.spacing
    }

    /// An eight-byte EBML size.
    private static func size(_ value: Int) -> [UInt8] {
        [0x01] + (0..<7).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }
}

private struct LengthlessSource: ByteSource {
    var length: Int64? { nil }
    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int { 0 }
}

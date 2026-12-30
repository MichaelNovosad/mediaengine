import Darwin
import CoreText
import Foundation
import Synchronization
import Testing
@testable import MediaEngine

/// AddressSanitizer keeps freed memory in quarantine, so footprints are meaningless under it.
let underAddressSanitizer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__asan_init") != nil
let underThreadSanitizer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init") != nil

/// How much longer than on a plain build the tests that play in real time may wait. Sanitizers slow the engine down by
/// a factor of three or more; `scripts/` set `MEDIAENGINE_TEST_PATIENCE` for them, and the sanitizers are detected as a
/// fallback. The waits state what must happen, not how fast, so scaling them loses nothing.
let testPatience: Double = {
    if let text = ProcessInfo.processInfo.environment["MEDIAENGINE_TEST_PATIENCE"], let value = Double(text), value > 0 { return value }
    return underAddressSanitizer || underThreadSanitizer ? 4 : 1
}()

/// Polls `condition` every 40 ms until it holds or `seconds` (times the patience factor) have passed.
func waitUntil(_ seconds: Double, isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds * testPatience)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(40))
    }
    return condition()
}

/// Small, deterministic pseudo-random generator, so a failing mutation can be reproduced from its seed. Fuzz tests use
/// this and never the system generator: a crash that depends on luck cannot be fixed or kept fixed.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(state: UInt64) { self.state = state }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// For every suite that draws text: one font lookup before its tests, which wait for it without holding a thread. When the first lookup of a
/// process happens on all of Swift's shared threads at once, macOS's font service never answers and the run hangs (2026-12-30).
struct FontsAreReady: SuiteTrait, TestTrait, TestScoping {
    private static let lookup = Task { _ = CTFontCreateForString(CTFontCreateWithName("Helvetica" as CFString, 12, nil), "字" as CFString, CFRange(location: 0, length: 1)) }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        await Self.lookup.value
        try await function()
    }
}

extension Trait where Self == FontsAreReady {
    static var fontsAreReady: Self { Self() }
}

enum Fixture {
    /// Repository root, found from this file's location (works for macOS and simulator runs alike).
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static let names = ["fixture-basic", "fixture-hevc", "fixture-hdr10", "fixture-hlg", "fixture-flac24", "fixture-opus-vorbis", "fixture-bframes", "fixture-subs-long", "fixture-multi", "fixture-described", "fixture-ordered", "fixture-ordered-missing", "fixture-linked-opening", "fixture-licensed-audio", "fixture-anime", "fixture-ass-fx", "fixture-bitmap", "fixture-ts"]

    /// Legacy containers (extended profile, ANM-8). RealMedia can only be opened by the extended build; the others are
    /// demuxed by every build, but their plan says they need the extended module.
    static let legacyNames = ["fixture-avi-xvid", "fixture-avi-h264", "fixture-flv", "fixture-realmedia", "fixture-wmv", "fixture-mpeg2", "fixture-ogm", "fixture-avi-audio", "fixture-interlaced-tff", "fixture-interlaced-bff", "fixture-anamorphic"]
    private static let extensions = ["mkv", "ts", "avi", "flv", "rm", "wmv", "mpg", "ogm"]
    /// The fixtures whose details this build can read completely: all of them in the extended build. The core build cannot
    /// open RealMedia, and cannot tell the picture size of Flash video (it is only in the bitstream, so it takes the decoder).
    static var probeable: [String] {
        let extended = MediaEngine.availableProfiles.contains(.extended)
        return names + legacyNames.filter { extended || !["fixture-realmedia", "fixture-flv"].contains($0) }
    }

    static func url(_ name: String) -> URL {
        let directory = root.appendingPathComponent("Fixtures")
        for ext in extensions {
            let candidate = directory.appendingPathComponent("\(name).\(ext)")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return directory.appendingPathComponent("\(name).mkv")
    }
    static func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }
    static func groundTruth(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: root.appendingPathComponent("Fixtures/ground-truth/\(name).json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func probe(_ name: String) async throws -> MediaInfo {
        try await MediaSource(url: url(name)).probe()
    }
}

/// Reports a huge file whose real content is only the first bytes; the rest reads as zeros.
/// Proves that probing cost does not depend on the file size.
struct PaddedByteSource: ByteSource {
    let base: Data
    let totalLength: Int64
    var length: Int64? { totalLength }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard offset >= 0, offset < totalLength, let destination = buffer.baseAddress else { return 0 }
        let count = Int(min(Int64(buffer.count), totalLength - offset))
        if offset < Int64(base.count) {
            let available = min(count, base.count - Int(offset))
            base.copyBytes(to: destination.assumingMemoryBound(to: UInt8.self), from: Int(offset)..<(Int(offset) + available))
            if available < count { memset(destination + available, 0, count - available) }
        } else {
            memset(destination, 0, count)
        }
        return count
    }
}

/// Wraps a source and delays every read.
final class SlowByteSource: ByteSource {
    let base: DataByteSource
    let delay: TimeInterval
    private let reads = Mutex(0)
    init(base: DataByteSource, delay: TimeInterval) { self.base = base; self.delay = delay }
    var length: Int64? { base.length }
    /// How many reads have started, so a test can act at a known moment instead of guessing with a sleep.
    var readCount: Int { reads.withLock { $0 } }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        reads.withLock { $0 += 1 }
        Thread.sleep(forTimeInterval: delay)
        return try base.read(at: offset, into: buffer)
    }
}

/// Blocks its first read until `release()`, so a test can act while the probe is certainly still in flight, however
/// busy the machine is (sleeping and polling is not enough: parallel tests can starve the task that would act).
final class GatedByteSource: ByteSource {
    let base: DataByteSource
    private let gate = DispatchSemaphore(value: 0)
    private let reads = Mutex(0)
    init(base: DataByteSource) { self.base = base }
    var length: Int64? { base.length }
    var readCount: Int { reads.withLock { $0 } }
    func release() { gate.signal() }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let number = reads.withLock { count -> Int in count += 1; return count }
        if number == 1 { gate.wait() }
        return try base.read(at: offset, into: buffer)
    }
}

/// Builds tracks for planner tests without needing a file.
func makeTrack(id: Int = 0, kind: Track.Kind, codec: String, display: String? = nil,
               profile: String? = nil, profileID: Int? = nil) -> Track {
    Track(id: id, kind: kind,
          codec: Codec(name: codec, displayName: display ?? codec, profile: profile, profileIdentifier: profileID, level: nil),
          language: nil, title: nil, isDefault: false, isForced: false, isHearingImpaired: false,
          isCommentary: false, bitrate: nil)
}

// MARK: Shared helpers

/// Sample count and decode-time span of a fragment, read from its `moof`.
struct FragmentFacts { var sampleCount: Int; var baseDecodeTime: UInt64; var totalDuration: UInt64; var sequence: UInt32 }

func facts(_ fragment: Data) throws -> FragmentFacts {
    let moof = try #require(MP4Box.find(["moof"], in: fragment))
    let mfhd = try #require(MP4Box.find(["mfhd"], in: fragment, within: moof.payload))
    let traf = try #require(MP4Box.find(["traf"], in: fragment, within: moof.payload))
    let tfdt = try #require(MP4Box.find(["tfdt"], in: fragment, within: traf.payload))
    let trun = try #require(MP4Box.find(["trun"], in: fragment, within: traf.payload))
    let flags = fragment.uint32(at: trun.payload.lowerBound) & 0x00FF_FFFF
    let count = Int(fragment.uint32(at: trun.payload.lowerBound + 4))
    var offset = trun.payload.lowerBound + 12                                 // after version/flags, count, data offset
    var total: UInt64 = 0
    for _ in 0..<count {
        total += UInt64(fragment.uint32(at: offset)); offset += 4             // duration
        offset += 4                                                          // size
        if flags & 0x400 != 0 { offset += 4 }                                // flags
        if flags & 0x800 != 0 { offset += 4 }                                // composition offset
    }
    return FragmentFacts(sampleCount: count, baseDecodeTime: fragment.uint64(at: tfdt.payload.lowerBound + 4),
                         totalDuration: total, sequence: fragment.uint32(at: mfhd.payload.lowerBound + 4))
}

/// Like `facts`, but returns `nil` (without recording a failure) for a fragment that has no samples, such as the empty
/// fragment of a segment a track does not reach.
func fragmentFacts(_ fragment: Data) -> FragmentFacts? {
    guard let moof = MP4Box.find(["moof"], in: fragment), let traf = MP4Box.find(["traf"], in: fragment, within: moof.payload),
          MP4Box.find(["trun"], in: fragment, within: traf.payload) != nil else { return nil }
    return try? facts(fragment)
}

/// The process's physical memory footprint in bytes.
func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

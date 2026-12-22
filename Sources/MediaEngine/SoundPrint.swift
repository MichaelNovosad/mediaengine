import Accelerate
import Foundation
import Synchronization

/// A film's sound as fingerprints: 32 bits for every eighth of a second, from how the energy of 33 frequency bands between 300 and 2,000 Hz
/// changes (the published method of Haitsma and Kalker, 2002). Two episodes of a series share their opening and ending song, and their
/// fingerprints show it (``longestShared(_:_:_:_:minimum:)``). Kept in runs, since a film's sound is heard in pieces and not all of it.
///
/// About 4 KB a minute. Made by a ``SoundPrinter``.
public struct SoundPrint: Sendable, Equatable, Codable {
    /// Fingerprints a second.
    public static let framesPerSecond = 8.0

    /// Fingerprints from frame number ``first`` on (frame `n` starts `n / framesPerSecond` seconds into the film).
    public struct Run: Sendable, Equatable, Codable {
        /// The number of the run's first frame.
        public var first: Int
        /// One fingerprint a frame.
        public var frames: [UInt32]
        /// The number after the run's last frame.
        public var end: Int { first + frames.count }

        /// A run of `frames` from frame number `first` on.
        public init(first: Int, frames: [UInt32]) {
            self.first = first
            self.frames = frames
        }

        private enum CodingKeys: String, CodingKey { case first, frames }

        /// Reads a run written by ``encode(to:)``: its frames as bytes.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            first = try container.decode(Int.self, forKey: .first)
            let data = try container.decode(Data.self, forKey: .frames)
            frames = data.withUnsafeBytes { bytes in (0..<(bytes.count / 4)).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) } }
        }

        /// Writes the run with its frames as bytes, not as a list of numbers.
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(first, forKey: .first)
            try container.encode(frames.withUnsafeBufferPointer { Data(buffer: $0) }, forKey: .frames)
        }
    }

    /// The runs, in order, none touching another.
    public private(set) var runs: [Run] = []

    /// A fingerprint made of `runs` (in any order; overlapping ones are joined).
    public init(runs: [Run] = []) {
        for run in runs { add(run.frames, from: run.first) }
    }

    /// Whether no frame is known.
    public var isEmpty: Bool { runs.isEmpty }
    /// How many frames are known.
    public var frameCount: Int { runs.reduce(0) { $0 + $1.frames.count } }

    /// Adds frames from frame `first` on; frames already there stay as they are.
    public mutating func add(_ frames: [UInt32], from first: Int) {
        guard !frames.isEmpty else { return }
        var merged = Run(first: first, frames: frames)
        var kept: [Run] = []
        for run in runs {
            guard run.end >= merged.first, run.first <= merged.end else { kept.append(run); continue }
            // Touching or overlapping: one run, the frames that were there first winning.
            let start = min(run.first, merged.first), end = max(run.end, merged.end)
            var joined = [UInt32](repeating: 0, count: end - start)
            joined.replaceSubrange((merged.first - start)..<(merged.end - start), with: merged.frames)
            joined.replaceSubrange((run.first - start)..<(run.end - start), with: run.frames)
            merged = Run(first: start, frames: joined)
        }
        kept.append(merged)
        runs = kept.sorted { $0.first < $1.first }
    }

    /// Whether frame `frame` is known.
    public func contains(frame: Int) -> Bool {
        runs.contains { frame >= $0.first && frame < $0.end }
    }

    /// The frames of a stretch of the film, with which of them are known.
    func window(_ seconds: Range<TimeInterval>) -> (first: Int, frames: [UInt32], known: [Bool]) {
        let first = max(0, Int((seconds.lowerBound * Self.framesPerSecond).rounded(.down)))
        let end = max(first, Int((seconds.upperBound * Self.framesPerSecond).rounded(.up)))
        var frames = [UInt32](repeating: 0, count: end - first), known = [Bool](repeating: false, count: end - first)
        for run in runs where run.end > first && run.first < end {
            var index = max(run.first, first)
            let stop = min(run.end, end)
            while index < stop {
                frames[index - first] = run.frames[index - run.first]
                known[index - first] = true
                index += 1
            }
        }
        return (first, frames, known)
    }

    /// Whether at least `share` of a stretch of the film is known.
    public func covers(_ seconds: Range<TimeInterval>, share: Double = 0.9) -> Bool {
        let known = window(seconds).known
        guard !known.isEmpty else { return false }
        return Double(known.reduce(0) { $0 + ($1 ? 1 : 0) }) >= Double(known.count) * share
    }
}

/// Where two films share their sound: the stretch in each, in seconds, and how far their fingerprints differ there (0 the same, about 0.5
/// unrelated).
public struct SoundMatch: Sendable, Equatable {
    /// The stretch in the first film.
    public var a: Range<TimeInterval>
    /// The same sound in the second film.
    public var b: Range<TimeInterval>
    /// The share of fingerprint bits that differ over the stretch.
    public var errorRate: Double

    /// A match of `a` in the first film with `b` in the second.
    public init(a: Range<TimeInterval>, b: Range<TimeInterval>, errorRate: Double) {
        self.a = a
        self.b = b
        self.errorRate = errorRate
    }
}

extension SoundPrint {
    /// The longest stretch that two films share inside the two windows, at any offset: fingerprints whose bits differ by less than 30 % over
    /// 2 s, stretches on one offset joined across gaps of up to 4 s (a held note, a moment of silence), at least `minimum` long. Unknown frames
    /// count as unrelated. `nil` when they share nothing that long. Measured on real episodes: openings and endings found to about a second
    /// (the app's `docs/PLAN_2026-12-22_SKIP_DETECTION.md`). Takes a fraction of a second for two windows of eight minutes; call it off the
    /// main thread.
    public static func longestShared(_ a: SoundPrint, _ aWindow: Range<TimeInterval>, _ b: SoundPrint, _ bWindow: Range<TimeInterval>,
                                     minimum: TimeInterval = 15) -> SoundMatch? {
        let left = a.window(aWindow), right = b.window(bWindow)
        let need = max(Int((minimum * framesPerSecond).rounded()), 16)
        let leftCount = left.frames.count, rightCount = right.frames.count
        guard leftCount >= need, rightCount >= need else { return nil }
        let smooth = 16, gap = 32, unknown: Int32 = 16, edgeDistance: Int32 = 10
        let threshold = Int32(Double(smooth * 32) * 0.3)
        let leftKnown = left.known, rightKnown = right.known
        var distances = [Int32](repeating: 0, count: min(leftCount, rightCount))
        var good = [Bool](repeating: false, count: distances.count)
        var best: (a: Int, b: Int, count: Int, rate: Double)?
        left.frames.withUnsafeBufferPointer { leftFrames in
        right.frames.withUnsafeBufferPointer { rightFrames in
        leftKnown.withUnsafeBufferPointer { leftMask in
        rightKnown.withUnsafeBufferPointer { rightMask in
        distances.withUnsafeMutableBufferPointer { distance in
        good.withUnsafeMutableBufferPointer { isGood in
            var offset = -(leftCount - need)                         // right[i + offset] against left[i]
            while offset <= rightCount - need {
                defer { offset += 1 }
                let from = max(0, -offset), to = min(leftCount, rightCount - offset)
                let count = to - from
                guard count >= need else { continue }
                var k = 0
                while k < count {
                    let i = from + k, j = i + offset
                    distance[k] = leftMask[i] && rightMask[j] ? Int32((leftFrames[i] ^ rightFrames[j]).nonzeroBitCount) : unknown
                    isGood[k] = false
                    k += 1
                }
                // Frames inside a good 2 s window.
                var sum: Int32 = 0
                var markedTo = 0
                k = 0
                while k < count {
                    sum += distance[k]
                    if k >= smooth { sum -= distance[k - smooth] }
                    if k >= smooth - 1, sum < threshold {
                        var m = max(k - smooth + 1, markedTo)
                        while m <= k { isGood[m] = true; m += 1 }
                        markedTo = k + 1
                    }
                    k += 1
                }
                // Runs of good frames, joined across short gaps; the longest counts.
                var runStart = -1, runEnd = -1
                func close() {
                    guard runStart >= 0 else { return }
                    // A good window marks all of its frames, also the few unrelated ones at its edge (the stretch came out about a
                    // second too wide at each end): the run starts and ends at frames that match themselves (unrelated ones differ
                    // in about 16 of 32 bits, matching ones in a few).
                    var first = runStart, end = runEnd
                    while first < end, distance[first] >= edgeDistance { first += 1 }
                    while end > first, distance[end - 1] >= edgeDistance { end -= 1 }
                    let length = end - first
                    let runStart = first, runEnd = end
                    guard length >= need, length > (best?.count ?? 0) else { return }
                    var bits: Int32 = 0
                    var m = runStart
                    while m < runEnd { bits += distance[m]; m += 1 }
                    best = (from + runStart, from + runStart + offset, length, Double(bits) / Double(length * 32))
                }
                k = 0
                while k < count {
                    guard isGood[k] else { k += 1; continue }
                    var end = k
                    while end < count, isGood[end] { end += 1 }
                    if runStart >= 0, k - runEnd <= gap { runEnd = end } else { close(); runStart = k; runEnd = end }
                    k = end
                }
                close()
            }
        }}}}}}
        guard let best else { return nil }
        func seconds(_ start: Int, _ first: Int) -> Range<TimeInterval> {
            Double(first + start) / framesPerSecond..<Double(first + start + best.count) / framesPerSecond
        }
        return SoundMatch(a: seconds(best.a, left.first), b: seconds(best.b, right.first), errorRate: best.rate)
    }
}

/// Makes a film's ``SoundPrint`` from its sound as it is heard, in pieces and in any order: mono samples at ``sampleRate``, each piece with
/// the time it starts at. Only the first ``head`` and last ``tail`` seconds are wanted (``wants(_:)``): where an opening and an ending are.
///
/// Give one to ``PlaybackSession/soundPrinter`` and it hears what playback reads; or feed it yourself. Safe to use from any thread; the
/// work is done on the thread that adds the samples.
public final class SoundPrinter: Sendable {
    /// The sample rate it takes.
    public static let sampleRate = 16_000.0
    static let window = 4096, hop = 2000                       // 0.256 s of sound every 0.125 s: 8 frames a second
    static let bandEdges: [Int] = (0...33).map { i in Int((300 * pow(2000.0 / 300.0, Double(i) / 33)) / (sampleRate / Double(window))) }
    /// Pieces whose times do not quite meet (a decoder's own delay) still join when they are this close (50 ms).
    static let joinTolerance = 800
    /// Pieces of sound kept to be joined at most; the oldest go first (each holds less than one window once its frames are made).
    static let maximumRuns = 64

    private struct SampleRun {
        var start: Int                                     // in samples of the film
        var samples: [Float]
        var end: Int { start + samples.count }
    }

    private struct State {
        var runs: [SampleRun] = []
        var energies: [Int: [Float]] = [:]
        var print = SoundPrint()
        var revision = 0
        var spectrum: Spectrum?
    }

    /// The first seconds of a film it listens to.
    public let head: TimeInterval
    /// The last seconds of a film it listens to.
    public let tail: TimeInterval
    /// The film's length, when known: without it only the head is listened to.
    public let duration: TimeInterval?
    private let state = Mutex(State())
    private let listeners = Mutex<[@Sendable ([Float], TimeInterval) -> Void]>([])

    /// A printer for a film of `duration` seconds that listens to its first `head` and last `tail` seconds.
    public init(duration: TimeInterval?, head: TimeInterval = 480, tail: TimeInterval = 300) {
        self.duration = duration
        self.head = head
        self.tail = tail
    }

    /// The stretch at the start of the film it listens to.
    public var headWindow: Range<TimeInterval> { 0..<min(head, duration ?? head) }

    /// The stretch at the end of the film it listens to, when the film's length is known.
    public var tailWindow: Range<TimeInterval>? {
        guard let duration, duration > 0 else { return nil }
        return max(0, duration - tail)..<duration
    }

    /// Whether a stretch of the film is one it listens to: the first ``head`` seconds, the last ``tail`` seconds.
    public func wants(_ range: Range<TimeInterval>) -> Bool {
        if range.lowerBound < head { return true }
        guard let tailWindow else { return false }
        return range.upperBound > tailWindow.lowerBound
    }

    /// The fingerprint so far.
    public var print: SoundPrint { state.withLock { $0.print } }
    /// Goes up with every frame added.
    public var revision: Int { state.withLock { $0.revision } }

    /// Hears every piece of sound the printer is given (mono, at ``sampleRate``, with the time it starts at), on the thread that gives it:
    /// for the host's own analysis of the same sound (a classifier of music and speech, say) without decoding the film again.
    public func listen(_ listener: @escaping @Sendable (_ samples: [Float], _ start: TimeInterval) -> Void) {
        listeners.withLock { $0.append(listener) }
    }

    /// Mono 16-bit samples at ``sampleRate`` that start `start` seconds into the film.
    public func add(_ samples: [Int16], at start: TimeInterval) {
        add(samples.map { Float($0) / 32768 }, at: start)
    }

    /// Mono samples at ``sampleRate`` that start `start` seconds into the film.
    public func add(_ samples: [Float], at start: TimeInterval) {
        guard !samples.isEmpty, start.isFinite, start > -1 else { return }
        let first = Int((start * Self.sampleRate).rounded())
        state.withLock { state in
            Self.join(SampleRun(start: first, samples: samples), into: &state.runs)
            if state.spectrum == nil { state.spectrum = Spectrum() }
            for index in state.runs.indices {
                var run = state.runs[index]
                Self.frames(of: &run, state: &state)
                state.runs[index] = run
            }
            if state.runs.count > Self.maximumRuns { state.runs.removeFirst(state.runs.count - Self.maximumRuns) }
        }
        for listener in listeners.withLock({ $0 }) { listener(samples, start) }
    }

    private static func join(_ piece: SampleRun, into runs: inout [SampleRun]) {
        if let index = runs.firstIndex(where: { abs($0.end - piece.start) <= joinTolerance }) {
            var joined = runs.remove(at: index)
            let gap = piece.start - joined.end
            if gap > 0 { joined.samples += [Float](repeating: 0, count: gap) + piece.samples }
            else { joined.samples += piece.samples.dropFirst(min(-gap, piece.samples.count)) }
            runs.append(joined)                                 // the newest last: the oldest leave first
        } else {
            runs.append(piece)
        }
    }

    /// The frames whose sound a run holds; then the run keeps only what the next frame needs.
    private static func frames(of run: inout SampleRun, state: inout State) {
        guard let spectrum = state.spectrum else { return }
        var k = Int((Double(run.start) / Double(hop)).rounded(.up))
        var made: [(number: Int, bits: UInt32)] = []
        var last: Int?
        while k * hop + window <= run.end {
            // A frame needs the bands of its own window and of the window before.
            if state.energies[k] == nil, !state.print.contains(frame: k) || !state.print.contains(frame: k + 1) {
                state.energies[k] = spectrum.bands(run.samples, from: k * hop - run.start)
            }
            if let now = state.energies[k], let before = state.energies[k - 1], !state.print.contains(frame: k) {
                var bits: UInt32 = 0
                var band = 0
                while band < 32 {
                    if (now[band] - now[band + 1]) - (before[band] - before[band + 1]) > 0 { bits |= 1 &<< UInt32(band) }
                    band += 1
                }
                made.append((k, bits))
            }
            state.energies[k - 1] = nil
            last = k
            k += 1
        }
        if let start = made.first?.number {
            // Frames in a row go in as one run.
            var first = start, frames: [UInt32] = []
            for frame in made {
                if frame.number != first + frames.count { state.print.add(frames, from: first); first = frame.number; frames = [] }
                frames.append(frame.bits)
            }
            state.print.add(frames, from: first)
            state.revision += made.count
        }
        if let last {
            let drop = min(max(0, (last + 1) * hop - run.start), run.samples.count)
            run.samples.removeFirst(drop)
            run.start += drop
        }
    }
}

/// The energy of the 33 bands of a window of sound (a Hann window, one FFT); set up once a printer.
private final class Spectrum {
    private static let log2n = vDSP_Length(12)
    private let setup: FFTSetup?
    private var hann = [Float](repeating: 0, count: SoundPrinter.window)
    private var windowed = [Float](repeating: 0, count: SoundPrinter.window)
    private var real = [Float](repeating: 0, count: SoundPrinter.window / 2)
    private var imag = [Float](repeating: 0, count: SoundPrinter.window / 2)
    private var power = [Float](repeating: 0, count: SoundPrinter.window / 2)

    init() {
        setup = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2))
        vDSP_hann_window(&hann, vDSP_Length(SoundPrinter.window), Int32(vDSP_HANN_NORM))
    }

    deinit { if let setup { vDSP_destroy_fftsetup(setup) } }

    func bands(_ samples: [Float], from offset: Int) -> [Float] {
        let size = SoundPrinter.window
        guard let setup, offset >= 0, offset + size <= samples.count else { return [Float](repeating: 0, count: 33) }
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            vDSP_vmul(base + offset, 1, hann, 1, &windowed, 1, vDSP_Length(size))
        }
        real.withUnsafeMutableBufferPointer { r in
            imag.withUnsafeMutableBufferPointer { i in
                guard let realBase = r.baseAddress, let imagBase = i.baseAddress else { return }
                var split = DSPSplitComplex(realp: realBase, imagp: imagBase)
                windowed.withUnsafeBytes { bytes in
                    guard let complex = bytes.bindMemory(to: DSPComplex.self).baseAddress else { return }
                    vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(size / 2))
                }
                vDSP_fft_zrip(setup, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(size / 2))
            }
        }
        var result = [Float](repeating: 0, count: 33)
        power.withUnsafeBufferPointer { values in
            guard let base = values.baseAddress else { return }
            result.withUnsafeMutableBufferPointer { out in
                guard let outBase = out.baseAddress else { return }
                var band = 0
                while band < 33 {
                    let from = SoundPrinter.bandEdges[band], to = max(SoundPrinter.bandEdges[band + 1], from + 1)
                    vDSP_sve(base + from, 1, outBase + band, vDSP_Length(to - from))
                    band += 1
                }
            }
        }
        return result
    }
}

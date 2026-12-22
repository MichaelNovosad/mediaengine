internal import FFmpegLGPL
import Foundation
import Synchronization

/// Hands the sound the remuxer reads anyway to a ``SoundPrinter`` (2026-12-22, the app's skip detection: "it should be read in background
/// asynchronously so that the user don't even feel this loading while a movie already plays").
///
/// Nothing is read for it: when a piece of the film is built for the player, the packets of one sound track are given here, decoded on a
/// queue of their own at utility priority and printed. Only pieces the printer wants (the head and the tail of the film) are decoded. Pieces
/// in a row go through one decoder; a piece that does not follow the one before (a jump) starts a new one. If the queue falls behind, pieces
/// are left out rather than held: playback never waits for it.
final class SoundPrintFeed: Sendable {
    /// The sound track whose packets are printed.
    let stream: Int
    let printer: SoundPrinter
    private let parameters: StreamParameters
    private let codecName: String
    private let timeBase: Rational
    private let queue = DispatchQueue(label: "dev.mediaengine.soundprint", qos: .utility)
    private let waiting = Atomic<Int>(0)
    static let maximumWaiting = 8

    private struct Stretch {
        var decoder: any SpeechDecoder
        /// Where its first sample is in the film, in seconds.
        var start: Double
        /// Samples given to the printer so far.
        var emitted: Int
        /// Where the next packet should start, in seconds.
        var next: Double
    }
    private let stretch = Mutex<Stretch?>(nil)

    /// A feed for the track the printer should hear: the film's default sound track if the speech decoders take it, else the first one
    /// they take; `nil` when none.
    init?(printer: SoundPrinter, reader: any PacketSource, tracks: [Track], audioIndices: [Int]) {
        let candidates = audioIndices.compactMap { index in tracks.first { $0.id == index } }
            .filter { SpeechAudioExtractor.canDecode($0.codec.name) && reader.hasStream($0.id) }
        guard let track = candidates.first(where: \.isDefault) ?? candidates.first,
              let parameters = StreamParameters(copying: reader.parameters(track.id)) else { return nil }
        stream = track.id
        self.printer = printer
        self.parameters = parameters
        codecName = track.codec.name
        timeBase = reader.timeBase(track.id)
    }

    /// The packets of ``stream`` in one piece of the film, in file order, read by the remuxer for `window`. Returns at once.
    func take(_ packets: [MediaPacket], window: Range<Double>) {
        guard !packets.isEmpty, printer.wants(window) else { return }
        guard waiting.add(1, ordering: .relaxed).newValue <= Self.maximumWaiting else {
            waiting.subtract(1, ordering: .relaxed)
            return
        }
        queue.async { [self] in
            defer { waiting.subtract(1, ordering: .relaxed) }
            feed(packets)
        }
    }

    /// Waits for the pieces given so far (tests).
    func drain() { queue.sync {} }

    private func feed(_ packets: [MediaPacket]) {
        guard let first = packets.first, let last = packets.last else { return }
        let begin = timeBase.seconds(first.pts)
        let rate = SpeechAudioExtractor.outputRate
        stretch.withLock { stretch in
            var current: Stretch
            if let running = stretch, abs(running.next - begin) <= 0.1,
               abs(running.start + Double(running.emitted) / rate - begin) <= 0.25 {
                current = running
            } else {
                guard let decoder = try? SpeechAudioExtractor.makeDecoder(parameters: parameters.pointer, codecName: codecName,
                                                                          timeBase: timeBase) else { stretch = nil; return }
                current = Stretch(decoder: decoder, start: begin, emitted: 0, next: begin)
            }
            let sink = CollectingSink()
            for packet in packets { try? current.decoder.decode(packet, into: sink) }
            current.next = timeBase.seconds(last.pts + max(last.duration, 0))
            if !sink.samples.isEmpty {
                printer.add(sink.samples, at: current.start + Double(current.emitted) / rate)
                current.emitted += sink.samples.count
            }
            stretch = current
        }
    }
}

/// Decoded samples gathered for one piece.
private final class CollectingSink: SampleSink {
    private(set) var samples: [Int16] = []
    func write(_ samples: UnsafeBufferPointer<Int16>) throws { self.samples.append(contentsOf: samples) }
}

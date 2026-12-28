internal import FFmpegLGPL
import AVFoundation
import CoreMedia
import Foundation
import os
import Synchronization

/// Reads, decodes and queues the pictures of one video stream for an `AVSampleBufferDisplayLayer`. The layer is attached to
/// a render synchronizer, which is the clock: it shows each picture when the synchronizer's time reaches the picture's
/// presentation time, so whoever owns the synchronizer decides when pictures appear. The reader and the decoder are only
/// touched by the feeding task, and a new task starts only after the old one has ended.
final class SoftwareVideoPipeline: @unchecked Sendable {
    struct Statistics: Sendable, Equatable {
        /// Pictures the decoder produced.
        var decoded = 0
        /// Pictures given to the display layer.
        var queued = 0
        /// Pictures thrown away because they were already late (the machine could not keep up) when they came out of the decoder.
        var dropped = 0
        /// Presentation time of the last picture given to the layer.
        var lastQueuedTime = 0.0
        /// Pictures shown larger and sharper (``PictureEnhancer``).
        var enhanced = 0
    }

    /// Show this in a view (`MediaVideoView`); it must be created, put in a layer tree and changed on the main actor.
    let layer: AVSampleBufferDisplayLayer
    /// The clock the pictures follow (set its rate and time to play, pause or seek).
    let synchronizer: AVSampleBufferRenderSynchronizer

    /// Hands the pictures to the layer's renderer, through the synchronizer. iOS and macOS 27 have the synchronizer's Swift
    /// receiver (it waits until the renderer wants more and says why an enqueue was cancelled); 26, the minimum since 2026-11-04, has
    /// the classic calls of the same renderer.
    private final class Sink: @unchecked Sendable {
        enum Outcome { case enqueued, stop }

        private let renderer: AVSampleBufferVideoRenderer
        /// `AVSampleBufferVideoRenderer.Receiver` on 27 and newer (a stored property cannot carry an availability of its own).
        private let receiver: AnyObject?

        @MainActor
        init(renderer: AVSampleBufferVideoRenderer, synchronizer: AVSampleBufferRenderSynchronizer) {
            self.renderer = renderer
            if #available(iOS 27, macOS 27, *) {
                receiver = synchronizer.sampleBufferReceiver(adding: renderer)
            } else {
                synchronizer.addRenderer(renderer)
                receiver = nil
            }
        }

        func flush(removingDisplayedImage: Bool) async {
            if #available(iOS 27, macOS 27, *), let receiver = receiver as? AVSampleBufferVideoRenderer.Receiver {
                await receiver.flush(removingDisplayedImage: removingDisplayedImage)
                return
            }
            let renderer = renderer
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                renderer.flush(removingDisplayedImage: removingDisplayedImage) { done.resume() }
            }
        }

        /// Waits until the renderer wants more, then queues the picture; `.stop` ends the feeding (a flush, an error, a cancel).
        func enqueue(_ sample: sending CMSampleBuffer) async -> Outcome {
            if #available(iOS 27, macOS 27, *), let receiver = receiver as? AVSampleBufferVideoRenderer.Receiver {
                do {
                    switch try await receiver.enqueue(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: sample)) {
                    case .enqueued, .enqueuedWithDecodeFailures: return .enqueued
                    case .cancelledDueToFlush, .cancelledDueToFlushRequiredToResume, .cancelledDueToError: return .stop
                    @unknown default: return .stop
                    }
                } catch {
                    return .stop
                }
            }
            // The classic way: the renderer says when it wants more; asked every 10 ms, as a picture lasts 16 ms or more.
            while !renderer.isReadyForMoreMediaData {
                if Task.isCancelled || renderer.status == .failed { return .stop }
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard !Task.isCancelled else { return .stop }
            renderer.enqueue(sample)
            return renderer.status == .failed ? .stop : .enqueued
        }
    }

    private let sink: Sink
    private let reader: PacketReader
    private let decoder: SoftwareVideoDecoder
    private let stream: Int
    private let statistics = Mutex(Statistics())
    private let hook = Mutex<(@Sendable (DecodedFrame) -> Void)?>(nil)
    private let endHandler = Mutex<(@Sendable () -> Void)?>(nil)
    private let failureHandler = Mutex<(@Sendable (MediaError) -> Void)?>(nil)
    private let task = Mutex<Task<Void, Never>?>(nil)
    /// Starts, stops and the close, one after the other: how many were asked for, and the newest one.
    private let turns = Mutex<(count: Int, newest: Task<Void, Never>?)>((0, nil))
    /// The pictures given to the layer that are on the screen or still to come, oldest first (the layer holds the same ones).
    private let handed = Mutex<[DecodedFrame]>([])
    /// A read that fails (a server that dropped out) is tried again this many times in a row, after `retryWait` each, from just
    /// after the last picture; then the pipeline reports a failure.
    private let readRetries: Int
    private let retryWait: Duration
    /// Enhanced Quality: wanted or not, and the scaler (made when first wanted; used only by the feeding task).
    private let enhancing = Mutex(false)
    private let enhancer = PictureEnhancer()
    /// Whether the extras (Enhanced Quality, deinterlacing) may run: not on a device that is hot or saves power.
    private let gauge: WorkBudgetGauge
    private let lateTolerance = 0.12
    private static let logger = Logger(subsystem: "dev.mediaengine", category: "player")
    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) * 1000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    @MainActor
    init(reader: PacketReader, stream: Int, frameRate: Double?, readRetries: Int = 20, retryWait: Duration = .milliseconds(500),
         gauge: WorkBudgetGauge = WorkBudgetGauge()) throws {
        self.gauge = gauge
        self.readRetries = readRetries
        self.retryWait = retryWait
        layer = AVSampleBufferDisplayLayer()
        synchronizer = AVSampleBufferRenderSynchronizer()
        sink = Sink(renderer: layer.sampleBufferRenderer, synchronizer: synchronizer)
        layer.videoGravity = .resizeAspect
        self.reader = reader
        self.stream = stream
        let declared = reader.stream(stream).pointee.sample_aspect_ratio
        decoder = try SoftwareVideoDecoder(parameters: reader.parameters(stream), timeBase: reader.timeBase(stream), frameRate: frameRate,
                                           containerAspect: declared.num > 0 && declared.den > 0 ? Rational(declared) : nil)
        reader.limit(to: [stream])
    }

    var currentStatistics: Statistics { statistics.withLock { $0 } }

    /// What to do with interlaced pictures; takes effect with the next decoded picture.
    func setDeinterlacing(_ mode: Deinterlacing) { decoder.setDeinterlacing(mode) }

    /// Enhanced Quality (``PictureEnhancer``); takes effect with the next picture.
    func setEnhancing(_ on: Bool) { enhancing.withLock { $0 = on } }

    /// Called for every picture handed to the layer (tests and diagnostics).
    func onFrame(_ handler: (@Sendable (DecodedFrame) -> Void)?) { hook.withLock { $0 = handler } }
    /// The picture on the screen now, playing or paused: the last one whose time has come, or the first one after a start or a jump
    /// (it is shown at once). `nil` before the first picture. The renderer's own `displayedPixelBuffer()` answers only while paused.
    func displayedFrame() -> DecodedFrame? {
        let now = synchronizer.currentTime().seconds
        return handed.withLock { frames in frames.last { $0.time <= now } ?? frames.first }
    }

    private func noteHanded(_ frame: DecodedFrame) {
        let now = synchronizer.currentTime().seconds
        handed.withLock { frames in
            if let shown = frames.lastIndex(where: { $0.time <= now }) { frames.removeFirst(shown) }
            frames.append(frame)
        }
    }

    /// Called once when the stream has no more pictures.
    func onEnd(_ handler: (@Sendable () -> Void)?) { endHandler.withLock { $0 = handler } }

    /// Called once when the file could not be read again after ``readRetries`` tries: the pictures stop there (not an end).
    func onFailure(_ handler: (@Sendable (MediaError) -> Void)?) { failureHandler.withLock { $0 = handler } }

    /// Starts feeding at `time`: decoding begins at the keyframe before it, pictures from `time` on are shown (the first
    /// one at once, so a paused player shows the picture it was moved to). Whatever was queued is thrown away first. A start that a newer
    /// call overtook while it waited does nothing.
    func start(at time: Double) async {
        await inTurn { [self] isNewest in
            await endFeeding()
            if isNewest() { await beginFeeding(at: time) }
        }
    }

    /// Runs `work` when the starts and stops asked for before it are done. Jumps quicker than one start takes (four presses of a skip button)
    /// moved the reader and emptied the decoder while the feeding task of the jump before used both: the app crashed in FFmpeg (the app's
    /// Jira EGA-261).
    private func inTurn(_ work: @escaping @Sendable (_ isNewest: @Sendable () -> Bool) async -> Void) async {
        let turn = turns.withLock { turns in
            turns.count += 1
            let number = turns.count, before = turns.newest
            let turn = Task.detached(priority: .userInitiated) { [self] in
                await before?.value
                await work { self.turns.withLock { $0.count == number } }
            }
            turns.newest = turn
            return turn
        }
        task.withLock { $0 }?.cancel()                          // what feeds now is over in any case
        await turn.value
    }

    private func beginFeeding(at time: Double) async {
        handed.withLock { $0 = [] }
        await sink.flush(removingDisplayedImage: false)
        let discardBefore = max(time, 0)
        decoder.flush()
        let began = ContinuousClock.now
        // A place that cannot be reached now (a server that dropped out) is reached by the feeding task, as after a failed read:
        // reading on from where the reader was would show the pictures of the old place.
        var placed = true
        do {
            if discardBefore <= 0 { try reader.rewind() } else { try reader.seekToKeyPicture(stream: stream, atOrBefore: reader.timeBase(stream).ticks(seconds: discardBefore)) }
        } catch {
            placed = false
        }
        reader.limit(to: [stream])
        let positioned = ContinuousClock.now - began
        let unplaced = !placed
        let feeding = Task.detached(priority: .userInitiated) { [self] in
            await feed(from: discardBefore, began: began, positioned: positioned, unplaced: unplaced)
        }
        task.withLock { $0 = feeding }
    }

    /// Stops feeding and waits until the feeding task has ended.
    func stop() async { await inTurn { [self] _ in await endFeeding() } }

    private func endFeeding() async {
        let running = task.withLock { current -> Task<Void, Never>? in defer { current = nil }; return current }
        running?.cancel()
        await running?.value
    }

    /// Stops and forgets what was queued; used before the owner of the pipeline lets it go.
    func close() async {
        await inTurn { [self] _ in
            await endFeeding()
            handed.withLock { $0 = [] }
            await sink.flush(removingDisplayedImage: true)
            enhancer.end()
        }
    }

    // MARK: The feeding task

    private func feed(from start: Double, began: ContinuousClock.Instant, positioned: Duration, unplaced: Bool) async {
        var first = true
        var formatDescription: CMVideoFormatDescription?
        var sentEnd = false
        var packetsBeforeFirst = 0
        var discardBefore = start
        /// The last picture handed to the layer, and after a failed read the place to go on from (pictures up to it are not shown again).
        var lastQueued: Double?
        var shownUpTo = -Double.infinity
        var failures = 0
        var repositioning = unplaced
        while !Task.isCancelled {
            let (budget, budgetChanged) = gauge.now()
            if budgetChanged {
                Self.logger.notice("Software video: extras \(budget == .full ? "run again" : budget == .eased ? "rest (enhancement): heat or Low Power Mode" : "rest (enhancement, deinterlacing): the device is very hot", privacy: .public)")
            }
            // The next picture at or after the seek target, in presentation order.
            var next: DecodedFrame?
            while next == nil {
                if budget >= .least { decoder.skipDeinterlacing(next: 1) }
                let lateBefore = !first && synchronizer.rate > 0 ? synchronizer.currentTime().seconds - lateTolerance : -.infinity
                let frame = decoder.receive(discardingBefore: discardBefore, lateBefore: lateBefore)
                let skipped = decoder.takeSkippedLate()
                if skipped > 0 { statistics.withLock { $0.decoded += skipped; $0.dropped += skipped } }
                if let frame {
                    if frame.time + frame.duration / 2 >= discardBefore, frame.time > shownUpTo { next = frame }
                    continue
                }
                if first { packetsBeforeFirst += 1 }
                if sentEnd { break }
                let packet: MediaPacket?
                do {
                    if repositioning {
                        // As ``start(at:)``: from the very start the file is opened again (a seek to 0 skips priming packets).
                        if discardBefore <= 0 { try reader.rewind() } else { try reader.seekToKeyPicture(stream: stream, atOrBefore: reader.timeBase(stream).ticks(seconds: discardBefore)) }
                        reader.limit(to: [stream])
                        repositioning = false
                    }
                    packet = try reader.next()
                } catch {
                    if Task.isCancelled { return }
                    if case .cancelled? = error as? MediaError { return }
                    failures += 1
                    let failure = (error as? MediaError) ?? .unreadable(detail: "\(type(of: error))")
                    guard failures <= readRetries else {
                        Self.logger.error("Software video: reading failed \(failures, privacy: .public) times in a row, the pictures stop: \(failure.debugDescription, privacy: .public)")
                        failureHandler.withLock { $0 }?(failure)
                        return
                    }
                    // Go on just after the last picture shown: the reader goes back to the keyframe before it, the decoder starts
                    // afresh, and pictures up to it are skipped before conversion. Treating the failure as the end of the file froze
                    // the picture for the rest of the film while the sound played on.
                    if let lastQueued { discardBefore = lastQueued; shownUpTo = lastQueued }
                    Self.logger.error("Software video: a read failed (\(failure.debugDescription, privacy: .public)), try \(failures, privacy: .public) from \(discardBefore, format: .fixed(precision: 2), privacy: .public) s")
                    try? await Task.sleep(for: retryWait)
                    if Task.isCancelled { return }
                    decoder.flush()
                    repositioning = true
                    continue
                }
                guard let packet else { sentEnd = true; decoder.send(nil); continue }
                if packet.stream == stream { decoder.send(packet) }
            }
            guard let frame = next else {
                if !Task.isCancelled { endHandler.withLock { $0 }?() }
                return
            }
            statistics.withLock { $0.decoded += 1 }
            if !first, synchronizer.rate > 0, frame.time + frame.duration < synchronizer.currentTime().seconds - lateTolerance {
                statistics.withLock { $0.dropped += 1 }
                // Catch up: the next two seconds or so are converted without deinterlacing, then it is tried again.
                if frame.wasDeinterlaced { decoder.skipDeinterlacing(next: 50) }
                continue
            }
            var shown = frame
            if budget < .eased, enhancing.withLock({ $0 }), let better = await enhancer.enhance(frame.pixelBuffer, time: frame.time) {
                shown.pixelBuffer = better
                statistics.withLock { $0.enhanced += 1 }
            }
            guard let sample = makeSample(shown, formatDescription: &formatDescription, immediately: first) else { continue }
            if first {
                let waited = ContinuousClock.now - began
                Self.logger.notice("Software video from \(discardBefore, format: .fixed(precision: 1), privacy: .public) s: first picture at \(frame.time, format: .fixed(precision: 2), privacy: .public) s after \(Self.milliseconds(waited), privacy: .public) ms (reader positioned in \(Self.milliseconds(positioned), privacy: .public) ms, \(packetsBeforeFirst, privacy: .public) packets read on the way)")
            }
            first = false
            switch await sink.enqueue(sample) {
            case .enqueued:
                // Only a new picture counts as getting past a failure: after a jump back the reader may serve its packets from
                // bytes it holds, and counting those let a server that stayed away be tried for ever.
                failures = 0
                lastQueued = frame.time
                noteHanded(shown)
                statistics.withLock { $0.queued += 1; $0.lastQueuedTime = frame.time }
                hook.withLock { $0 }?(frame)
            case .stop:
                return
            }
        }
    }

    private func makeSample(_ frame: DecodedFrame, formatDescription: inout CMVideoFormatDescription?, immediately: Bool) -> CMSampleBuffer? {
        let buffer = frame.pixelBuffer
        if formatDescription == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: buffer) {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &formatDescription)
        }
        guard let description = formatDescription else { return nil }
        let scale: CMTimeScale = 90_000
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: frame.duration, preferredTimescale: scale),
                                        presentationTimeStamp: CMTime(seconds: frame.time, preferredTimescale: scale),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: description,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if immediately, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

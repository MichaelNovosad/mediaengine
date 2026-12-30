internal import FFmpegLGPL
import Foundation
import os
import Synchronization

/// Turns one file into an HLS presentation of fragmented MP4: a video playlist plus one audio playlist per
/// track, produced on demand. All demuxer access is serialized on one queue.
///
/// Segments are cut at video keyframes (from the file's index) and built with ``FragmentWriter``, so any
/// segment can be requested at any time, in any order.
final class RemuxSession: @unchecked Sendable, ResourceProvider {
    private static let logger = Logger(subsystem: "dev.mediaengine", category: "index")
    struct Resource: Sendable {
        var data: Data
        var contentType: String
    }

    private struct Output {
        var streamIndex: Int
        var kind: Track.Kind
        var track: Track
        var initSegment: InitSegment
        var writer: FragmentWriter
        var codecs: String
        /// Present for audio that is decoded and re-encoded to ALAC; packets then use the transcoder's time base.
        var transcoder: AudioTranscoder?
        /// Seconds of audio before a segment that the transcoder's decoder needs as warm-up.
        var prerollSeconds: Double = 0
        /// The output whose packets this one serves: itself, or, for a copy through the sound processor, the track it copies.
        var source: Int = 0
        /// For a copy of a sound track through the sound processor (``RemuxSession/soundCopy(of:slot:)``): which of the copies.
        var copySlot: Int?
    }

    /// Source packets of a transcoded track, kept so that its fragment can be made (again) without reading the file: when the
    /// player asks for that track, after a switch to it, or when its fragment has left the cache.
    private struct PendingTranscode {
        var packets: [MediaPacket]
        var preroll: [MediaPacket]
        var bytes: Int { packets.reduce(0) { $0 + $1.data.count } + preroll.reduce(0) { $0 + $1.data.count } }
    }

    struct CacheKey: Hashable { var stream: Int; var segment: Int }

    /// The finished fragments, shared by the build queue and the requests: a request whose fragment is built already gets
    /// it at once, even while the queue builds another piece (over a network an audio request used to wait behind a video
    /// build of several seconds, and the player gave up on it).
    ///
    /// Picture and sound have budgets of their own. Video fragments are big: kept are the piece just built and the piece the player
    /// asked for last (a request the player gave up on comes again, and rebuilding it over a network takes as long as the first
    /// time); given up first are pieces behind the player or far ahead of it, then the oldest. Sound fragments are small: those of
    /// every track stay until their own budget is used up, oldest first, so that switching to another sound track finds the pieces
    /// around the playhead built (the player asks for them from where it is playing, which can be well behind the last piece it
    /// asked for), instead of reading them from the network again (owner, 2026-11-08: "it could get stuck when I change the audio").
    struct FragmentCache {
        var entries: [CacheKey: Data] = [:]
        var order: [CacheKey] = []                       // least recently used first
        var videoBytes = 0
        var audioBytes = 0
        var bytes: Int { videoBytes + audioBytes }
        /// The piece the player asked for last (any track).
        var focus = 0
        /// A piece built for a jump the host expects (``RemuxSession/prepare(at:)``): kept until the player asks for it or another
        /// place is prepared.
        var held: Int?
        /// The video stream (its fragments count against the picture's budget; everything else is sound).
        var videoStream: Int?

        mutating func fetch(_ key: CacheKey) -> Data? {
            guard let data = entries[key] else { return nil }
            order.removeAll { $0 == key }
            order.append(key)
            return data
        }

        private func isVideo(_ key: CacheKey) -> Bool { key.stream == videoStream }

        private mutating func remove(_ key: CacheKey) {
            guard let removed = entries.removeValue(forKey: key) else { return }
            if isVideo(key) { videoBytes -= removed.count } else { audioBytes -= removed.count }
            order.removeAll { $0 == key }
        }

        mutating func insert(_ key: CacheKey, _ data: Data, budget: Int, audioBudget: Int) {
            remove(key)
            entries[key] = data
            if isVideo(key) { videoBytes += data.count } else { audioBytes += data.count }
            order.append(key)
            if isVideo(key) {
                while videoBytes > budget {
                    let candidates = order.filter { isVideo($0) && $0.segment != key.segment && $0.segment != focus && $0.segment != held }
                    guard let victim = candidates.first(where: { $0.segment < focus - 1 || $0.segment > focus + 2 }) ?? candidates.first else { break }
                    remove(victim)
                }
            } else {
                while audioBytes > audioBudget {
                    guard let victim = order.first(where: { !isVideo($0) && $0.segment != key.segment && $0.segment != held }) else { break }
                    remove(victim)
                }
            }
        }

        mutating func removeAll() {
            entries.removeAll()
            order.removeAll()
            videoBytes = 0
            audioBytes = 0
        }

        mutating func removeAll(where condition: (CacheKey) -> Bool) {
            for key in entries.keys where condition(key) { remove(key) }
        }
    }

    /// A build stopped: a read-ahead because the player asked for another piece that is not built (`wanted`), or a build the
    /// player asked for and then hung up on, with nobody else waiting for that piece (`wanted` is `nil`).
    private struct GaveWay: Error { var wanted: Int? }

    /// A request waiting for a fragment that has to be built, and how to tell that its client hung up.
    private struct Waiter {
        var key: CacheKey
        var abandoned: @Sendable () -> Bool
    }

    let info: MediaInfo
    let plan: SegmentPlan

    private let reader: any PacketSource
    /// Set when the file is played as an ordered play list: knows which parts have which streams.
    private let timeline: TimelineReader?
    private let cancellation: CancellationFlag
    private let queue = DispatchQueue(label: "dev.mediaengine.remux", qos: .userInitiated)
    private var outputs: [Int: Output] = [:]
    /// Copies of the sound tracks a sound processor reaches, by the track they copy: an id per slot (``soundCopySlots``). The
    /// original is served as the file has it; a copy through the processor. A change of the processor's settings goes to the
    /// player as a switch to the next slot's copy, built afresh, so the picture is not touched (the app's owner, 2026-11-23: the
    /// equalizer froze sound and picture, as a change built the whole film again).
    private var copies: [Int: [Int]] = [:]
    /// Seconds of sound before a piece that a track's decoders need, its copies' included (its warm-up).
    private var prerollWindows: [Int: Double] = [:]
    /// The slot whose copies the master playlist makes the default: sound through the processor from the start (`nil`: the originals).
    private let defaultCopySlot = Mutex<Int?>(nil)
    private let videoIndex: Int?
    private let audioIndices: [Int]
    /// Audio from separate files: ids, and for each the reader on its file.
    private let externalAudioIDs: [Int]
    private struct ExternalAudioSource {
        var reader: PacketReader
        var stream: Int
        var delay: Double
        /// The file's own first and last time in seconds.
        var start: Double
        var end: Double
    }
    private var externalAudio: [Int: ExternalAudioSource] = [:]
    private let fragments = Mutex(FragmentCache())
    /// Requests waiting for a fragment that has to be built, by a number of their own. A read-ahead build gives way when one of
    /// them wants another piece (the player jumped) and none wants its own; a build for a request whose client hung up stops
    /// when no other request wants that piece, so a jump never waits for a piece nobody wants any more.
    private let waiting = Mutex<(next: Int, entries: [Int: Waiter])>((0, [:]))
    /// The file is read over a network (not a local file or memory): every piece read costs seconds.
    private let remote: Bool
    /// Source packets of every transcoded sound track, per window, under ``soundPacketBudget``: transcoded only when the player asks
    /// for that track (or reads ahead in it), and kept afterwards, so that a switch to another sound track converts from memory
    /// instead of reading the file again (the app's owner, 2026-11-17: "load every audio into memory while the movie is playing").
    private var pendingTranscodes: [CacheKey: PendingTranscode] = [:]
    private var pendingBytes = 0
    /// Memory for the source packets of the transcoded sound tracks. Three DTS tracks of a Blu-ray (about 0.56 MB/s together) keep
    /// about a minute and a half around the playhead.
    private static let soundPacketBudget = 48 * 1024 * 1024
    /// How far ahead of the player's request a session without video (the engine's own player, whose sound comes from here) reads and
    /// converts its sound. One piece was the whole margin: a piece that took longer than it plays (5 s for 4.8 s right after a jump,
    /// over the owner's share) left the sound player without data, and the sound stopped and came back (2026-11-17).
    static let soundLookahead = 30.0
    /// The shortest read-ahead of sound, whatever the film's byte rate.
    static let shortestSoundLead = 6.0
    /// How far ahead this session reads sound when it has no video: ``soundLookahead``, or less for a source shared through a
    /// ``SharedReadCache`` whose room would not hold the film's bytes for that time (the picture reader behind would fetch them again).
    let soundLead: Double
    /// How far before the pre-roll a video keyframe may be for a piece to read from it when the window before is not in memory.
    private static let prerollReach = 1.0
    /// Keyframe times (seconds) of the video stream, for seeking a little before a segment.
    private var videoKeyframes: [Double] = []
    /// Text subtitle tracks served as WebVTT renditions, and their cues once read (on first request).
    private let subtitleTracks: [Track]
    /// Unique rendition names, the same ones ``PlaybackSession`` offers as track choices.
    private let audioNames: [Int: String]
    private let subtitleNames: [Int: String]
    private let subtitleCodecs: [Int: String]
    private let assHeaders: [Int: ASSHeader]
    /// Cues seen so far per subtitle track, filled by the windows that are built for audio and video anyway (a window
    /// reads every stream in its time range), and which windows have been seen.
    private var subtitleCues: [Int: Set<SubtitleCue>] = [:]
    private var subtitleWindows = Set<Int>()
    /// How far back from a segment a cue may have started and still be shown in it (seconds).
    private static let subtitleLookback = 15.0
    /// The blocks of the subtitle streams the engine draws itself, kept as the windows are read for the player, so that the
    /// overlay renderers need not read the file again (`nil` for a play list of several files: those read their parts
    /// themselves).
    let overlayFeed: OverlayFeed?
    /// The sound of the pieces built, for the session's ``SoundPrinter`` (`nil` without one).
    let soundPrintFeed: SoundPrintFeed?
    /// Seconds added to every source time so that nothing starts negative (same for all tracks).
    private(set) var mediaShift = 0.0
    /// Reordering depth of the video, to restore decode timestamps that Matroska does not store.
    private(set) var reorder: ReorderModel?
    /// How many (track, segment) transcodes have run (diagnostics and tests).
    private(set) var transcodeCount = 0
    /// For the log: the source's speed when the plan was made, the last piece built and how many were.
    private var linkRate: Double?
    private var lastBuilt: Int?
    private var builtCount = 0
    private let cacheBudget: Int
    private let requestEpoch = Mutex(0)
    /// Where the player is playing (seconds on the plan's timeline), told by the controller. The player asks for pieces well ahead
    /// of it, so "the piece asked for last" is not where it plays: the sound kept for a switch is kept around this.
    private let playhead = Mutex<Double?>(nil)
    /// The newest place a host asked to have ready (``prepare(at:)``): an older build for it stops, and so does a read-ahead.
    private let preparing = Mutex(0)
    /// The sound track the player asked for last: its piece is converted when a place is prepared.
    private let lastSoundAsked = Mutex<Int?>(nil)
    /// Test hook: rewrites the master playlist before it is served.
    nonisolated(unsafe) var masterTransform: ((String) -> String)?

    // MARK: Opening

    /// Blocking: reads the start of the file, builds the segment plan and the initialization segments.
    init(source: any ByteSource, info: MediaInfo, cancellation: CancellationFlag, cacheBudget: Int = 48 * 1024 * 1024,
         maxSegmentBytes: Int64 = SegmentPlan.defaultMaxSegmentBytes, externalSubtitles: [SubtitleTrack] = [], externalAudio audioFiles: [AudioTrack] = [], packetSource: (any PacketSource)? = nil,
         soundProcessor: (any SoundProcessor)? = nil, soundPrinter: SoundPrinter? = nil, progress: (@Sendable (Double) -> Void)? = nil) throws {
        self.info = info
        self.cancellation = cancellation
        self.cacheBudget = cacheBudget
        remote = !(source is FileByteSource || source is DataByteSource)
        if let shared = source as? SharedReadCache, let length = source.length, let duration = info.duration, duration > 0 {
            soundLead = Self.soundLead(byteRate: Double(length) / duration, room: shared.leadBytes)
        } else {
            soundLead = Self.soundLookahead
        }
        let opening = ContinuousClock.now
        if let packetSource {
            reader = packetSource
            timeline = packetSource as? TimelineReader
        } else {
            reader = try PacketReader(source: source, cancellation: cancellation, durationHint: info.duration)
            timeline = nil
        }
        let readerOpened = ContinuousClock.now

        let treatments = Dictionary(uniqueKeysWithValues: info.playbackPlan.tracks.map { ($0.trackID, $0.treatment) })
        let served = ServedTracks(info: info, externalSubtitles: externalSubtitles, externalAudio: audioFiles)
        videoIndex = served.video?.id
        audioIndices = served.audio.filter { !served.externalAudioIDs.contains($0.id) }.map(\.id)
        externalAudioIDs = audioFiles.indices.map { ServedTracks.externalAudioBase + $0 }
        audioNames = served.audioTitles()
        subtitleNames = served.subtitleTitles()
        let textTracks = served.subtitles.filter { !served.externalSubtitleIDs.contains($0.id) }      // read from the file's own streams
        subtitleTracks = served.subtitles
        subtitleCodecs = Dictionary(uniqueKeysWithValues: textTracks.map { ($0.id, $0.codec.name) })
        let packetReader = reader
        assHeaders = Dictionary(uniqueKeysWithValues: textTracks.filter { ["ass", "ssa"].contains($0.codec.name) && packetReader.hasStream($0.id) }.map { track in
            let parameters = packetReader.parameters(track.id)
            let header = parameters.pointee.extradata.map {
                String(decoding: UnsafeBufferPointer(start: $0, count: Int(parameters.pointee.extradata_size)), as: UTF8.self)
            } ?? ""
            return (track.id, ASSHeader(header))
        })
        for (index, file) in externalSubtitles.enumerated() where !file.isBitmap {
            subtitleCues[ServedTracks.externalSubtitleBase + index] = Set(file.shiftedCues)
        }
        let wanted = (videoIndex.map { [$0] } ?? []) + audioIndices
        guard !wanted.isEmpty else { throw MediaError.unsupported(detail: "no playable video or audio track") }

        // First packets of every wanted stream: used to describe AC-3 streams and to measure the timestamp shift.
        var first = try Self.readStart(reader, streams: wanted, video: videoIndex)
        // Reading the start can bring a late stream in (MPEG program streams); one the reader still does not have cannot be served.
        if let missing = wanted.first(where: { !packetReader.hasStream($0) }) {
            throw MediaError.corrupt(detail: "track \(missing) is not in the file when it is opened again")
        }
        let startRead = ContinuousClock.now
        // How long the first group of pictures lasts (keyframe to keyframe): grid pieces must be longer than a GOP.
        var firstGOP = 1.0
        if let videoIndex, let run = first[videoIndex], let earliest = run.map(\.pts).min(), let latest = run.map(\.pts).max() {
            let base = reader.timeBase(videoIndex)
            firstGOP = base.seconds(latest - earliest) + base.seconds(max(run.last?.duration ?? 0, 0))
        }
        if let videoIndex, let gop = first[videoIndex] {
            let model = ReorderModel.measure(gop, declaredDelay: Int(reader.parameters(videoIndex).pointee.video_delay))
            var repaired = gop
            model.repair(&repaired)
            first[videoIndex] = repaired
            reorder = model
        }
        var earliest = 0.0
        for (stream, packets) in first {
            if let packet = packets.first { earliest = min(earliest, reader.timeBase(stream).seconds(packet.dts)) }
        }
        // Audio from separate files starts its own timeline; it never moves the video. What would land before the start of
        // the presentation (a negative delay) is cut, and the files' first packets are read here for their init segments.
        var externalStarts: [(id: Int, file: AudioTrack, reader: PacketReader, first: [MediaPacket])] = []
        for (index, file) in audioFiles.enumerated() {
            let audioReader = try PacketReader(source: file.source.byteSource, cancellation: cancellation)
            let start = try Self.readStart(audioReader, streams: [file.stream], video: nil)
            externalStarts.append((ServedTracks.externalAudioBase + index, file, audioReader, start[file.stream] ?? []))
        }
        let shiftSeconds = -earliest
        mediaShift = shiftSeconds

        // Segment plan. With a complete keyframe index (the file's own, such as Matroska Cues or an MP4 sync table, or one kept
        // from an earlier opening) the pieces are cut at keyframes. Without one the movie is not read through first: the
        // pieces lie on a fixed time grid made from the duration alone, and each piece's video starts at the first keyframe at
        // or after its grid time, which `buildWindow` finds when the piece is asked for; a seek far from anything the index
        // knows finds a cluster by itself (`PacketReader.seek`, `MatroskaSeeker`). The movie starts at once either way.
        var keyframes: [Double] = []
        var positions: [Int64?] = []
        var duration = info.duration
        let mainReader = packetSource == nil ? reader as? PacketReader : nil
        let fileKey = mainReader != nil ? KeyframeIndexStore.key(for: source) : nil
        let video = videoIndex
        let remembered = fileKey.flatMap { KeyframeIndexStore.shared.lookup($0) }.flatMap { $0.stream == video ? $0 : nil }
        if let remembered {
            keyframes = remembered.keyframes
            positions = remembered.positions
            duration = duration ?? remembered.duration
            Self.logger.notice("Index: \(keyframes.count, privacy: .public) keyframes kept from an earlier opening")
        } else if let videoIndex {
            let videoBase = reader.timeBase(videoIndex)
            let index = reader.keyframeIndex(stream: videoIndex, loadingIndexUpTo: duration)
            keyframes = index.map { videoBase.seconds($0.timestamp) }
            positions = index.map(\.position)
            Self.logger.notice("Index: \(keyframes.count, privacy: .public) keyframes from the file; \(Self.describeGaps(keyframes: keyframes, duration: duration), privacy: .public)")
        }
        let indexRead = ContinuousClock.now
        var useGrid = false
        let complete = duration != nil && (remembered != nil || Self.looksComplete(keyframes: keyframes, duration: duration))
        if !complete, let videoIndex, let mainReader {
            if duration == nil {
                // No duration in the file: read from the last keyframe known to the end (the opening has usually looked at the end).
                let gaps: [(from: Double, to: Double?)] = [(keyframes.last ?? 0, nil)]
                let spans = Self.byteSpans(of: gaps, keyframes: keyframes, positions: positions, duration: nil, length: source.length)
                let filled = try Self.readGaps(mainReader, video: videoIndex, spans: spans, cancellation: cancellation, progress: progress)
                let list = Self.merged(zip(keyframes, positions).map { ($0, $1) }, filled.keyframes)
                keyframes = list.keyframes
                positions = list.positions
                duration = filled.end
            }
            if let total = duration {
                if Self.looksComplete(keyframes: keyframes, duration: total) {
                    if let fileKey { KeyframeIndexStore.shared.remember(.init(stream: videoIndex, keyframes: keyframes, positions: positions, duration: total), for: fileKey) }
                } else {
                    useGrid = true
                    Self.logger.notice("No complete index (\(Self.reason(keyframes: keyframes, duration: total), privacy: .public)): playing at once on a time grid (first GOP \(firstGOP, privacy: .public) s)")
                }
            }
        } else if !complete, duration == nil || packetSource != nil {
            // A play list of several files, or a file without video and without a duration: read it through, as before.
            let scan = try Self.scan(reader, video: videoIndex, fallbackStream: wanted[0], length: source.length, progress: progress)
            if videoIndex != nil, !Self.looksComplete(keyframes: keyframes, duration: duration) { keyframes = scan.keyframes; positions = scan.positions }
            if duration == nil { duration = scan.duration }
        }
        guard let totalDuration = duration, totalDuration > 0 else { throw MediaError.unsupported(detail: "unknown duration") }
        videoKeyframes = keyframes.sorted()
        // Segments are cut by time and by size: at high bitrates six seconds of video are too much to hold at once.
        let averageRate = info.fileSize.map { Double($0) / totalDuration }
        // Over a network each piece should load in about a second at the speed the source has shown so far: the first
        // picture and every jump wait for one whole piece. A local file keeps six-second pieces.
        let link = source.throughput
        let target = Self.pieceTarget(link: link, movie: averageRate)
        if useGrid {
            let step = Self.gridStep(firstGOP: firstGOP, target: target, bytesPerSecond: averageRate, maxSegmentBytes: maxSegmentBytes)
            plan = SegmentPlan.make(keyframes: [], duration: totalDuration, target: step)
        } else {
            plan = SegmentPlan.make(keyframes: keyframes, positions: positions, duration: totalDuration, target: target,
                                    maxSegmentBytes: maxSegmentBytes, averageBytesPerSecond: averageRate)
        }
        linkRate = link
        if let link {
            let pieces = plan.segments.prefix(10).map(\.duration)
            let typical = pieces.isEmpty ? 0 : pieces.reduce(0, +) / Double(pieces.count)
            let count = plan.segments.count
            Self.logger.notice("Pieces of about \(String(format: "%.1f", typical), privacy: .public) s (\(count, privacy: .public) in all): link about \(String(format: "%.1f", link / 1e6), privacy: .public) MB/s, movie \(String(format: "%.1f", (averageRate ?? 0) / 1e6), privacy: .public) MB/s")
        }
        let overlayStreams = PlaybackSession.overlayStreams(of: info)
        if packetSource == nil, !(overlayStreams.text.isEmpty && overlayStreams.pictures.isEmpty) {
            // The streams' headers too, copied now (before packets are read on another queue): a renderer starts from them without
            // opening the file again.
            var parameters: [Int: StreamParameters] = [:]
            // A stream the reopened file does not have yet (a DVD's subtitles) gets none: its renderer opens the file itself.
            for stream in overlayStreams.text.union(overlayStreams.pictures) where reader.hasStream(stream) {
                parameters[stream] = StreamParameters(copying: reader.parameters(stream))
            }
            overlayFeed = OverlayFeed(textStreams: overlayStreams.text, pictureStreams: overlayStreams.pictures,
                                      windows: plan.segments.map { $0.start..<max($0.start, $0.end) }, parameters: parameters)
        } else {
            overlayFeed = nil
        }
        let soundTracks = audioIndices
        if let soundPrinter {
            soundPrintFeed = SoundPrintFeed(printer: soundPrinter, reader: packetReader, tracks: info.tracks, audioIndices: soundTracks)
        } else {
            soundPrintFeed = nil
        }

        for stream in wanted {
            guard let track = info.tracks.first(where: { $0.id == stream }) else { continue }
            var transcodes = false
            if case .transcodeAudio = treatments[stream] { transcodes = true }
            var output = try Self.makeOutput(reader: reader, stream: stream, track: track, isVideo: stream == videoIndex,
                                             transcodes: transcodes, first: first[stream] ?? [], shiftSeconds: shiftSeconds)
            output.source = stream
            outputs[stream] = output
            if let soundProcessor, stream != videoIndex {
                addCopies(of: stream, reader: reader, track: track, transcodes: transcodes, first: first[stream] ?? [],
                              shiftSeconds: shiftSeconds, processor: soundProcessor)
            }
        }
        for start in externalStarts {
            var track = start.file.track
            track.id = start.id
            // The writer's shift carries the delay, so the file's own timestamps land where the viewer wants them.
            var output = try Self.makeOutput(reader: start.reader, stream: start.file.stream, track: track, isVideo: false,
                                             transcodes: start.file.transcodes, first: start.first,
                                             shiftSeconds: shiftSeconds + start.file.delay)
            output.source = start.id
            outputs[start.id] = output
            if let soundProcessor {
                addCopies(of: start.id, reader: start.reader, track: track, transcodes: start.file.transcodes, first: start.first,
                              shiftSeconds: shiftSeconds + start.file.delay, processor: soundProcessor)
            }
            let base = start.reader.timeBase(start.file.stream)
            let begin = start.first.first.map { base.seconds($0.pts) } ?? 0
            externalAudio[start.id] = ExternalAudioSource(reader: start.reader, stream: start.file.stream, delay: start.file.delay,
                                                          start: min(begin, 0), end: start.file.duration ?? 0)
        }
        let videoStream = videoIndex
        fragments.withLock { $0.videoStream = videoStream }
        if remote {
            func milliseconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Int {
                let span = to - from
                return Int(span.components.seconds * 1000 + span.components.attoseconds / 1_000_000_000_000_000)
            }
            let done = ContinuousClock.now
            Self.logger.notice("Ready to play in \(milliseconds(opening, done), privacy: .public) ms: file opened \(milliseconds(opening, readerOpened), privacy: .public) ms, first packets \(milliseconds(readerOpened, startRead), privacy: .public) ms, index \(milliseconds(startRead, indexRead), privacy: .public) ms, plan and the rest \(milliseconds(indexRead, done), privacy: .public) ms")
        }
    }

    /// The init segment, fragment writer and (for audio AVPlayer cannot decode) transcoder of one stream.
    private static func makeOutput(reader: any PacketSource, stream: Int, track: Track, isVideo: Bool, transcodes: Bool,
                                   first: [MediaPacket], shiftSeconds: Double, processor: (any SoundProcessor)? = nil) throws -> Output {
        let sourceBase = reader.timeBase(stream)
        // A sound processor (an equalizer) reaches the tracks it can: they are converted to ALAC too (``SoundProcessor``).
        let route = processor == nil || isVideo ? SoundProcessing.Route.none
            : SoundProcessing.route(codecName: track.codec.name, transcodes: transcodes, parameters: reader.parameters(stream))
        if transcodes || route != .none {
            // Decoded and re-encoded to ALAC: the packets, the init segment and the fragments all use 1/sample-rate.
            var systemAAC: SystemAAC?
            if case .system(let format) = route { systemAAC = format }
            let transcoder = try AudioTranscoder(parameters: reader.parameters(stream), sourceTimeBase: sourceBase,
                                                 processor: route == .none ? nil : processor, systemAAC: systemAAC)
            let timeBase = transcoder.outputTimeBase
            let shift = timeBase.ticks(seconds: shiftSeconds)
            let encodedParameters = try transcoder.makeEncodedParameters()
            defer { var pointer: UnsafeMutablePointer<AVCodecParameters>? = encodedParameters; avcodec_parameters_free(&pointer) }
            let sample = try transcoder.transcode(first, stream: stream)
            let initSegment = try InitSegmentBuilder.build(
                parameters: encodedParameters, timeBase: timeBase, sampleAspect: AVRational(num: 0, den: 1),
                samples: sample, shift: shift)
            return Output(
                streamIndex: stream, kind: .audio, track: track, initSegment: initSegment,
                writer: FragmentWriter(trackID: initSegment.trackID, timescale: initSegment.timescale, timeBase: timeBase,
                                       hasCompositionOffsets: false, shift: shift),
                codecs: "alac", transcoder: transcoder,
                prerollSeconds: max(transcoder.prerollSeconds, route == .none ? 0 : SoundProcessing.warmUp))
        }

        let shift = sourceBase.ticks(seconds: shiftSeconds)
        let st = reader.stream(stream)
        let initSegment = try InitSegmentBuilder.build(
            parameters: reader.parameters(stream), timeBase: sourceBase,
            sampleAspect: isVideo ? st.pointee.sample_aspect_ratio : AVRational(num: 0, den: 1),
            samples: Array(first.prefix(8)), shift: shift)
        return Output(
            streamIndex: stream, kind: isVideo ? .video : .audio, track: track, initSegment: initSegment,
            writer: FragmentWriter(trackID: initSegment.trackID, timescale: initSegment.timescale, timeBase: sourceBase,
                                   hasCompositionOffsets: isVideo, shift: shift),
            codecs: HLSPlaylists.codecString(for: reader.parameters(stream)))
    }

    // MARK: Sound through the processor

    /// How many copies of each sound track the processor reaches: a change goes to the slot not playing, built afresh.
    static let soundCopySlots = 2

    /// The id of a copy: above every file stream and every added file (10,000 and 20,000 up).
    private static func copyID(source: Int, slot: Int) -> Int { 1_000_000 + slot * 100_000 + source }

    /// The copies of one sound track through the processor, when the processor reaches it (``SoundProcessor``); none otherwise. Nor when they
    /// cannot be made: then the track plays as it is, which is better than a film that does not open.
    private func addCopies(of source: Int, reader: any PacketSource, track: Track, transcodes: Bool, first: [MediaPacket],
                           shiftSeconds: Double, processor: any SoundProcessor) {
        let stream = outputs[source]?.streamIndex ?? source
        guard SoundProcessing.route(codecName: track.codec.name, transcodes: transcodes, parameters: reader.parameters(stream)) != .none
        else {
            prerollWindows[source] = outputs[source]?.prerollSeconds ?? 0
            return
        }
        var ids: [Int] = []
        var window = outputs[source]?.prerollSeconds ?? 0
        let made: [Output]
        do {
            made = try (0..<Self.soundCopySlots).map { _ in
                try Self.makeOutput(reader: reader, stream: stream, track: track, isVideo: false, transcodes: transcodes,
                                    first: first, shiftSeconds: shiftSeconds, processor: processor)
            }
        } catch {
            Self.logger.error("Sound track \(source, privacy: .public) (\(track.codec.name, privacy: .public)) cannot go through the sound processor: \(String(describing: error), privacy: .public)")
            prerollWindows[source] = window
            return
        }
        for (slot, output) in made.enumerated() {
            var copy = output
            copy.source = source
            copy.copySlot = slot
            let id = Self.copyID(source: source, slot: slot)
            outputs[id] = copy
            ids.append(id)
            window = max(window, copy.prerollSeconds)
        }
        copies[source] = ids
        prerollWindows[source] = window
    }

    /// The copy of sound track `source` through the processor at `slot`, when there is one.
    func soundCopy(of source: Int, slot: Int) -> Int? {
        guard let ids = copies[source], ids.indices.contains(slot) else { return nil }
        return ids[slot]
    }

    /// Makes the copies at `slot` the default of the master playlist (`nil`: the originals): set before the player asks for it.
    func setDefaultCopySlot(_ slot: Int?) {
        defaultCopySlot.withLock { $0 = slot }
    }

    /// Forgets every fragment built for the copies at `slot`: the processor's settings changed, and the player is about to switch to
    /// them. On the build queue, after a conversion under way, so that nothing made with the old settings stays; waited for without holding the
    /// caller's thread, as the piece under way may wait for a server.
    func forgetCopies(slot: Int) async {
        let ids = Set(copies.values.compactMap { $0.indices.contains(slot) ? $0[slot] : nil })
        guard !ids.isEmpty else { return }
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                fragments.withLock { $0.removeAll { ids.contains($0.stream) } }
                continuation.resume()
            }
        }
    }

    /// The stored packets that serve the fragment `key`: a copy's are its track's.
    private func pendingKey(_ key: CacheKey) -> CacheKey {
        CacheKey(stream: outputs[key.stream]?.source ?? key.stream, segment: key.segment)
    }

    /// Whether the session serves this stream (used by tests and the player item builder).
    func hasOutput(_ stream: Int) -> Bool { outputs[stream] != nil }

    /// Where the packets of an unfinished download end, on the player's timeline: known once a read came to the end of a file that stops well
    /// before the length it states. `nil` before that, and for a whole file.
    var dataEnd: Double? { reach.withLock { $0.end } }
    private let reach = Mutex(Reach())

    /// How far the file's packets go, as far as the windows read so far tell (seconds of the player's timeline).
    struct Reach {
        private(set) var end: Double?
        private(set) var farthest = -Double.infinity

        /// A window was read. `last`: the end of its last packet, `nil` when it had none. `finished`: the read came to the end of the file.
        mutating func note(last: Double?, finished: Bool, windowStart: Double, planned: Double) {
            if let last { farthest = max(farthest, last) }
            // Packets behind the end known so far: a jump had missed (a damaged index), the file goes on.
            if let known = end, farthest > known + 0.5 { end = nil }
            // Without a packet the end is somewhere before the window; the earliest such place counts, unless packets were read behind it.
            let place = last ?? windowStart
            guard finished, place < planned - Self.tolerance, place > farthest - 0.5 else { return }
            end = min(end ?? .infinity, place)
        }
        /// A whole file's last picture or sound often ends a little before the length the file states.
        static let tolerance = 2.0
    }

    /// The controller's playing time (seconds on the plan's timeline).
    func notePlayhead(_ seconds: Double) {
        guard seconds.isFinite else { return }
        playhead.withLock { $0 = seconds }
    }

    /// The piece that contains the playhead, if the controller told it.
    private func playheadPiece() -> Int? {
        playhead.withLock({ $0 }).flatMap(piece(containing:))
    }

    /// The piece that holds a time on the plan's timeline.
    func piece(containing time: Double) -> Int? {
        guard time.isFinite, !plan.segments.isEmpty else { return nil }
        var low = 0, high = plan.segments.count
        while low < high {
            let middle = (low + high) / 2
            if plan.segments[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        return max(low - 1, 0)
    }

    /// Builds the piece that holds `seconds` (on the plan's timeline, as the controller's time) before the player asks for it: the app
    /// calls it while the person rests a finger on the progress bar (the app's Jira EGA-124), so that the jump there finds the piece
    /// built. One place at a time, through the session's own reader: a newer call stops an older build within a few packets, a
    /// read-ahead for the place being played gives way to it, and a request of the player for a piece that is not built stops it. The
    /// piece is kept until the player asks for it or another place is prepared, and its sound is converted for the track the player
    /// asked for last. Nothing is read when the piece is built already.
    func prepare(at seconds: Double) {
        guard let number = piece(containing: seconds) else { return }
        let ticket = preparing.withLock { value -> Int in value += 1; return value }
        queue.async { [self] in
            guard preparing.withLock({ $0 }) == ticket, !cancellation.isCancelled else { return }
            let sound = lastSoundAsked.withLock { $0 }
            guard let stream = videoIndex ?? sound ?? audioIndices.first else { return }
            fragments.withLock { $0.held = number }
            let key = CacheKey(stream: stream, segment: number)
            let began = DispatchTime.now()
            do {
                if fragments.withLock({ $0.entries[key] == nil }), pendingTranscodes[pendingKey(key)] == nil {
                    try buildWindow(number, ahead: true, superseded: { [self] in preparing.withLock { $0 } != ticket })
                    noteBuilt(number, since: began, asked: false, why: " for a jump")
                }
                if let sound, outputs[sound]?.transcoder != nil { _ = try fragment(for: CacheKey(stream: sound, segment: number)) }
            } catch let gaveWay as GaveWay {
                Self.logger.info("Piece \(number, privacy: .public) for a jump stopped after \(Self.milliseconds(since: began), privacy: .public) ms: \(gaveWay.wanted.map { "the player asked for piece \($0)" } ?? "another place", privacy: .public)")
            } catch {
                return
            }
        }
    }

    /// Whether a fragment is built and kept (tests and diagnostics).
    func isBuilt(stream: Int, segment: Int) -> Bool { fragments.withLock { $0.entries[CacheKey(stream: stream, segment: segment)] != nil } }
    /// How many pieces have been built (tests and diagnostics).
    var buildCount: Int { queue.sync { builtCount } }

    /// Which windows have been read for subtitle cues so far (diagnostics and tests).
    var scannedSubtitleWindows: Set<Int> { queue.sync { subtitleWindows } }
    /// Bytes of finished fragments held in the cache right now (diagnostics and tests).
    var cachedBytes: Int { fragments.withLock { $0.bytes } }
    /// Media timescale of a served stream.
    func timescale(_ stream: Int) -> Int32 { outputs[stream]?.initSegment.timescale ?? 1 }

    /// Returns at once: a piece being read from a server that does not answer held the main thread until the read gave up.
    func close() {
        cancellation.cancel()
        fragments.withLock { $0.removeAll() }
        queue.async { [self] in
            fragments.withLock { $0.removeAll() }
            pendingTranscodes.removeAll()
            pendingBytes = 0
        }
    }

    /// Reads packets from the start of the file until every stream has a handful. Video yields its whole first run
    /// (up to the second keyframe, at most 1,000 packets), which is what the reordering depth is measured on.
    private static func readStart(_ reader: any PacketSource, streams: [Int], video: Int?) throws -> [Int: [MediaPacket]] {
        var result: [Int: [MediaPacket]] = [:]               // a freshly opened file is already at its first packet
        var inspected = 0
        var keyframes = 0
        var videoDone = false
        while inspected < 8_000, let packet = try reader.next() {
            inspected += 1
            guard streams.contains(packet.stream) else { continue }
            if packet.stream == video {
                if result[packet.stream] == nil, !packet.isKeyframe { continue }
                if packet.isKeyframe { keyframes += 1 }
                if keyframes > 1 || (result[packet.stream]?.count ?? 0) >= 1_000 { videoDone = true }
                if !videoDone { result[packet.stream, default: []].append(packet) }
            } else if (result[packet.stream]?.count ?? 0) < 8 {
                result[packet.stream, default: []].append(packet)
            }
            if streams.allSatisfy({ $0 == video ? videoDone : (result[$0]?.count ?? 0) >= 8 }) { break }
        }
        guard streams.allSatisfy({ result[$0] != nil }) else { throw MediaError.corrupt(detail: "stream without packets near the start") }
        return result
    }

    /// Whether a keyframe list covers the file: some keyframe near the start and no gap longer than a minute.
    static func looksComplete(keyframes: [Double], duration: Double?) -> Bool {
        guard let first = keyframes.first, first < 10 else { return false }
        guard let duration else { return true }
        let edges = keyframes + [duration]
        return zip(edges, edges.dropFirst()).allSatisfy { $1 - $0 <= 60 }
    }

    /// Reads the whole file once to find keyframes and the true duration, saying how far it got (by byte position).
    private static func scan(_ reader: any PacketSource, video: Int?, fallbackStream: Int, length: Int64?,
                             progress: (@Sendable (Double) -> Void)?) throws -> (keyframes: [Double], positions: [Int64?], duration: Double) {
        try reader.rewind()
        var keyframes: [Double] = []
        var positions: [Int64?] = []
        var end = 0.0
        var count = 0
        var reported = -1.0
        while let packet = try reader.next() {
            let timeBase = reader.timeBase(packet.stream)
            end = max(end, timeBase.seconds(packet.pts + packet.duration))
            if packet.stream == video, packet.isKeyframe {
                keyframes.append(timeBase.seconds(packet.pts))
                positions.append(packet.position >= 0 ? packet.position : nil)
            }
            count += 1
            if let progress, let length, length > 0, count % 256 == 0, packet.position > 0 {
                let fraction = min(Double(packet.position) / Double(length), 1)
                if fraction - reported >= 0.005 { reported = fraction; progress(fraction) }
            }
        }
        return (keyframes, positions, end)
    }

    /// Where each stretch starts and ends in the file: the byte positions of its keyframes when the index has them, else an
    /// estimate from the average bitrate (only used for the progress bar).
    private static func byteSpans(of gaps: [(from: Double, to: Double?)], keyframes: [Double], positions: [Int64?], duration: Double?,
                                  length: Int64?) -> [(from: Double, to: Double?, startByte: Int64, endByte: Int64)] {
        let size = length ?? 0
        func position(_ time: Double) -> Int64 {
            if time <= 0 { return 0 }
            if let index = keyframes.firstIndex(where: { abs($0 - time) < 0.0005 }), let known = positions[index] { return known }
            guard let duration, duration > 0 else { return 0 }
            return Int64(Double(size) * min(time / duration, 1))
        }
        return gaps.map { gap in
            let start = position(gap.from)
            return (gap.from, gap.to, start, max(gap.to.map(position) ?? size, start))
        }
    }

    /// Reads only the given stretches of the file (video packets only) and returns the keyframes found in them; a stretch
    /// without an end (`to == nil`) is read to the end of the file, which also gives the end of the video.
    private static func readGaps(_ reader: PacketReader, video: Int, spans: [(from: Double, to: Double?, startByte: Int64, endByte: Int64)],
                                 cancellation: CancellationFlag, progress: ((Double) -> Void)?) throws -> (keyframes: [(Double, Int64?)], end: Double?) {
        let base = reader.timeBase(video)
        let total = max(spans.reduce(Int64(0)) { $0 + ($1.endByte - $1.startByte) }, 1)
        var done: Int64 = 0
        var reported = -1.0
        var found: [(Double, Int64?)] = []
        var end: Double?
        reader.limit(to: [video])
        defer { reader.limit(to: Set(0..<reader.streamCount)) }
        for span in spans {
            if span.from <= 0 { try reader.rewind() } else { try reader.seek(stream: video, to: base.ticks(seconds: span.from)) }
            while let packet = try reader.next() {
                if cancellation.isCancelled { throw MediaError.cancelled }
                guard packet.stream == video else { continue }
                let time = base.seconds(packet.pts)
                if let to = span.to {
                    if packet.isKeyframe, time >= to - 0.0005 { break }
                    if time > to + 30 { break }                       // past it without meeting its keyframe: a damaged stretch
                } else {
                    end = max(end ?? 0, base.seconds(packet.pts + packet.duration))
                }
                if packet.isKeyframe, time >= span.from { found.append((time, packet.position >= 0 ? packet.position : nil)) }
                if let progress, packet.position > 0 {
                    let within = min(max(packet.position - span.startByte, 0), span.endByte - span.startByte)
                    let fraction = min(Double(done + within) / Double(total), 1)
                    if fraction - reported >= 0.005 { reported = fraction; progress(fraction) }
                }
            }
            done += span.endByte - span.startByte
        }
        return (found, end)
    }

    /// Two keyframe lists as one, in time order, without repeats (a position is kept from either).
    private static func merged(_ a: [(Double, Int64?)], _ b: [(Double, Int64?)]) -> (keyframes: [Double], positions: [Int64?]) {
        var keyframes: [Double] = [], positions: [Int64?] = []
        for (time, position) in (a + b).sorted(by: { $0.0 < $1.0 }) {
            if let last = keyframes.last, time - last < 0.0005 {
                if positions[positions.count - 1] == nil { positions[positions.count - 1] = position }
                continue
            }
            keyframes.append(time)
            positions.append(position)
        }
        return (keyframes, positions)
    }

    /// How complete a keyframe list is, for the log: its longest gap and where it is, and how many gaps over a minute.
    private static func describeGaps(keyframes: [Double], duration: Double?) -> String {
        guard let first = keyframes.first, let last = keyframes.last else { return "no keyframes" }
        var longest = (length: 0.0, at: 0.0)
        for (a, b) in zip(keyframes, keyframes.dropFirst()) where b - a > longest.length { longest = (b - a, a) }
        let long = zip(keyframes, keyframes.dropFirst()).filter { $1 - $0 > 60 }.count
        let tail = duration.map { String(format: "%.0f s after the last one", $0 - last) } ?? "end unknown"
        return String(format: "first at %.1f s, longest gap %.1f s at %.0f s, %ld gaps over a minute, ", first, longest.length, longest.at, long) + tail
    }

    /// How long pieces should be: what loads in about a second over the link (`link` and `movie` in bytes per second), from
    /// two to six seconds; six when the link speed is unknown (a local file) or fast.
    static func pieceTarget(link: Double?, movie: Double?) -> Double {
        guard let link, let movie, link > 0, movie > 0 else { return 6 }
        return min(max(link / movie, 2), 6)
    }

    /// How long the grid pieces are: the target (six seconds, or less over a slow link), shorter for high bitrates (a piece is held in memory whole), never shorter
    /// than two GOPs (each piece's video starts at a keyframe, so a piece shorter than a GOP could hold none), at most 20 s.
    static func gridStep(firstGOP: Double, target: Double = 6, bytesPerSecond: Double?, maxSegmentBytes: Int64) -> Double {
        var step = target
        if let rate = bytesPerSecond, rate > 0 { step = min(step, Double(maxSegmentBytes) / rate) }
        return min(max(step, 2 * firstGOP, 2), 20)
    }

    /// Why an index was not used, for the log (no names or paths).
    private static func reason(keyframes: [Double], duration: Double?) -> String {
        if duration == nil { return "no duration" }
        guard let first = keyframes.first else { return "no keyframes" }
        return first >= 10 ? "first keyframe after 10 s" : "a gap of more than 60 s"
    }

    // MARK: Serving

    /// Everything the server hands out, by path. Returns `nil` for unknown paths.
    func resource(path: String, isAbandoned: @escaping @Sendable () -> Bool) throws -> Resource? {
        requestEpoch.withLock { $0 += 1 }
        switch path {
        case "master.m3u8": return text(masterTransform.map { $0(master()) } ?? master())
        case "video.m3u8": return videoIndex.map { text(mediaPlaylist(stream: $0)) }
        case "video-init.mp4": return videoIndex.flatMap { outputs[$0] }.map { Resource(data: $0.initSegment.data, contentType: "video/mp4") }
        default: break
        }
        if path.hasPrefix("video-"), let stream = videoIndex, let number = Self.segmentNumber(path, prefix: "video-") {
            return try segment(stream: stream, number: number, isAbandoned: isAbandoned)
        }
        if path.hasPrefix("subs-") { return try subtitleResource(path, isAbandoned: isAbandoned) }
        if path.hasPrefix("audio-") {
            if path.hasSuffix(".m3u8"), let id = Int(path.dropFirst("audio-".count).dropLast(".m3u8".count)),
               outputs[id]?.kind == .audio {
                // The player asks for a sound track's playlist when it starts playing that track (at the start, and at a switch).
                Self.logger.info("Sound track \(id, privacy: .public): the player asked for its playlist")
                return text(mediaPlaylist(stream: id))
            }
            let parts = path.dropFirst("audio-".count).split(separator: "-", maxSplits: 1)
            guard parts.count == 2, let id = Int(parts[0]), let output = outputs[id], output.kind == .audio else { return nil }
            let tail = String(parts[1])
            if tail == "init.mp4" { return Resource(data: output.initSegment.data, contentType: "audio/mp4") }
            if let number = Self.segmentNumber(tail, prefix: "") { return try segment(stream: id, number: number, isAbandoned: isAbandoned) }
        }
        return nil
    }

    /// `subs-ID.m3u8` and `subs-ID-N.vtt`.
    private func subtitleResource(_ path: String, isAbandoned: @Sendable () -> Bool) throws -> Resource? {
        let body = path.dropFirst("subs-".count)
        if body.hasSuffix(".m3u8"), let id = Int(body.dropLast(".m3u8".count)), subtitleTracks.contains(where: { $0.id == id }) {
            return text(HLSPlaylists.subtitles(plan: plan, segmentURI: { "subs-\(id)-\($0).vtt" }))
        }
        guard body.hasSuffix(".vtt"), let dash = body.firstIndex(of: "-"), let id = Int(body[..<dash]),
              let number = Int(body[body.index(after: dash)...].dropLast(".vtt".count)),
              subtitleTracks.contains(where: { $0.id == id }), plan.segments.indices.contains(number) else { return nil }
        let segment = plan.segments[number]
        let cues = try queue.sync { () throws -> [SubtitleCue] in
            if cancellation.isCancelled || isAbandoned() { throw MediaError.cancelled }
            if !subtitleCodecs.isEmpty { try scanSubtitles(through: number) }      // external files need no reading
            return (subtitleCues[id] ?? []).sorted { ($0.start, $0.end, $0.text) < ($1.start, $1.end, $1.text) }
        }
        return Resource(data: Data(WebVTT.segment(cues: cues, start: segment.start, end: segment.end, shift: mediaShift).utf8),
                        contentType: "text/vtt")
    }

    /// Makes sure the windows that can hold cues shown in segment `number` have been read: the ones from
    /// `subtitleLookback` seconds before it up to the next one (a block can sit just behind its keyframe). Reading a
    /// window also builds its audio and video, which the player asks for next anyway. Call on `queue`.
    ///
    /// Over a network every window is megabytes and seconds: only the segment's own window is read (a line that began in a
    /// window not read yet is missed after a jump; the next window comes with the read-ahead). Before 2026-11-08 a subtitle
    /// request after a jump read up to four windows there, unlogged, while the player's video and audio requests waited.
    private func scanSubtitles(through number: Int) throws {
        let earliest = plan.segments[number].start - (remote ? 0 : Self.subtitleLookback)
        let last = remote ? number : min(number + 1, plan.segments.count - 1)
        for index in 0...last where plan.segments[index].end > earliest && !subtitleWindows.contains(index) {
            let began = DispatchTime.now()
            try buildWindow(index)
            noteBuilt(index, since: began, asked: true, why: " for subtitles")
        }
    }

    /// An added subtitle file was read anew (another text encoding): its lines from now on. It does not wait for a piece being built.
    func replaceCues(of id: Int, with file: SubtitleTrack) {
        queue.async { [weak self] in self?.subtitleCues[id] = Set(file.shiftedCues) }
    }

    /// Converts a subtitle packet seen while a window is read and keeps the cue (overlapping windows see it twice).
    private func record(subtitle packet: MediaPacket) {
        guard let codec = subtitleCodecs[packet.stream] else { return }
        let base = reader.timeBase(packet.stream)
        if let cue = SubtitleText.cue(codec: codec, data: packet.data, start: base.seconds(packet.pts),
                                      duration: base.seconds(packet.duration), header: assHeaders[packet.stream]) {
            subtitleCues[packet.stream, default: []].insert(cue)
        }
    }

    private static func segmentNumber(_ path: String, prefix: String) -> Int? {
        guard path.hasSuffix(".m4s") else { return nil }
        return Int(path.dropFirst(prefix.count).dropLast(4))
    }

    private func text(_ playlist: String) -> Resource {
        Resource(data: Data(playlist.utf8), contentType: "application/vnd.apple.mpegurl")
    }

    private func segment(stream: Int, number: Int, isAbandoned: @escaping @Sendable () -> Bool) throws -> Resource? {
        guard plan.segments.indices.contains(number), let output = outputs[stream] else { return nil }
        if output.kind == .audio { lastSoundAsked.withLock { $0 = stream } }
        if let source = externalAudio[output.source] {
            let data = try queue.sync { () throws -> Data in
                if cancellation.isCancelled { throw MediaError.cancelled }
                let key = CacheKey(stream: stream, segment: number)
                if let hit = touch(key) { return hit }
                return try buildExternalAudio(stream, source: source, output: output, number: number)
            }
            return Resource(data: data, contentType: "audio/mp4")
        }
        let epoch = requestEpoch.withLock { $0 }
        let key = CacheKey(stream: stream, segment: number)
        // A fragment that is built already goes out at once, even while the queue builds another piece.
        var data = fragments.withLock { cache -> Data? in
            cache.focus = number
            if cache.held == number { cache.held = nil }
            return cache.fetch(key)
        }
        if data == nil {
            let token = waiting.withLock { state -> Int in
                state.next += 1
                state.entries[state.next] = Waiter(key: key, abandoned: isAbandoned)
                return state.next
            }
            defer { waiting.withLock { _ = $0.entries.removeValue(forKey: token) } }
            data = try queue.sync {
                if cancellation.isCancelled { throw MediaError.cancelled }
                if let hit = try fragment(for: key) { return hit }
                // The player hung up while this request waited and now wants another piece (it jumped): build nothing for it. A
                // request it only gave up on for taking long is built all the same: the same request comes again at once.
                if isAbandoned(), liveWaiters(for: number) == 0, pieceWantedInstead(of: number) != nil { throw MediaError.cancelled }
                let began = DispatchTime.now()
                do {
                    try buildWindow(number, abandoned: isAbandoned)
                } catch let gaveWay as GaveWay {
                    Self.logger.notice("Piece \(number, privacy: .public) stopped after \(Self.milliseconds(since: began), privacy: .public) ms: the player went to piece \(gaveWay.wanted ?? -1, privacy: .public)")
                    throw MediaError.cancelled
                }
                noteBuilt(number, since: began, asked: true)
                return try fragment(for: key)
            }
        }
        // Behind the data of an unfinished download there is no piece: AVPlayer, which loads ahead, breaks down over one without a picture and a
        // sound, and stood still long before the film got there. Without an answer it plays what it has. (Sound alone, for the engine's own
        // player, often ends before the picture and keeps its empty pieces.)
        if videoIndex != nil, let end = dataEnd, plan.segments[number].start >= end - mediaShift - 0.0005 { return nil }
        readAhead(after: number, stream: stream, epoch: epoch)
        return data.map { Resource(data: $0, contentType: output.kind == .video ? "video/mp4" : "audio/mp4") }
    }

    /// Builds the next windows while the player consumes this one, until a newer request arrives, and converts the asked track in them,
    /// so that the player's next requests find their fragments ready. A session with video reads one piece ahead (its pieces are big,
    /// and the picture's budget holds a few); a session of sound only (the engine's own player) reads about `soundLead` seconds
    /// ahead (``soundLookahead`` unless a shared read cache sets less). A build gives way as soon as the player asks for a piece that is not built (a jump), so that the jump does not wait for a
    /// piece nobody wants.
    private func readAhead(after number: Int, stream: Int, epoch: Int) {
        guard number + 1 < plan.segments.count else { return }
        var last = number + 1
        if videoIndex == nil {
            guard let end = Self.soundReadAheadEnd(after: number, segments: plan.segments, playhead: playhead.withLock({ $0 }),
                                                   lookahead: soundLead) else { return }
            last = end
        }
        let through = last
        let prepared = preparing.withLock { $0 }
        queue.async { [self] in
            for next in (number + 1)...through {
                guard requestEpoch.withLock({ $0 }) == epoch, preparing.withLock({ $0 }) == prepared, !cancellation.isCancelled else { return }
                let key = CacheKey(stream: stream, segment: next)
                if fragments.withLock({ $0.entries[key] != nil }) { continue }
                let began = DispatchTime.now()
                do {
                    if pendingTranscodes[pendingKey(key)] == nil {
                        try buildWindow(next, ahead: true, superseded: { [self] in preparing.withLock { $0 } != prepared })
                        noteBuilt(next, since: began, asked: false)
                    }
                    _ = try fragment(for: key)                  // a transcoded track: converted now, not when the player asks
                } catch let gaveWay as GaveWay {
                    Self.logger.notice("Piece \(next, privacy: .public) read ahead stopped after \(Self.milliseconds(since: began), privacy: .public) ms: \(gaveWay.wanted.map { "the player asked for piece \($0)" } ?? "a jump is being prepared", privacy: .public)")
                    return
                } catch {
                    return
                }
            }
        }
    }

    /// The last piece a session of sound only reads ahead to after the player asked for piece `number`: about ``soundLookahead`` seconds
    /// after it, at most 16 pieces, and never more than ``soundLookahead`` seconds past the film's `playhead` when the controller told it.
    /// The sound player asks well ahead on its own, and every piece of sound means reading the whole stream around it, picture
    /// included: counted from the requests alone, the read-ahead ran minutes ahead of the film (2026-11-19, Lost in Translation from
    /// the share: 18 MB/s of distinct reads for a 5 MB/s film; on the iPad, over Eiga's own server connection, the picture then lagged).
    /// `nil`: nothing to read ahead.
    static func soundReadAheadEnd(after number: Int, segments: [SegmentPlan.Segment], playhead: Double?,
                                  lookahead: Double = soundLookahead) -> Int? {
        guard number + 1 < segments.count else { return nil }
        var last = number + 1
        var covered = segments[last].duration
        while last + 1 < segments.count, covered < lookahead, last - number < 16 {
            last += 1
            covered += segments[last].duration
        }
        if let playhead, playhead.isFinite {
            while last > number, segments[last].start > playhead + lookahead { last -= 1 }
        }
        return last > number ? last : nil
    }

    /// The sound's read-ahead for a film of `byteRate` bytes a second whose readers share `room` bytes: the time those bytes last,
    /// less one piece (the sound reads whole pieces, the picture a little ahead of the playhead), between ``shortestSoundLead`` and
    /// ``soundLookahead``. Lost in Translation (5.6 MB/s) in 72 MB: about 7 s; a DVD (1 MB/s): 30 s.
    static func soundLead(byteRate: Double, room: Int64, piece: Double = 6) -> Double {
        guard byteRate > 0, byteRate.isFinite else { return soundLookahead }
        return min(soundLookahead, max(shortestSoundLead, Double(room) / byteRate - piece))
    }

    /// Logs how long a piece took to build: the first ones after the opening, the first after a jump, and any slow one
    /// (over a second), with the link speed. Call on `queue`.
    private static func milliseconds(since began: DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1_000_000)
    }

    private func noteBuilt(_ number: Int, since began: DispatchTime, asked: Bool, why: String = "") {
        let milliseconds = Self.milliseconds(since: began)
        let jumped = lastBuilt.map { number != $0 + 1 } ?? false
        defer { lastBuilt = number; builtCount += 1 }
        guard builtCount < 3 || jumped || milliseconds > 1000 else { return }
        let segment = plan.segments[number]
        let speed = linkRate.map { String(format: ", link %.1f MB/s", $0 / 1e6) } ?? ""
        Self.logger.notice("Piece \(number, privacy: .public) (\(Int(segment.start), privacy: .public) s, \(String(format: "%.1f", segment.duration), privacy: .public) s long) built in \(milliseconds, privacy: .public) ms\(asked ? "" : " ahead", privacy: .public)\(jumped ? " after a jump" : "", privacy: .public)\(why, privacy: .public)\(speed, privacy: .public)")
    }

    /// One segment of audio from a separate file: the packets whose (delayed) time falls in the segment, converted if
    /// need be, written at their own timestamps plus the delay. Call on `queue`.
    private func buildExternalAudio(_ id: Int, source: ExternalAudioSource, output: Output, number: Int) throws -> Data {
        let segment = plan.segments[number]
        let reader = source.reader
        let base = reader.timeBase(source.stream)
        let windowStart = segment.start - source.delay          // the file's own time that lands at the segment's start
        let windowEnd = segment.end - source.delay
        let isLast = number == plan.segments.count - 1
        let from = windowStart - output.prerollSeconds
        if number == 0 || from <= 0 { try reader.rewind() } else { try reader.seek(stream: source.stream, to: base.ticks(seconds: from)) }

        var packets: [MediaPacket] = [], preroll: [MediaPacket] = []
        while let packet = try reader.next() {
            if cancellation.isCancelled { throw MediaError.cancelled }
            guard packet.stream == source.stream else { continue }
            let seconds = base.seconds(packet.pts)
            if seconds >= windowEnd, !isLast { break }
            // A negative delay moves the start of the file before the start of the video: that part is dropped.
            if number == 0, seconds + base.seconds(max(packet.duration, 0)) + source.delay + mediaShift <= 0 { continue }
            if seconds < windowStart, number > 0 {
                if output.prerollSeconds > 0, seconds >= from { preroll.append(packet) }
                continue
            }
            packets.append(packet)
        }

        let sequence = UInt32(number + 1)
        var data: Data
        if let transcoder = output.transcoder, !packets.isEmpty {
            let encoded = try transcoder.transcode(packets, preroll: preroll, stream: source.stream)
            data = output.writer.fragment(sequence: sequence, packets: encoded) ?? output.writer.emptyFragment(sequence: sequence, atSeconds: segment.start)
        } else {
            data = output.writer.fragment(sequence: sequence, packets: packets) ?? output.writer.emptyFragment(sequence: sequence, atSeconds: segment.start)
        }
        store(CacheKey(stream: id, segment: number), data)
        return data
    }

    // MARK: Windows

    /// Reads the packets of one segment for every output and stores the finished fragments. A build `ahead` of the player
    /// throws ``GaveWay`` when a request waits for another piece that is not built and none for this one; a build for a request
    /// (`abandoned` given) throws it when that request's client hung up and no other request wants this piece. Call on `queue`.
    private func buildWindow(_ number: Int, ahead: Bool = false, abandoned: (@Sendable () -> Bool)? = nil,
                             superseded: (@Sendable () -> Bool)? = nil) throws {
        let segment = plan.segments[number]
        let seekStream = videoIndex ?? audioIndices[0]
        let seekBase = reader.timeBase(seekStream)
        // Audio from separate files has its own reader and is built when asked for; a window of this file is not its business.
        // Copies through the sound processor take their packets from the track they copy (below).
        let mainOutputs = outputs.filter { externalAudio[$0.key] == nil && $0.value.copySlot == nil }
        func prerollWindow(_ stream: Int) -> Double { prerollWindows[stream] ?? outputs[stream]?.prerollSeconds ?? 0 }
        let maxPreroll = mainOutputs.keys.map(prerollWindow).max() ?? 0
        // The pre-roll of every stateful sound track from the window before, when all of them are in memory.
        var storedPreroll: [Int: [MediaPacket]]?
        if number > 0, maxPreroll > 0 {
            var found: [Int: [MediaPacket]] = [:]
            for stream in mainOutputs.keys where prerollWindow(stream) > 0 {
                guard let before = pendingTranscodes[CacheKey(stream: stream, segment: number - 1)] else { found = [:]; break }
                let base = reader.timeBase(stream)
                let window = prerollWindow(stream)
                found[stream] = before.packets.filter { base.seconds($0.pts) >= segment.start - window }
            }
            if !found.isEmpty { storedPreroll = found }
        }
        if number == 0 {
            try reader.rewind()
        } else {
            // A stateful audio decoder needs to hear a little before the segment (``AudioTranscoder/prerollSeconds(_:)``). When the
            // window before was read (playing on), its packets are in memory and give that; the read starts at the piece. Otherwise
            // from the keyframe at or before (start - pre-roll), but only one close before: with a video keyframe every 10 s (Lawrence
            // of Arabia) that read the whole piece before again for a tenth of a second of DTS, every piece twice over the network
            // (3 to 5 s a piece, the player stalling; the app's owner, 2026-11-17). Farther than that, the decoder starts cold on
            // that one piece (after a jump), a few milliseconds of warm-up. Video packets before the segment keyframe are skipped below.
            var from = segment.start
            if maxPreroll > 0, storedPreroll == nil {
                let wanted = segment.start - maxPreroll
                if videoIndex == nil {
                    from = wanted                                  // sound only: a seek lands right there
                } else if let keyframe = videoKeyframes.last(where: { $0 <= wanted }), wanted - keyframe <= Self.prerollReach {
                    from = keyframe
                }
            }
            // Transport and program streams are sought by decode time: start a few frames early (the reordering depth), or the
            // seek lands just after the piece's own keyframe and the piece starts at the next one, a GOP late (2026-11-08: Blu-ray
            // extras lost 0.6 s per piece and their open GOPs became undecodable). Frames before the keyframe are skipped below.
            if (reader as? PacketReader)?.seeksByDecodeTime == true, let reorder, let video = videoIndex {
                from -= reader.timeBase(video).seconds(Int64(reorder.delay + 2) * max(reorder.frameTicks, 1))
            }
            if from <= 0 { try reader.rewind() } else { try reader.seek(stream: seekStream, to: seekBase.ticks(seconds: from)) }
        }

        var packets: [Int: [MediaPacket]] = [:]
        var prerollPackets: [Int: [MediaPacket]] = [:]
        var overlayEvents: [Int: [OverlayEvent]] = [:]
        let overlayStreams = overlayFeed?.streams ?? []
        var videoStarted = videoIndex == nil
        var videoDone = videoIndex == nil
        var audioDone = Set<Int>()
        let videoStartTicks = videoIndex.map { reader.timeBase($0).ticks(seconds: segment.start) }
        let isLast = number == plan.segments.count - 1
        var read = 0
        var lastSeconds: Double?
        var finished = false

        while !(videoDone && audioDone.count == audioIndices.count) {
            if cancellation.isCancelled { throw MediaError.cancelled }
            // Every 16 packets (a fraction of a second over a network): whether the player still wants this piece.
            if read % 16 == 0 {
                if ahead, let wanted = requestWaiting(besides: number) { throw GaveWay(wanted: wanted) }
                if let abandoned, abandoned(), let wanted = pieceWantedInstead(of: number) { throw GaveWay(wanted: wanted) }
                if let superseded, superseded() { throw GaveWay(wanted: nil) }
            }
            read += 1
            guard let packet = try reader.next() else { finished = true; break }
            if overlayStreams.contains(packet.stream) {
                let base = reader.timeBase(packet.stream)
                overlayEvents[packet.stream, default: []].append(
                    OverlayEvent(data: packet.data, start: base.seconds(packet.pts), duration: base.seconds(max(packet.duration, 0))))
            }
            if subtitleCodecs[packet.stream] != nil { record(subtitle: packet); continue }
            guard outputs[packet.stream] != nil else { continue }
            let seconds = reader.timeBase(packet.stream).seconds(packet.pts)
            lastSeconds = max(lastSeconds ?? seconds, seconds + reader.timeBase(packet.stream).seconds(max(packet.duration, 0)))

            if packet.stream == videoIndex {
                if !videoStarted {
                    guard packet.isKeyframe, packet.pts >= (number == 0 ? Int64.min : videoStartTicks! - 1) else { continue }
                    // The first keyframe is already the next piece's start (a GOP longer than this piece, possible on a time
                    // grid): this piece has no video of its own, rather than a copy of the next one's.
                    if !isLast, number > 0, seconds >= segment.end - 0.0005 { videoDone = true; continue }
                    videoStarted = true
                } else if packet.isKeyframe, !isLast, seconds >= segment.end - 0.0005 {
                    videoDone = true
                    continue
                }
                if !videoDone { packets[packet.stream, default: []].append(packet) }
            } else {
                if seconds < segment.start && number > 0 {
                    // Warm-up audio for a stateful decoder: the packets just before the segment, in order (unless they are in memory).
                    let window = prerollWindow(packet.stream)
                    if storedPreroll == nil, window > 0, seconds >= segment.start - window { prerollPackets[packet.stream, default: []].append(packet) }
                    continue
                }
                if seconds >= segment.end && !isLast { audioDone.insert(packet.stream); continue }
                if !audioDone.contains(packet.stream) { packets[packet.stream, default: []].append(packet) }
            }
        }

        // A play list of several files has its own rules for a part that is missing.
        if timeline == nil, let planned = plan.segments.last?.end {
            reach.withLock { $0.note(last: lastSeconds.map { $0 + mediaShift }, finished: finished, windowStart: segment.start + mediaShift, planned: planned + mediaShift) }
        }
        if let videoIndex, let reorder, var video = packets[videoIndex] {
            reorder.repair(&video)
            packets[videoIndex] = video
        }
        if let storedPreroll { prerollPackets = storedPreroll }

        subtitleWindows.insert(number)
        overlayFeed?.record(window: number, events: overlayEvents)
        if let soundPrintFeed, let sound = packets[soundPrintFeed.stream] {
            soundPrintFeed.take(sound, window: segment.start..<max(segment.start, segment.end))
        }
        for (stream, output) in mainOutputs {
            let list = packets[stream] ?? []
            let key = CacheKey(stream: stream, segment: number)
            // A converted track's packets, and those of a track with copies through the processor, stay to be converted when asked.
            if output.transcoder != nil || copies[stream] != nil, !list.isEmpty {
                let pending = PendingTranscode(packets: list, preroll: prerollPackets[stream] ?? [])
                pendingBytes += pending.bytes - (pendingTranscodes[key]?.bytes ?? 0)
                pendingTranscodes[key] = pending
                if output.transcoder != nil { continue }
            }
            let data = output.writer.fragment(sequence: UInt32(number + 1), packets: list)
                ?? output.writer.emptyFragment(sequence: UInt32(number + 1), atSeconds: segment.start)
            store(key, data)
        }
        trimPendingTranscodes(keeping: number)
    }

    /// Keeps the stored sound packets under their budget: the windows farthest from where the player plays go first (a window behind
    /// it counts twice its distance: ahead is what plays next), never the window just read. It was the piece asked for last, which is
    /// well ahead of the playhead, so the sound around the playhead, the part a switch of track needs, was dropped first and a switch
    /// read the file again (the app's owner, 2026-11-17: "it still loads the sound as if it never loaded before"). Call on `queue`.
    private func trimPendingTranscodes(keeping number: Int) {
        guard pendingBytes > Self.soundPacketBudget else { return }
        let anchor = playheadPiece() ?? fragments.withLock { $0.focus }
        func distance(_ segment: Int) -> Int { segment < anchor ? (anchor - segment) * 2 : segment - anchor }
        let victims = pendingTranscodes.keys.filter { $0.segment != number }.sorted { a, b in
            let da = distance(a.segment), db = distance(b.segment)
            return da != db ? da > db : a.segment < b.segment
        }
        for key in victims {
            guard pendingBytes > Self.soundPacketBudget else { break }
            if let removed = pendingTranscodes.removeValue(forKey: key) { pendingBytes -= removed.bytes }
        }
    }

    /// The finished fragment for a track and segment: from the cache, or transcoded now from the stored packets (which stay, for a
    /// later switch back or a fragment that left the cache).
    private func fragment(for key: CacheKey) throws -> Data? {
        if let hit = touch(key) { return hit }
        guard let output = outputs[key.stream], let transcoder = output.transcoder,
              let pending = pendingTranscodes[pendingKey(key)] else { return nil }
        let began = DispatchTime.now()
        let encoded = try transcoder.transcode(pending.packets, preroll: pending.preroll, stream: key.stream)
        transcodeCount += 1
        let took = Self.milliseconds(since: began)
        let seconds = plan.segments[key.segment].duration
        if took > 300 {
            Self.logger.notice("Sound of piece \(key.segment, privacy: .public), track \(key.stream, privacy: .public): \(seconds, format: .fixed(precision: 1), privacy: .public) s converted in \(took, privacy: .public) ms")
        } else {
            Self.logger.info("Sound of piece \(key.segment, privacy: .public), track \(key.stream, privacy: .public): \(seconds, format: .fixed(precision: 1), privacy: .public) s converted in \(took, privacy: .public) ms")
        }
        let data = output.writer.fragment(sequence: UInt32(key.segment + 1), packets: encoded)
            ?? output.writer.emptyFragment(sequence: UInt32(key.segment + 1), atSeconds: plan.segments[key.segment].start)
        store(key, data)
        return data
    }

    private func touch(_ key: CacheKey) -> Data? {
        fragments.withLock { $0.fetch(key) }
    }

    private func store(_ key: CacheKey, _ data: Data) {
        let budget = cacheBudget
        fragments.withLock { $0.insert(key, data, budget: budget, audioBudget: Self.audioBudget) }
    }

    /// The memory for sound fragments of every track (a 10 s piece of AC-3 is under 1 MB): about 30 pieces of one track.
    private static let audioBudget = 24 * 1024 * 1024

    /// The requests still waiting for piece `number` whose clients have not hung up.
    private func liveWaiters(for number: Int) -> Int {
        let waiters = waiting.withLock { Array($0.entries.values) }
        return waiters.filter { $0.key.segment == number && !$0.abandoned() }.count
    }

    /// The piece a waiting request wants when nobody waits for `number` and its fragment is not built, even if it only needs
    /// converting from stored packets: a read-ahead build gives way to it. (A switch of sound track asks for the new track's pieces
    /// around the playhead, all in memory; it waited for the read-ahead's whole piece of the old track.) Call on `queue`.
    private func requestWaiting(besides number: Int) -> Int? {
        let waiters = waiting.withLock { Array($0.entries.values) }.filter { !$0.abandoned() }
        guard !waiters.contains(where: { $0.key.segment == number }) else { return nil }
        return waiters.first { waiter in fragments.withLock { $0.entries[waiter.key] == nil } }?.key.segment
    }

    /// The piece a waiting request wants when nobody waits for `number` and that piece is neither built nor waiting to be
    /// transcoded (the player jumped): a read-ahead build of `number` stops for it. Call on `queue`.
    private func pieceWantedInstead(of number: Int) -> Int? {
        let waiters = waiting.withLock { Array($0.entries.values) }.filter { !$0.abandoned() }
        guard !waiters.isEmpty, !waiters.contains(where: { $0.key.segment == number }) else { return nil }
        for waiter in waiters where pendingTranscodes[pendingKey(waiter.key)] == nil {
            if fragments.withLock({ $0.entries[waiter.key] == nil }) { return waiter.key.segment }
        }
        return nil
    }

    // MARK: Playlists

    private func master() -> String {
        let video = videoIndex.flatMap { outputs[$0] }.flatMap { output -> HLSPlaylists.VideoRendition? in
            guard let details = output.track.video else { return nil }
            var codecs = output.codecs
            var supplemental: String?
            let range: String?
            switch details.hdr {
            case .hdr10: range = "PQ"
            case .hlg: range = "HLG"
            case .sdr: range = nil
            case .dolbyVision(let profile, let level, let compatibility):
                // Dolby Vision through Apple (owner, 2026-11-12; before this it was declared as SDR): profile 5 is declared as
                // `dvh1`, profile 8 as its base layer plus SUPPLEMENTAL-CODECS (Apple's HLS authoring specification), when the
                // device decodes Dolby Vision (the init segment then carries `dvcC`/`dvvC`). The range is the base layer's:
                // HLG for compatibility 4, SDR for 2, PQ otherwise (profile 5, HDR10-compatible 1, and 6 in profile 7).
                if compatibility == 4 { range = "HLG" } else if compatibility == 2 { range = nil } else { range = "PQ" }
                if AppleDecoding.decodesDolbyVision, output.track.codec.name == "hevc" {
                    let levelText = String(format: "%02d", level)
                    if profile == 5 { codecs = "dvh1.05.\(levelText)" }
                    if profile == 8, compatibility == 1 { supplemental = "dvh1.08.\(levelText)/db1p" }
                    if profile == 8, compatibility == 4 { supplemental = "dvh1.08.\(levelText)/db4h" }
                }
            }
            let fileBits = info.fileSize.map { Double($0) * 8 / max(plan.totalDuration, 1) }
            let average = output.track.bitrate.map(Double.init) ?? info.bitrate.map(Double.init) ?? fileBits ?? 4_000_000
            // HLS's BANDWIDTH is the peak: the densest piece by the index's byte positions (a tenth more for rounding), else twice the
            // average, never under the average (it was the average, and AVPlayer logged "Segment exceeds specified bandwidth", -12318).
            let peak = max(plan.peakBytesPerSecond.map { $0 * 8 * 1.1 } ?? average * 2, average)
            return HLSPlaylists.VideoRendition(codecs: codecs, width: details.width, height: details.height,
                                               frameRate: details.frameRate, range: range, bandwidth: max(Int(peak), 1),
                                               averageBandwidth: max(Int(average), 1), supplementalCodecs: supplemental)
        }
        let defaultID = audioIndices.first { outputs[$0]?.track.isDefault == true } ?? audioIndices.first
        // With the sound through the processor from the start, the default track's copy is the default rendition.
        let copySlot = defaultCopySlot.withLock { $0 }
        let defaultCopy = defaultID.flatMap { id in copySlot.flatMap { soundCopy(of: id, slot: $0) } }
        let audio = audioIndices.compactMap { id -> HLSPlaylists.AudioRendition? in
            guard let output = outputs[id] else { return nil }
            let language = output.track.language?.maximalIdentifier.split(separator: "-").first.map(String.init)
            let name = audioNames[id] ?? "Audio \(id)"
            return HLSPlaylists.AudioRendition(id: id, name: name, language: output.track.language?.minimalIdentifier ?? language,
                                               channels: output.track.audio?.channels ?? 2, codecs: output.codecs,
                                               isDefault: id == defaultID && defaultCopy == nil,
                                               isAudioDescription: output.track.isAudioDescription == true)
        }
        let externalRenditions = externalAudioIDs.compactMap { id -> HLSPlaylists.AudioRendition? in
            guard let output = outputs[id] else { return nil }
            return HLSPlaylists.AudioRendition(id: id, name: audioNames[id] ?? "Audio \(id)", language: output.track.language?.minimalIdentifier,
                                               channels: max(output.track.audio?.channels ?? 2, 1), codecs: output.codecs, isDefault: false)
        }
        // The copies through the processor: never chosen by the player itself, only by the host (``PlaybackSession``).
        let copyRenditions = (audioIndices + externalAudioIDs).flatMap { source -> [HLSPlaylists.AudioRendition] in
            guard let original = outputs[source], let ids = copies[source] else { return [] }
            return ids.enumerated().compactMap { slot, id in
                guard let output = outputs[id] else { return nil }
                let name = HLSPlaylists.soundCopyName(audioNames[source] ?? "Audio \(source)", slot: slot)
                return HLSPlaylists.AudioRendition(id: id, name: name, language: original.track.language?.minimalIdentifier,
                                                   channels: max(original.track.audio?.channels ?? 2, 1), codecs: output.codecs,
                                                   isDefault: id == defaultCopy, autoselect: id == defaultCopy,
                                                   isAudioDescription: original.track.isAudioDescription == true)
            }
        }
        let subtitles = subtitleTracks.map { track -> HLSPlaylists.SubtitleRendition in
            let language = track.language?.minimalIdentifier
            let name = subtitleNames[track.id] ?? "Subtitles \(track.id)"
            return HLSPlaylists.SubtitleRendition(id: track.id, name: name, language: language, isDefault: track.isDefault,
                                                  isForced: track.isForced, isHearingImpaired: track.isHearingImpaired)
        }
        return HLSPlaylists.master(video: video, audio: audio + externalRenditions + copyRenditions, subtitles: subtitles, videoPlaylist: "video.m3u8",
                                   audioPlaylist: { "audio-\($0).m3u8" }, subtitlePlaylist: { "subs-\($0).m3u8" })
    }

    private func mediaPlaylist(stream: Int) -> String {
        if stream == videoIndex {
            return HLSPlaylists.media(plan: plan, initURI: "video-init.mp4", segmentURI: { "video-\($0).m4s" })
        }
        var gaps = Set<Int>()
        let source = outputs[stream]?.source ?? stream               // a copy has the gaps of the track it copies
        if let timeline, stream != videoIndex, externalAudio[source] == nil {
            // A part of the play list from a file without this audio has no media for it: say so.
            let covered = timeline.coverage(of: source)
            for segment in plan.segments where !covered.contains(where: { $0.lowerBound < segment.end - 0.001 && $0.upperBound > segment.start + 0.001 }) {
                gaps.insert(segment.index)
            }
        }
        if let external = externalAudio[source] {
            // Segments the file does not reach hold no media; say so instead of serving empty fragments.
            let covered = (external.delay + external.start)...(external.delay + external.end)
            for segment in plan.segments where !(segment.start < covered.upperBound && segment.end > covered.lowerBound) { gaps.insert(segment.index) }
        }
        return HLSPlaylists.media(plan: plan, initURI: "audio-\(stream)-init.mp4", gaps: gaps, segmentURI: { "audio-\(stream)-\($0).m4s" })
    }
}

extension FragmentWriter {
    /// A valid fragment with no samples, for a time range in which the track has none.
    func emptyFragment(sequence: UInt32, atSeconds seconds: Double) -> Data {
        var writer = ByteWriter()
        let decodeTime = UInt64(max(seconds, 0) * Double(timescale))
        writer.box("moof") { moof in
            moof.box("mfhd") { box in box.u32(0); box.u32(sequence) }
            moof.box("traf") { traf in
                traf.box("tfhd") { box in box.u32(0x0002_0000); box.u32(trackID) }
                traf.box("tfdt") { box in box.u32(0x0100_0000); box.u64(decodeTime) }
            }
        }
        writer.u32(8)
        writer.fourCC("mdat")
        return writer.data
    }
}

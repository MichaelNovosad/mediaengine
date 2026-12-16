internal import FFmpegLGPL
import Foundation
import Synchronization

extension PlaybackSession {
    /// Whether the film can be saved as an MP4 file that Photos, QuickTime, Messages and other apps play
    /// (``makeMP4Copy(at:audio:subtitles:progress:)``): the system decodes its picture, so it goes into the file as it is. Not a film whose
    /// chapters are a play list of several files.
    public var canMakeMP4Copy: Bool { info.orderedChapters == nil && ServedTracks(info: info).video != nil }

    /// Whether a track can go into the copy: the film's own sound tracks the player plays, and subtitles with text (an added file too).
    public func canCopyToMP4(_ choice: TrackChoice) -> Bool {
        guard canMakeMP4Copy else { return false }
        switch choice.kind {
        case .audio: return ServedTracks(info: info).audio.contains { $0.id == choice.id }
        case .subtitle: return canReadLines(of: choice)
        }
    }

    /// Saves the film as an MP4 file: the picture as it is, without encoding it again; sound the system plays (AAC, AC-3, E-AC-3, MP3, ALAC)
    /// as it is, other sound (FLAC, Opus, DTS ...) as Apple Lossless, as the player converts it; subtitles as plain text tracks;
    /// the title, the languages and the chapters.
    ///
    /// The whole film is read once, so it takes about as long as copying the file does, and a film on a server crosses the network. Playback
    /// can go on meanwhile. Lossless sound makes the copy bigger than the film when the source was DTS or Opus.
    /// - Parameters:
    ///   - url: The file to make. Nothing may be there yet; a copy that fails or is cancelled leaves nothing behind.
    ///   - audio: The sound tracks, the first one chosen by default (``canCopyToMP4(_:)``).
    ///   - subtitles: The subtitle tracks.
    ///   - progress: 0 to 1, on a background thread. Cancelling the task stops the copy.
    /// - Throws: `POSIXError` when the file cannot be written (no space left, for example), else ``MediaError``.
    public func makeMP4Copy(at url: URL, audio: [TrackChoice], subtitles: [TrackChoice] = [], progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let video = ServedTracks(info: info).video, (audio + subtitles).allSatisfy(canCopyToMP4) else {
            throw MediaError.unsupported(detail: "this film or one of the tracks cannot go into an MP4 file")
        }
        let treatments = Dictionary(uniqueKeysWithValues: info.playbackPlan.tracks.map { ($0.trackID, $0.treatment) })
        let files = externalSubtitles
        let film = MP4CopyWriter.Film(
            video: video.id,
            audio: audio.map { .init(id: $0.id, language: $0.language, title: $0.title, isConverted: treatments[$0.id] != .passthrough, codec: "") },
            subtitles: subtitles.map { choice in
                .init(id: choice.id, language: choice.language, title: choice.title, isConverted: true,
                      codec: info.tracks.first { $0.id == choice.id }?.codec.name ?? "",
                      cues: choice.isExternal ? files[choice.id - ServedTracks.externalSubtitleBase].shiftedCues : nil)
            },
            title: info.title, chapters: info.chapters, duration: info.duration)
        let source = source.byteSource
        let flag = CancellationFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try MP4CopyWriter.write(film, from: source, to: url, cancellation: flag, progress: progress) })
                }
            }
        } onCancel: { flag.cancel() }
    }
}

/// Reads a film through once and writes its chosen tracks into one MP4 file with FFmpeg's muxer.
enum MP4CopyWriter {
    struct TrackCopy: Sendable {
        var id: Int
        var language: Locale.Language?
        var title: String?
        var isConverted: Bool
        var codec: String
        /// The lines of an added subtitle file.
        var cues: [SubtitleCue]?
    }

    struct Film: Sendable {
        var video: Int
        var audio: [TrackCopy]
        var subtitles: [TrackCopy]
        var title: String?
        var chapters: [Chapter]
        var duration: TimeInterval?
    }

    /// Sound is converted in stretches this long, so that it lies near its picture in the file.
    private static let stretch = 3.0
    /// How far behind the picture a subtitle track is written: a file stores lines near the time they start, not exactly in order.
    private static let subtitleDelay: Int64 = 5_000

    /// Blocks: call it on a thread of its own.
    static func write(_ film: Film, from source: any ByteSource, to url: URL, cancellation: CancellationFlag, progress: (@Sendable (Double) -> Void)? = nil) throws {
        let reader = try PacketReader(source: source, cancellation: cancellation, durationHint: film.duration)
        let own = film.subtitles.filter { $0.cues == nil }
        let streams = [film.video] + film.audio.map(\.id) + own.map(\.id)
        reader.limit(to: Set(streams))
        // The first group of pictures tells how far the film's pictures are reordered; AC-3 describes itself in its first frames.
        var held: [MediaPacket] = [], opening: [MediaPacket] = []
        while held.count < 4_000, let packet = try reader.next() {
            held.append(packet)
            guard packet.stream == film.video else { continue }
            if packet.isKeyframe, !opening.isEmpty { break }
            if packet.isKeyframe || !opening.isEmpty { opening.append(packet) }
        }
        if cancellation.isCancelled { throw MediaError.cancelled }
        guard !opening.isEmpty else { throw MediaError.corrupt(detail: "no picture to copy") }
        if let missing = streams.first(where: { !reader.hasStream($0) }) {
            throw MediaError.corrupt(detail: "track \(missing) is not in the file when it is opened again")
        }

        let file = try MP4File(url: url)
        do {
            try Copying(film, reader: reader, file: file, opening: opening).run(held, cancellation: cancellation, progress: progress)
        } catch {
            file.discard()
            throw error
        }
    }

    private final class Copying {
        private struct Sound {
            let output: Int32
            let base: Rational
            let parameters: UnsafeMutablePointer<AVCodecParameters>
            let rate: Int64
            var end = Int64.min                                 // where the sound written so far ends, in samples
            let converter: AudioTranscoder?
            let warmUp: Double
            var waiting: [MediaPacket] = []
            var before: [MediaPacket] = []
        }

        private struct Text {
            let output: Int32
            let codec: String
            var lines = TimedTextTrack()
        }

        private let film: Film
        private let reader: PacketReader
        private let file: MP4File
        private let videoBase: Rational
        private let videoOutput: Int32
        private let takesStartCodes: Bool
        private var clock: DecodeClock
        private var started = false
        private var sounds: [Int: Sound] = [:]
        private var texts: [Int: Text] = [:]

        init(_ film: Film, reader: PacketReader, file: MP4File, opening: [MediaPacket]) throws {
            self.film = film
            self.reader = reader
            self.file = file
            let parameters = reader.parameters(film.video)
            videoBase = reader.timeBase(film.video)
            clock = DecodeClock(opening: opening, declaredDelay: Int(parameters.pointee.video_delay), isMatroska: reader.isMatroska)
            takesStartCodes = AnnexB.codec(for: parameters) != nil
            videoOutput = try file.addStream(parameters, timeBase: videoBase, aspect: reader.stream(film.video).pointee.sample_aspect_ratio)
            for (index, track) in film.audio.enumerated() {
                let base = reader.timeBase(track.id), source = reader.parameters(track.id)
                // The encoder's usual level, also for sound that was lossy: a file to share should be small, and there is time.
                let converter = track.isConverted ? try AudioTranscoder(parameters: source, sourceTimeBase: base, level: 2) : nil
                let encoded = try converter?.makeEncodedParameters()
                defer { var pointer = encoded; avcodec_parameters_free(&pointer) }
                let rate = Int64(converter?.sampleRate ?? Int(source.pointee.sample_rate))
                guard rate > 0 else { throw MediaError.corrupt(detail: "sound without a sample rate") }
                let output = try file.addStream(encoded ?? source, timeBase: Rational(num: 1, den: rate), language: track.language, title: track.title, isDefault: index == 0)
                sounds[track.id] = Sound(output: output, base: base, parameters: source, rate: rate, converter: converter,
                                         warmUp: track.isConverted ? AudioTranscoder.prerollSeconds(String(cString: avcodec_get_name(source.pointee.codec_id))) : 0)
            }
            for track in film.subtitles {
                var text = Text(output: try file.addSubtitles(width: parameters.pointee.width, height: parameters.pointee.height, language: track.language, title: track.title), codec: track.codec)
                track.cues?.sorted { $0.start < $1.start }.forEach { text.lines.add($0) }
                texts[track.id] = text
            }
            file.describe(title: film.title, chapters: film.chapters)
            try file.begin()
        }

        func run(_ held: [MediaPacket], cancellation: CancellationFlag, progress: (@Sendable (Double) -> Void)?) throws {
            var reported = 0.0
            func copy(_ packet: MediaPacket) throws {
                if cancellation.isCancelled { throw MediaError.cancelled }
                guard try take(packet), let progress, let duration = film.duration, duration > 0 else { return }
                let done = min(videoBase.seconds(packet.pts) / duration, 1)
                if done - reported >= 0.005 { reported = done; progress(done) }
            }
            for packet in held { try copy(packet) }
            while let packet = try reader.next() { try copy(packet) }
            if cancellation.isCancelled { throw MediaError.cancelled }
            for track in film.audio { try convert(track.id) }
            for track in film.subtitles { try writeText(track.id, until: .max) }
            try file.finish()
            progress?(1)
        }

        /// Whether it was a picture.
        private func take(_ packet: MediaPacket) throws -> Bool {
            if packet.stream == film.video {
                guard started || packet.isKeyframe else { return false }
                started = true
                var picture = packet
                clock.stamp(&picture)
                if takesStartCodes { picture.data = AnnexB.withStartCodes(picture.data) }
                try file.write(picture, to: videoOutput, base: videoBase)
                let time = Int64(videoBase.seconds(picture.dts) * 1000)
                for id in texts.keys { try writeText(id, until: time - subtitleDelay) }
                return true
            }
            if let sound = sounds[packet.stream] {
                if sound.converter == nil {
                    try writeSound(packet, id: packet.stream)
                } else {
                    sounds[packet.stream]?.waiting.append(packet)
                    if let from = sound.waiting.first?.pts, sound.base.seconds(packet.pts - from) >= stretch { try convert(packet.stream) }
                }
            } else if let text = texts[packet.stream] {
                let base = reader.timeBase(packet.stream)
                if let cue = SubtitleText.cue(codec: text.codec, data: packet.data, start: base.seconds(packet.pts), duration: base.seconds(packet.duration)) {
                    texts[packet.stream]?.lines.add(cue)
                }
            }
            return false
        }

        /// Sound as it is in the file. Matroska rounds times to a millisecond: frames that follow one another are put back to back, by their
        /// number of samples.
        private func writeSound(_ packet: MediaPacket, id: Int) throws {
            guard var sound = sounds[id] else { return }
            let samples = Rational(num: 1, den: sound.rate)
            let length = max(Int64(av_get_audio_frame_duration2(sound.parameters, Int32(packet.data.count))), 0)
            var moved = packet
            moved.pts = place(sound.base.convert(packet.pts, to: samples), after: sound.end, rate: sound.rate)
            moved.dts = moved.pts
            moved.duration = length > 0 ? length : sound.base.convert(packet.duration, to: samples)
            sound.end = length > 0 ? moved.pts + length : .min
            sounds[id] = sound
            try file.write(moved, to: sound.output, base: samples)
        }

        /// Converts the sound packets that wait.
        private func convert(_ id: Int) throws {
            guard var sound = sounds[id], let converter = sound.converter, !sound.waiting.isEmpty else { return }
            let packets = try converter.transcode(sound.waiting, preroll: sound.before, stream: id)
            if let first = packets.first, let last = packets.last {
                let shift = place(first.pts, after: sound.end, rate: sound.rate) - first.pts
                for packet in packets {
                    var moved = packet
                    moved.pts += shift
                    moved.dts = moved.pts
                    try file.write(moved, to: sound.output, base: converter.outputTimeBase)
                }
                sound.end = last.pts + shift + last.duration
            }
            let recent = sound.before + sound.waiting
            sound.before = sound.warmUp > 0 ? recent.filter { sound.base.seconds(recent[recent.count - 1].pts - $0.pts) < sound.warmUp } : []
            sound.waiting = []
            sounds[id] = sound
        }

        /// Right after the sound before it when the two are less than 3 ms apart, else where the file says.
        private func place(_ time: Int64, after end: Int64, rate: Int64) -> Int64 {
            end != .min && abs(time - end) <= rate * 3 / 1000 ? end : time
        }

        private func writeText(_ id: Int, until time: Int64) throws {
            guard let output = texts[id]?.output, let samples = texts[id]?.lines.samples(until: time) else { return }
            for sample in samples {
                try file.write(MediaPacket(stream: id, data: sample.data, pts: sample.start, dts: sample.start, duration: sample.end - sample.start, isKeyframe: true),
                               to: output, base: Rational(num: 1, den: 1000))
            }
        }
    }
}

/// An MP4 file being written by FFmpeg's muxer.
private final class MP4File {
    private let context: UnsafeMutablePointer<AVFormatContext>
    private let io: UnsafeMutablePointer<AVIOContext>
    private let output: OutputFile
    private let url: URL
    private let packet: UnsafeMutablePointer<AVPacket>
    private var last: [Int32: Int64] = [:]

    init(url: URL) throws {
        self.url = url
        output = try OutputFile(url: url)
        var made: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&made, nil, "mp4", nil) >= 0, let context = made, let packet = av_packet_alloc(), let buffer = av_malloc(1 << 18),
              let io = avio_alloc_context(buffer.assumingMemoryBound(to: UInt8.self), 1 << 18, 1, Unmanaged.passUnretained(output).toOpaque(), nil, outputWrite, outputSeek) else {
            try? FileManager.default.removeItem(at: url)
            throw MediaError.engine(detail: "mp4 muxer unavailable")
        }
        self.context = context
        self.io = io
        self.packet = packet
        context.pointee.pb = io
        context.pointee.flags |= AVFMT_FLAG_CUSTOM_IO | AVFMT_FLAG_BITEXACT         // bitexact: no "made by" tag in the file
    }

    deinit {
        avformat_free_context(context)
        AVIOBridge.free(io)
        var pointer: UnsafeMutablePointer<AVPacket>? = packet
        av_packet_free(&pointer)
    }

    /// Takes the unfinished file away.
    func discard() {
        output.close()
        try? FileManager.default.removeItem(at: url)
    }

    func addStream(_ parameters: UnsafePointer<AVCodecParameters>, timeBase: Rational, aspect: AVRational = AVRational(num: 0, den: 1),
                   language: Locale.Language? = nil, title: String? = nil, isDefault: Bool = true) throws -> Int32 {
        guard let stream = avformat_new_stream(context, nil), avcodec_parameters_copy(stream.pointee.codecpar, parameters) >= 0 else {
            throw MediaError.engine(detail: "could not describe a track of the copy")
        }
        stream.pointee.time_base = timeBase.ffmpeg
        stream.pointee.sample_aspect_ratio = aspect
        stream.pointee.disposition = isDefault ? AV_DISPOSITION_DEFAULT : 0
        if let code = language?.languageCode?.identifier(.alpha3) { av_dict_set(&stream.pointee.metadata, "language", code, 0) }
        if let title { av_dict_set(&stream.pointee.metadata, "title", title, 0) }
        InitSegmentBuilder.describeForApple(stream, of: context)
        return stream.pointee.index
    }

    func addSubtitles(width: Int32, height: Int32, language: Locale.Language?, title: String?) throws -> Int32 {
        guard let parameters = avcodec_parameters_alloc(), let extradata = av_mallocz(TimedTextTrack.description.count + 64) else {   // 64: FFmpeg's input padding
            throw MediaError.engine(detail: "could not describe a track of the copy")
        }
        defer { var pointer: UnsafeMutablePointer<AVCodecParameters>? = parameters; avcodec_parameters_free(&pointer) }
        TimedTextTrack.description.copyBytes(to: UnsafeMutableRawBufferPointer(start: extradata, count: TimedTextTrack.description.count))
        parameters.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        parameters.pointee.codec_id = AV_CODEC_ID_MOV_TEXT
        parameters.pointee.width = width
        parameters.pointee.height = height
        parameters.pointee.extradata = extradata.assumingMemoryBound(to: UInt8.self)
        parameters.pointee.extradata_size = Int32(TimedTextTrack.description.count)
        return try addStream(parameters, timeBase: Rational(num: 1, den: 1000), language: language, title: title, isDefault: false)
    }

    func describe(title: String?, chapters: [Chapter]) {
        if let title { av_dict_set(&context.pointee.metadata, "title", title, 0) }
        let chapters = chapters.filter { $0.end > $0.start }
        guard !chapters.isEmpty, let list = av_calloc(chapters.count, MemoryLayout<UnsafeMutablePointer<AVChapter>?>.stride) else { return }
        let entries = list.assumingMemoryBound(to: UnsafeMutablePointer<AVChapter>?.self)
        var count = 0
        for chapter in chapters {                                                   // freed with the context, as FFmpeg's own are
            guard let entry = av_mallocz(MemoryLayout<AVChapter>.size)?.assumingMemoryBound(to: AVChapter.self) else { break }
            entry.pointee.id = Int64(count + 1)
            entry.pointee.time_base = AVRational(num: 1, den: 1000)
            entry.pointee.start = Int64(chapter.start * 1000)
            entry.pointee.end = Int64(chapter.end * 1000)
            if let title = chapter.title { av_dict_set(&entry.pointee.metadata, "title", title, 0) }
            entries[count] = entry
            count += 1
        }
        context.pointee.chapters = entries
        context.pointee.nb_chapters = UInt32(count)
    }

    func begin() throws { try check(avformat_write_header(context, nil), "header") }

    func write(_ sample: MediaPacket, to stream: Int32, base: Rational) throws {
        guard av_new_packet(packet, Int32(sample.data.count)) >= 0 else { throw MediaError.engine(detail: "no packet") }
        sample.data.copyBytes(to: packet.pointee.data, count: sample.data.count)
        packet.pointee.stream_index = stream
        packet.pointee.pts = sample.pts
        packet.pointee.dts = sample.dts
        packet.pointee.duration = sample.duration
        packet.pointee.flags = sample.isKeyframe ? AV_PKT_FLAG_KEY : 0
        av_packet_rescale_ts(packet, base.ffmpeg, context.pointee.streams[Int(stream)]!.pointee.time_base)
        // The muxer refuses a sample that does not move forward (AC-3 packets of some discs share a time).
        if let last = last[stream], packet.pointee.dts <= last {
            packet.pointee.dts = last + 1
            packet.pointee.pts = max(packet.pointee.pts, last + 1)
        }
        last[stream] = packet.pointee.dts
        let written = av_write_frame(context, packet)
        av_packet_unref(packet)
        try check(written, "sample")
    }

    func finish() throws {
        try check(av_write_trailer(context), "index")
        avio_flush(io)
        output.close()
        try check(0, "end")
    }

    private func check(_ result: Int32, _ what: String) throws {
        if let code = output.failure { throw POSIXError(code) }
        if result < 0 { throw MediaError.engine(detail: "mp4 \(what) failed: \(AVError.describe(result))") }
    }
}

/// The file on disk that FFmpeg writes into. Used from one thread.
private final class OutputFile {
    private var descriptor: Int32
    private(set) var failure: POSIXErrorCode?

    /// Fails when there is a file already.
    init(url: URL) throws {
        descriptor = open(url.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL, 0o644)
        if descriptor < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    deinit { close() }

    func close() {
        if descriptor >= 0, Darwin.close(descriptor) != 0, failure == nil { failure = POSIXErrorCode(rawValue: errno) }
        descriptor = -1
    }

    func write(_ bytes: UnsafePointer<UInt8>, count: Int) -> Int32 {
        var done = 0
        while done < count {
            let written = Darwin.write(descriptor, bytes + done, count - done)
            if written < 0 {
                if errno == EINTR { continue }
                failure = failure ?? POSIXErrorCode(rawValue: errno) ?? .EIO
                return AVError.io
            }
            done += written
        }
        return Int32(count)
    }

    func seek(_ offset: Int64, whence: Int32) -> Int64 {
        if whence & AVSEEK_SIZE != 0 { return -1 }
        return lseek(descriptor, offset, whence & ~AVSEEK_FORCE)
    }
}

private func outputWrite(_ opaque: UnsafeMutableRawPointer?, _ bytes: UnsafePointer<UInt8>?, _ count: Int32) -> Int32 {
    guard let opaque, let bytes else { return AVError.io }
    return Unmanaged<OutputFile>.fromOpaque(opaque).takeUnretainedValue().write(bytes, count: Int(count))
}

private func outputSeek(_ opaque: UnsafeMutableRawPointer?, _ offset: Int64, _ whence: Int32) -> Int64 {
    guard let opaque else { return -1 }
    return Unmanaged<OutputFile>.fromOpaque(opaque).takeUnretainedValue().seek(offset, whence: whence)
}

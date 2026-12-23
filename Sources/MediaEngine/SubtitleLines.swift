import Foundation

/// One line of a subtitle track as text, with its time on the film's timeline (``PlaybackSession/subtitleLines(of:form:progress:)``).
public struct SubtitleLine: Sendable, Equatable {
    public enum Form: Sendable {
        /// Without any styling; a line break in the film is a space. For searching.
        case plain
        /// As a SubRip file has it: line breaks stay, and so do `<i>`, `<b>` and `<u>`. For editing and saving.
        case subRip
    }

    public let start: TimeInterval
    public let end: TimeInterval
    public let text: String

    public init(start: TimeInterval, end: TimeInterval, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

/// A line of speech whose words show one after another, each when it is spoken (``SubtitleRenderer/add(_:)``).
public struct SpokenLine: Sendable, Equatable {
    public struct Word: Sendable, Equatable {
        /// When the word is spoken, in seconds.
        public let start: TimeInterval
        /// The word with the space before or after it: the line is its words put together as they are, so languages written without spaces
        /// come out right.
        public let text: String

        public init(start: TimeInterval, text: String) {
            self.start = start
            self.text = text
        }
    }

    /// The words in the order they are spoken.
    public let words: [Word]
    /// When the whole line goes, in seconds.
    public let end: TimeInterval

    public init(words: [Word], end: TimeInterval) {
        self.words = words
        self.end = end
    }
}

extension PlaybackSession {
    /// Whether a subtitle track's lines can be read as text: every text track and every subtitle file that was added. Not picture tracks
    /// (PGS, VobSub, DVB), and not a file whose chapters are a play list.
    public func canReadLines(of choice: TrackChoice) -> Bool {
        guard choice.kind == .subtitle, !choice.isBitmap else { return false }
        if choice.isExternal { return true }
        guard info.orderedChapters == nil, let track = info.tracks.first(where: { $0.id == choice.id }) else { return false }
        return SubtitleText.canConvert(codec: track.codec.name)
    }

    /// Every line of a subtitle track, in the order of the film, for a host that searches them.
    ///
    /// The lines of an added file are there at once. A Matroska file's own lines are fetched through its index, a few hundred bytes each, also
    /// over a network. Without such an index the whole file is read through, which is done only for a file on this device:
    /// over a network it throws ``MediaError/unsupported(detail:)``.
    /// - Parameters:
    ///   - form: What the text keeps of the film's line breaks and styling.
    ///   - progress: 0 to 1, on a background thread. Cancelling the task stops the reading.
    public func subtitleLines(of choice: TrackChoice, form: SubtitleLine.Form = .plain, progress: (@Sendable (Double) -> Void)? = nil) async throws -> [SubtitleLine] {
        guard canReadLines(of: choice) else { throw MediaError.unsupported(detail: "this subtitle track has no text to read") }
        // The player shows every subtitle, the film's own and added files alike, later by the film's start shift: the lines are given on
        // the player's timeline.
        let shift = playerShift
        if choice.isExternal {
            let files = externalSubtitles, index = choice.id - ServedTracks.externalSubtitleBase
            guard files.indices.contains(index) else { throw MediaError.unsupported(detail: "this subtitle file is not part of the film") }
            return Self.lines(files[index].shiftedCues.map { $0.moved(by: shift) }, form: form)
        }
        guard let codec = info.tracks.first(where: { $0.id == choice.id })?.codec.name else { return [] }
        let source = source.byteSource, stream = choice.id, isMatroska = info.container.kind == .matroska || info.container.kind == .webm
        let flag = CancellationFlag()
        let cues = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[SubtitleCue], any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        if isMatroska, let cues = try Self.indexedCues(source, stream: stream, codec: codec, cancellation: flag, progress: progress) { return cues }
                        guard source is FileByteSource || source is DataByteSource else {
                            throw MediaError.unsupported(detail: "the file has no index of its subtitles, and is not read through over a network")
                        }
                        return try Self.readCues(source, stream: stream, codec: codec, cancellation: flag, progress: progress)
                    })
                }
            }
        } onCancel: { flag.cancel() }
        return Self.lines(cues.map { $0.moved(by: shift) }, form: form)
    }

    /// Lines on the player's timeline, as ``subtitleLines(of:form:progress:)`` gives them, moved to the timeline a subtitle file is read on:
    /// the player shows an added file later by the film's start shift, so a host that writes lines as a file (an edited or translated
    /// track) passes them through this first. Nothing starts before 0.
    public func fileTimes(of lines: [SubtitleLine]) -> [SubtitleLine] {
        let shift = playerShift
        guard shift != 0 else { return lines }
        return lines.map { SubtitleLine(start: max(0, $0.start - shift), end: max(0, $0.end - shift), text: $0.text) }
    }

    /// How much later than its own time the player shows a subtitle (and plays the film's sound): the remuxed film's start shift, 0 for a
    /// film the system plays itself or before the first player item. A file's times, and those of ``soundSample(of:from:duration:)``, are
    /// this much earlier than the player's.
    public var subtitleShift: TimeInterval { playerShift }

    private var playerShift: TimeInterval { state.withLock { $0.remux?.mediaShift } ?? 0 }

    /// The track's cues through a Matroska file's index; `nil` without one.
    static func indexedCues(_ source: any ByteSource, stream: Int, codec: String, cancellation: CancellationFlag,
                            progress: (@Sendable (Double) -> Void)? = nil) throws -> [SubtitleCue]? {
        try MatroskaSubtitleIndex.blocks(of: source, stream: stream, cancellation: cancellation, progress: progress)?.compactMap {
            SubtitleText.cue(codec: codec, data: $0.data, start: $0.start, duration: $0.duration)
        }
    }

    /// The track's cues by reading the file through.
    static func readCues(_ source: any ByteSource, stream: Int, codec: String, cancellation: CancellationFlag,
                         progress: (@Sendable (Double) -> Void)? = nil) throws -> [SubtitleCue] {
        let reader = try PacketReader(source: source, cancellation: cancellation, quick: false)
        guard reader.hasStream(stream) else { throw MediaError.corrupt(detail: "track \(stream) is not in the file when it is opened again") }
        reader.limit(to: [stream])
        let base = reader.timeBase(stream), length = Double(source.length ?? 0)
        var cues: [SubtitleCue] = [], reported = 0.0
        while let packet = try reader.next() {
            if cancellation.isCancelled { throw MediaError.cancelled }
            guard packet.stream == stream else { continue }
            if let cue = SubtitleText.cue(codec: codec, data: packet.data, start: base.seconds(packet.pts), duration: base.seconds(packet.duration)) { cues.append(cue) }
            if let progress, length > 0, packet.position >= 0 {
                let done = min(Double(packet.position) / length, 1)
                if done - reported >= 0.01 { reported = done; progress(done) }
            }
        }
        if cancellation.isCancelled { throw MediaError.cancelled }
        return cues
    }

    /// Cues as plain lines in the order of the film. ASS files often draw one line several times (its outline, its glow, each moving step):
    /// the same words that follow on or overlap are one line.
    static func lines(_ cues: [SubtitleCue], form: SubtitleLine.Form = .plain) -> [SubtitleLine] {
        var lines: [SubtitleLine] = [], latest: [String: Int] = [:]
        for cue in cues.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            let text = form == .plain ? plain(cue.text) : plain(cue.text, keepingLines: true, keepingStyle: true)
            guard !text.isEmpty else { continue }
            if let at = latest[text], cue.start <= lines[at].end + 0.1 {
                lines[at] = SubtitleLine(start: lines[at].start, end: max(lines[at].end, cue.end), text: text)
            } else {
                latest[text] = lines.count
                lines.append(SubtitleLine(start: cue.start, end: cue.end, text: text))
            }
        }
        return lines
    }

    /// A cue's text (escaped, with `<i>`, `<b>`, `<u>` and WebVTT's own tags) as a person reads it.
    /// - Parameters:
    ///   - keepingLines: Keep its line breaks instead of making it one line.
    ///   - keepingStyle: Keep `<i>`, `<b>` and `<u>`.
    static func plain(_ text: String, keepingLines: Bool = false, keepingStyle: Bool = false) -> String {
        var result = "", tag: String?
        for character in text {
            switch character {
            case "<": tag = ""
            case ">" where tag != nil:
                if keepingStyle, let tag, ["i", "b", "u", "/i", "/b", "/u"].contains(tag) { result += "<\(tag)>" }
                tag = nil
            default:
                if tag != nil { tag?.append(character) } else { result.append(character.isNewline && !keepingLines ? " " : character) }
            }
        }
        for (name, character) in [("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&lrm;", ""), ("&rlm;", ""), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: name, with: character)
        }
        func joined(_ line: some StringProtocol) -> String { line.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        return keepingLines ? result.split(whereSeparator: \.isNewline).map(joined).filter { !$0.isEmpty }.joined(separator: "\n") : joined(result)
    }
}

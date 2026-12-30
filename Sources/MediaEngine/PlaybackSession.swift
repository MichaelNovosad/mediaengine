import AVFoundation
import AVKit
import Foundation
import ObjectiveC
import os
import Synchronization

/// Plays a file that AVFoundation cannot open on its own (MKV, WebM, ...) through AVPlayer, so the system
/// player UI, AirPlay, Picture in Picture and HDR keep working.
///
/// ```swift
/// let session = try await PlaybackSession(url: fileURL)   // probes and chooses the best path
/// let item = try await session.makePlayerItem()            // plain AVPlayerItem
/// player.replaceCurrentItem(with: item)                    // AVPlayerViewController / VideoPlayer
/// ```
///
/// The item keeps the session alive; you do not need to hold on to it separately.
public final class PlaybackSession: @unchecked Sendable {
    /// What the engine learned about the file.
    public let info: MediaInfo

    let source: MediaSource
    private let fileURL: URL?
    let cancellation = CancellationFlag()
    struct State {
        var remux: RemuxSession?
        var server: LoopbackServer?
        var externalSubtitles: [SubtitleTrack] = []
        var externalAudio: [AudioTrack] = []
        /// Files that ordered chapters play parts of, by segment identifier, and the folders whose access is kept open.
        var linkedSources: [String: MediaSource] = [:]
        var scopedFolders: [URL] = []
        var incompatible: Set<String> = []
        var isClosed = false
        /// Told how far a read through the file has got (``observePreparation(_:)``).
        var preparation: (@Sendable (Double) -> Void)?
        /// The fonts attached to the file, read once (`startReadingFonts()`).
        var fonts: Task<[(name: String, data: Data)], Never>?
        /// Changes the sound before it is served (``soundProcessor``).
        var soundProcessor: (any SoundProcessor)?
        /// Hears the sound of the pieces playback reads (``soundPrinter``).
        var soundPrinter: SoundPrinter?
        /// Which copies through the processor play (``processesSound``): `nil` while the sound plays as the file has it.
        var soundCopySlot: Int?
        /// Makes the stills of ``previewPicture(at:)``: made at the first call.
        var preview: PreviewMaker?
    }
    let state = Mutex(State())

    /// Changes the sound of the tracks the engine serves (an equalizer, a volume boost): see ``SoundProcessor`` for which tracks it
    /// reaches. Set it before the first player item or controller is made. The engine then serves every track it reaches twice more,
    /// through the processor, beside the track as the file has it: ``processesSound`` says which plays, and
    /// ``applySoundProcessing(_:on:)`` switches the playing item, without touching the picture. A processor whose settings change
    /// (an equalizer the person adjusts) hands out stages with the new settings; that call makes them heard. `nil`, the default,
    /// serves the sound as it is.
    public var soundProcessor: (any SoundProcessor)? {
        get { state.withLock { $0.soundProcessor } }
        set { state.withLock { $0.soundProcessor = newValue } }
    }

    /// Hears the sound playback reads, for a fingerprint of the film's opening and ending (``SoundPrinter``): the pieces of the film the
    /// engine builds for the player give their sound (the default track, if the engine's speech decoders take it) to the printer, decoded on
    /// a queue of their own at utility priority. Nothing more is read from the source, and playback never waits for it. Set it before the
    /// first player item or controller is made. Files the system plays itself are not remuxed, so their sound does not come this way: the
    /// host feeds the printer itself (from an audio tap) if it wants them. `nil`, the default, prints nothing.
    public var soundPrinter: SoundPrinter? {
        get { state.withLock { $0.soundPrinter } }
        set { state.withLock { $0.soundPrinter = newValue } }
    }

    /// Whether the sound plays through ``soundProcessor``. Set before the first player item: the item starts with it (the default
    /// track's processed copy is the playlist's default). Later, ``applySoundProcessing(_:on:)`` changes it on a playing item.
    public var processesSound: Bool {
        get { state.withLock { $0.soundCopySlot != nil } }
        set {
            let slot: Int? = newValue ? 0 : nil
            let remux = state.withLock { state -> RemuxSession? in
                state.soundCopySlot = slot
                return state.remux
            }
            remux?.setDefaultCopySlot(slot)
        }
    }

    /// Whether ``soundProcessor`` reaches this sound track (only for tracks of ``audioChoices``): tracks the engine converts anyway,
    /// AAC-LC and HE-AAC with up to 5.1 channels, and AC-3 and E-AC-3 when the linked build has their decoders. The others play as they are.
    public func soundProcessorReaches(_ choice: TrackChoice) -> Bool {
        guard choice.kind == .audio else { return false }
        // What is served through it, once that is known.
        if let (remux, processor) = state.withLock({ state in state.remux.map { ($0, state.soundProcessor) } }), processor != nil {
            return remux.soundCopy(of: choice.id, slot: 0) != nil
        }
        if choice.isExternal {
            let files = state.withLock { $0.externalAudio }
            let index = choice.id - ServedTracks.externalAudioBase
            guard files.indices.contains(index) else { return false }
            return SoundProcessing.reaches(files[index].track, transcodes: files[index].transcodes)
        }
        guard let track = info.tracks.first(where: { $0.id == choice.id }) else { return false }
        var transcodes = false
        if case .transcodeAudio = info.playbackPlan.tracks.first(where: { $0.trackID == track.id })?.treatment { transcodes = true }
        return SoundProcessing.reaches(track, transcodes: transcodes)
    }

    /// Opens a local file (security-scoped URLs from the file picker included) or an HTTP(S) address.
    ///
    /// - Parameter trackLanguages: as for ``init(source:trackLanguages:)``.
    public convenience init(url: URL, trackLanguages: [Int: Locale.Language] = [:]) async throws {
        try await self.init(source: MediaSource(url: url), fileURL: url.isFileURL ? url : nil, disc: DiscInfo.Facts(languages: trackLanguages))
    }

    /// Opens a local file or an HTTP(S) address with what its disc's description says about it (``DiscInfo/facts(forStream:read:)``).
    ///
    /// - Parameter disc: as for ``init(source:disc:)``.
    public convenience init(url: URL, disc: DiscInfo.Facts) async throws {
        try await self.init(source: MediaSource(url: url), fileURL: url.isFileURL ? url : nil, disc: disc)
    }

    /// Opens any ``MediaSource`` with what its disc's description says about it.
    ///
    /// - Parameter disc: languages for tracks the stream leaves without one (as for ``init(source:trackLanguages:)``), and for a Blu-ray
    ///   stream the keyframes its clip information file lists: checked against the stream at a few of them, and if they agree every
    ///   reader of the stream jumps straight to them and the pieces follow them (Jira EGA-121); if not, the stream plays as without them.
    public convenience init(source: MediaSource, disc: DiscInfo.Facts) async throws {
        try await self.init(source: source, fileURL: nil, disc: disc)
    }

    /// Opens any ``MediaSource``, for example one backed by a network share.
    ///
    /// - Parameter trackLanguages: languages for tracks the file itself leaves without one, by ``Track/containerID``: a Blu-ray
    ///   folder keeps its languages next to the stream (``DiscInfo/languages(blurayClipInfo:)``), not in it. A language the file
    ///   states is kept.
    public convenience init(source: MediaSource, trackLanguages: [Int: Locale.Language] = [:]) async throws {
        try await self.init(source: source, fileURL: nil, disc: DiscInfo.Facts(languages: trackLanguages))
    }

    private init(source: MediaSource, fileURL: URL?, disc: DiscInfo.Facts) async throws {
        let source = Self.sharingReads(source)
        self.source = source
        self.fileURL = fileURL
        var info = try await source.probe()
        for index in info.tracks.indices where info.tracks[index].language == nil {
            if let id = info.tracks[index].containerID, let language = disc.languages[id] { info.tracks[index].language = language }
        }
        // Only the system's player can show it, and that needs the file itself (`PlaybackPlanner.applePlaysAVI`).
        if fileURL == nil, info.container.kind == .avi, info.playbackPlan.path == .native {
            info.playbackPlan.path = .unsupported
            info.playbackPlan.blockingReason = UnavailableReason(code: .unknownCodec, detail: "Motion JPEG video plays only from a file on this device.", requires: nil)
        }
        self.info = info
        // A title of several stream files has the keyframes of them all already; one file's would be taken for the whole title's.
        if !disc.entryPoints.isEmpty, !(SharedReadCache.underlying(source.byteSource) is any DiscTitleSource), let pid = info.videoTracks.first?.containerID {
            let bytes = source.byteSource
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    Self.adoptEntryPoints(disc.entryPoints.filter { $0.pid == pid }, of: bytes)
                    done.resume()
                }
            }
        }
    }

    /// Checks a Blu-ray stream's keyframe list against the stream (eight of them, spread over the film, each one packet read straight from
    /// the source) and hands it to every reader of the stream when they all agree. A list that does not fit (a stream remade without
    /// its clip file: one of the owner's discs) is left out. Blocking: run off the cooperative pool.
    private static let logger = Logger(subsystem: "dev.mediaengine", category: "index")

    static func adoptEntryPoints(_ points: [DiscInfo.EntryPoint], of source: any ByteSource) {
        let sorted = points.sorted { $0.time < $1.time }
        guard sorted.count >= 2, let key = KeyframeIndexStore.key(for: source) else { return }
        let samples = Set((0..<8).map { $0 * (sorted.count - 1) / 7 })
        for sample in samples.sorted() {
            var packet = [UInt8](repeating: 0, count: 192)
            let read = (try? packet.withUnsafeMutableBytes { try source.readSparse(at: sorted[sample].offset, into: $0) }) ?? 0
            guard read == 192, DiscInfo.agrees(sorted[sample], packet: packet) else {
                logger.notice("Disc: the clip file's \(sorted.count, privacy: .public) keyframes do not fit the stream (entry \(sample, privacy: .public)): not used")
                return
            }
        }
        KeyframeIndexStore.shared.rememberEntryPoints(.init(pid: sorted[0].pid, times: sorted.map(\.time), offsets: sorted.map(\.offset)), for: key)
        logger.notice("Disc: \(sorted.count, privacy: .public) keyframes from the clip file, checked at \(samples.count, privacy: .public) of them")
    }

    deinit { close() }

    /// A source on a network goes through one cache for all of the session's readers (picture, sound, subtitles), so that the film is
    /// fetched once (``SharedReadCache``). A local file is read by the system, which caches it itself.
    static func sharingReads(_ source: MediaSource) -> MediaSource {
        let bytes = source.byteSource
        if bytes is FileByteSource || bytes is DataByteSource || bytes is SharedReadCache { return source }
        return MediaSource(byteSource: SharedReadCache(source: bytes))
    }

    /// Creates the item to give to `AVPlayer`. Starts a local server for files the system cannot read itself.
    @MainActor
    public func makePlayerItem() async throws -> AVPlayerItem {
        let plan = info.playbackPlan
        switch plan.path {
        case .unsupported:
            throw MediaError.unsupported(detail: plan.blockingReason?.detail ?? "unsupported media")
        case .software:
            throw MediaError.unsupported(detail: "software decoding is not part of this build")
        case .native:
            if let fileURL { return attach(AVPlayerItem(url: fileURL)) }
        case .remux:
            break
        }

        let remux = try await startRemux()
        // A file with subtitles the engine draws (ASS with its fonts) reads its fonts now, while the player starts.
        if info.attachments.contains(where: { $0.kind == .font }), !overlayChoices.filter({ !$0.isBitmap }).isEmpty { startReadingFonts() }
        let server = try await startServer(for: remux)
        let item = AVPlayerItem(url: server.masterURL)
        await describe(item)
        return attach(item)
    }

    /// For AirPlay: an item of this film served on this device's network address too, which the AirPlay device fetches itself; the
    /// address of ``makePlayerItem()`` is the device's own loopback, which an Apple TV cannot reach (Eiga's owner, 2026-12-18: the film
    /// loaded on the TV, then failed). Only for films the engine remuxes; the network address is served until ``stopServingNetwork()`` or
    /// the session closes.
    @MainActor
    public func makeNetworkPlayerItem() async throws -> AVPlayerItem {
        guard info.playbackPlan.path == .remux, let server = state.withLock({ $0.server }) else {
            throw MediaError.unsupported(detail: "only a remuxed film is served on the network")
        }
        let item = AVPlayerItem(url: try await server.serveNetwork())
        await describe(item)
        return attach(item)
    }

    /// An item on the loopback address again, after AirPlay.
    @MainActor
    func makeLoopbackPlayerItem() async throws -> AVPlayerItem {
        guard let server = state.withLock({ $0.server }) else { throw MediaError.cancelled }
        let item = AVPlayerItem(url: server.masterURL)
        await describe(item)
        return attach(item)
    }

    /// Stops serving the film on the network address (AirPlay ended).
    public func stopServingNetwork() {
        state.withLock { $0.server }?.stopNetwork()
    }

    /// Title and cover art of the file, for Now Playing and the lock screen. Files that AVFoundation plays by itself
    /// carry their own. `AVPlayerItem.externalMetadata` does not exist on macOS, where an app sets
    /// `MPNowPlayingInfoCenter` itself from ``info`` and ``MediaSource/data(of:)``. Chapters are not handed to the
    /// system player: its marker API is tvOS-only, so apps use ``MediaInfo/chapters`` and ``Chapter/kind``.
    @MainActor
    private func describe(_ item: AVPlayerItem) async {
        #if !os(macOS)
        let title = info.title ?? fileURL.map { $0.deletingPathExtension().lastPathComponent }
        var artwork: Data?
        let cover = info.attachments.first { $0.kind == .coverArt && ($0.filename ?? "").lowercased().hasPrefix("cover") }
            ?? info.attachments.first { $0.kind == .coverArt }
        if let cover { artwork = try? await source.data(of: cover) }
        // `externalMetadata` is added to AVPlayerItem by AVKit; naming a class from it makes sure the framework is loaded
        // (a process that never touched AVKit would crash with "unrecognized selector").
        Bundle(for: AVPlayerViewController.self).load()
        if item.responds(to: NSSelectorFromString("setExternalMetadata:")) {
            item.externalMetadata = PlayerItemMetadata.external(title: title, artwork: artwork)
        }
        #endif
    }

    /// Called with how far the engine has got, from 0 to 1, when it must read through the file before it can play it: a file
    /// whose own index is missing or unusable, the first time it is opened (the result is kept for the next opening). Not
    /// called for files that open at once. Called on a background thread. Set it before ``makePlayerItem()`` or
    /// ``makeController()``; ``close()`` stops the read.
    public func observePreparation(_ handler: @escaping @Sendable (Double) -> Void) {
        state.withLock { $0.preparation = handler }
    }

    /// Stops the local server and releases the file, and those of linked segments, whoever still holds the session. The player item stops working.
    public func close() {
        let (server, remux, folders, preview, linked) = state.withLock { state -> (LoopbackServer?, RemuxSession?, [URL], PreviewMaker?, [MediaSource]) in
            state.isClosed = true
            state.preparation = nil                 // a host's handler that keeps this session would keep it, and its file, for good
            defer { state.server = nil; state.remux = nil; state.scopedFolders = []; state.preview = nil }
            return (state.server, state.remux, state.scopedFolders, state.preview, Array(state.linkedSources.values))
        }
        cancellation.cancel()
        source.byteSource.cancelPendingReads()               // before anything waits for one
        server?.stop()
        remux?.close()
        preview?.close()
        // The source this session was made from goes with it: its network connection closes now, and nothing that still reads
        // (a subtitle window, a frame for a picture) opens a new one for a movie that is gone (app owner, 2026-11-12).
        source.byteSource.close()
        linked.forEach { $0.byteSource.close() }
        folders.forEach { $0.stopAccessingSecurityScopedResource() }
    }

    // MARK: Ordered chapters (play lists)

    /// What plays, when the file's chapters are a play list (see ``OrderedChapters``): the parts of files that are not
    /// available (or that are encoded differently from this one) are left out and the rest closes up. `nil` for
    /// ordinary files.
    public var playList: OrderedChapters? {
        guard let ordered = info.orderedChapters else { return nil }
        let (linked, bad) = state.withLock { ($0.linkedSources, $0.incompatible) }
        return ordered.available { linked[$0.uid] != nil && !bad.contains($0.uid) }
    }

    /// Files the play list needs and has not been given (yet): their parts are not played. Show this to the viewer
    /// rather than skipping the content silently.
    public var missingSegments: [LinkedSegment] {
        guard let ordered = info.orderedChapters else { return [] }
        let linked = state.withLock { $0.linkedSources }
        return ordered.segments.filter { linked[$0.uid] == nil }
    }

    /// Files that were found but cannot be joined to this one (a different resolution, codec or configuration). Known
    /// once ``makePlayerItem()`` has run.
    public var incompatibleSegments: [LinkedSegment] {
        state.withLock { $0.incompatible }.sorted().map { LinkedSegment(uid: $0) }
    }

    /// The chapters of what plays: the play list's parts when there is one, else the file's own chapters.
    public var chapters: [Chapter] {
        guard let list = playList else { return info.chapters }
        return list.pieces.map { Chapter(id: $0.id, start: $0.offset, end: $0.offset + $0.duration, title: $0.title) }
    }

    /// The length of what plays, in seconds.
    public var duration: TimeInterval? { playList?.duration ?? info.duration }

    /// Looks in a folder for the files this file's play list needs (matched by their segment identifier, not by name)
    /// and remembers them. Call before ``makePlayerItem()``. A folder the viewer picked stays accessible until the
    /// session closes. Returns the segments that were found.
    @discardableResult
    public func locateSegments(in folder: URL) async throws -> [LinkedSegment] {
        let wanted = Set(info.orderedChapters?.segments.map(\.uid) ?? [])
        guard !wanted.isEmpty else { return [] }
        try state.withLock { state in
            if state.isClosed { throw MediaError.cancelled }
            if state.remux != nil { throw MediaError.unsupported(detail: "segments must be located before the first player item is made") }
        }
        let scoped = folder.startAccessingSecurityScopedResource()
        let found: [String: URL] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var result: [String: URL] = [:]
                let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
                for url in files where ["mkv", "mka", "webm", "mks"].contains(url.pathExtension.lowercased()) {
                    guard let byteSource = try? FileByteSource(url: url), let uid = MatroskaChapters.read(from: byteSource)?.segmentUID else { continue }
                    let hex = LinkedSegment(data: uid).uid
                    if wanted.contains(hex), result[hex] == nil { result[hex] = url }
                }
                continuation.resume(returning: result)
            }
        }
        var segments: [LinkedSegment] = []
        for (uid, url) in found.sorted(by: { $0.key < $1.key }) {
            guard let byteSource = try? FileByteSource(url: url) else { continue }
            state.withLock { $0.linkedSources[uid] = MediaSource(byteSource: byteSource) }
            segments.append(LinkedSegment(uid: uid))
        }
        if scoped {
            if segments.isEmpty { folder.stopAccessingSecurityScopedResource() } else { state.withLock { $0.scopedFolders.append(folder) } }
        }
        return segments
    }

    /// Gives the play list the file for one segment, for example one from a network share.
    public func link(_ segment: LinkedSegment, to source: MediaSource) throws {
        try state.withLock { state in
            if state.isClosed { throw MediaError.cancelled }
            if state.remux != nil { throw MediaError.unsupported(detail: "segments must be linked before the first player item is made") }
            state.linkedSources[segment.uid] = source
        }
    }

    /// Adds a subtitle file to be shown with the video, next to the tracks inside it. It appears among
    /// ``subtitleChoices`` (with ``TrackChoice/isExternal`` set) and in the player's subtitle menu; a file of pictures (`.sup`, `.idx`) only
    /// among ``overlayChoices``, as the player cannot show it.
    ///
    /// Add files before the first ``makePlayerItem()``: the list of tracks is fixed once an item exists. To add one
    /// later, create a new session, add all files and make a new item at the current time.
    public func add(_ subtitles: SubtitleTrack) throws {
        try state.withLock { state in
            if state.isClosed { throw MediaError.cancelled }
            if state.remux != nil {
                throw MediaError.unsupported(detail: "subtitle files must be added before the first player item is made")
            }
            state.externalSubtitles.append(subtitles)
        }
    }

    /// The file behind one of ``subtitleChoices`` that was added with ``add(_:)-(SubtitleTrack)``; `nil` for a track inside the film.
    public func subtitleFile(of choice: TrackChoice) -> SubtitleTrack? {
        guard choice.kind == .subtitle, choice.isExternal else { return nil }
        let files = externalSubtitles, index = choice.id - ServedTracks.externalSubtitleBase
        return files.indices.contains(index) ? files[index] : nil
    }

    /// Puts another reading of an added file in its place (``SubtitleTrack/reading(as:)``), also while the film plays: the list of tracks
    /// stays as it is. Renderers made before keep the old lines: make a new one, or select the track again, to see the new ones. The
    /// lines the system draws itself (AirPlay, Picture in Picture) are new from the next piece the player asks for.
    public func replaceSubtitleFile(of choice: TrackChoice, with subtitles: SubtitleTrack) throws {
        let index = choice.id - ServedTracks.externalSubtitleBase
        let remux = try state.withLock { state -> RemuxSession? in
            if state.isClosed { throw MediaError.cancelled }
            guard choice.kind == .subtitle, choice.isExternal, state.externalSubtitles.indices.contains(index) else {
                throw MediaError.unsupported(detail: "this subtitle file is not part of the film")
            }
            state.externalSubtitles[index] = subtitles
            return state.remux
        }
        remux?.replaceCues(of: choice.id, with: subtitles)
    }

    /// Adds an audio file that can be played instead of the video's own sound. It appears among ``audioChoices`` (with
    /// ``TrackChoice/isExternal`` set) and in the player's audio menu. The same rule as for subtitle files applies:
    /// add it before the first ``makePlayerItem()``.
    /// A copy of one of the video file's own sound tracks that starts `delay` seconds later (negative: earlier) than the original, to line up
    /// sound that is out of step with the picture. Add it with ``add(_:)-(AudioTrack)`` before the first player item, choose it instead of
    /// the original, and give `title` to name it (it is made unique among the audio choices like any other).
    public func audioTrack(like choice: TrackChoice, delay: TimeInterval, title: String? = nil) async throws -> AudioTrack {
        guard choice.kind == .audio, !choice.isExternal else { throw MediaError.unsupported(detail: "only a sound track of the video file can be copied with a delay") }
        return try await AudioTrack(source: source, name: "audio", language: choice.language, title: title ?? choice.title, delay: delay, stream: choice.id)
    }

    public func add(_ audio: AudioTrack) throws {
        try state.withLock { state in
            if state.isClosed { throw MediaError.cancelled }
            if state.remux != nil {
                throw MediaError.unsupported(detail: "audio files must be added before the first player item is made")
            }
            state.externalAudio.append(audio)
        }
    }

    /// The audio files added so far.
    var externalAudio: [AudioTrack] { state.withLock { $0.externalAudio } }

    /// The subtitle files added so far.
    var externalSubtitles: [SubtitleTrack] { state.withLock { $0.externalSubtitles } }

    // MARK: Internals

    /// Tells the remuxer where the player plays (seconds), so that what it keeps in memory stays around there. Controllers call it
    /// as their time moves.
    /// Starts reading the film at `seconds` for a jump the host expects: while the person rests a finger on the progress bar (Jira
    /// EGA-124), the piece there is built before the player asks for it, through the session's own reader (no other connection), one
    /// place at a time with the newest winning, and a read-ahead of the place being played gives way to it. Cheap to call often. It does
    /// nothing for a file the system plays by itself; for the engine's own player it prepares the sound (its picture reads from the
    /// place it jumps to, and ``previewPicture(at:)`` reads the keyframe there).
    public func prepareJump(to seconds: TimeInterval) {
        state.withLock { $0.remux }?.prepare(at: seconds)
    }

    func notePlayhead(_ seconds: Double) {
        state.withLock { $0.remux }?.notePlayhead(seconds)
    }

    /// Where an unfinished download's data end (``RemuxSession/dataEnd``).
    var dataEnd: Double? { state.withLock { $0.remux }?.dataEnd }

    /// The film is playing (the controllers call this on every tick while it plays): its source keeps a network connection it would
    /// otherwise let go while idle (the app's Jira EGA-120).
    func notePlaying() {
        source.byteSource.notePlaying()
    }

    func startRemux() async throws -> RemuxSession {
        let existing = try state.withLock { state -> RemuxSession? in
            if state.isClosed { throw MediaError.cancelled }
            return state.remux
        }
        if let existing { return existing }

        let byteSource = source.byteSource
        let info = info
        let cancellation = cancellation
        let (external, externalAudio, linked, preparation, processor, printer) = state.withLock {
            ($0.externalSubtitles, $0.externalAudio, $0.linkedSources, $0.preparation, $0.soundProcessor, $0.soundPrinter)
        }
        let (remux, bad): (RemuxSession, Set<String>) = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    guard let ordered = info.orderedChapters else {
                        return (try RemuxSession(source: byteSource, info: info, cancellation: cancellation,
                                                 externalSubtitles: external, externalAudio: externalAudio, soundProcessor: processor,
                                                 soundPrinter: printer, progress: preparation), [])
                    }
                    let built = try Self.makeTimeline(main: byteSource, info: info, ordered: ordered, linked: linked, cancellation: cancellation)
                    var playInfo = info
                    playInfo.duration = built.list.duration
                    return (try RemuxSession(source: byteSource, info: playInfo, cancellation: cancellation, externalSubtitles: external,
                                             externalAudio: externalAudio, packetSource: built.reader, soundProcessor: processor,
                                             soundPrinter: printer),
                            built.incompatible)
                })
            }
        }
        if !bad.isEmpty { state.withLock { $0.incompatible = bad } }
        remux.setDefaultCopySlot(state.withLock { $0.soundCopySlot })
        let outcome = try state.withLock { state -> (RemuxSession, lost: Bool) in
            if state.isClosed { throw MediaError.cancelled }
            if let existing = state.remux { return (existing, true) }               // a concurrent call won
            state.remux = remux
            return (remux, false)
        }
        if outcome.lost { remux.close() }
        // A file read anew while the film was being set up.
        for (index, file) in externalSubtitles.enumerated() where external.indices.contains(index) && external[index] != file {
            outcome.0.replaceCues(of: ServedTracks.externalSubtitleBase + index, with: file)
        }
        return outcome.0
    }

    /// Call when the app comes back after a while in the background, or before playing on after one: iOS may take the listening socket
    /// of the local server from a suspended app (Apple's TN2277), and AVPlayer then reaches nothing. The server listens again on the same
    /// port, so the player's item goes on. Returns `false` when it could not (the film must be set up again), `true` otherwise, also when
    /// the session plays without the server (a file the system plays by itself).
    @discardableResult
    public func reconnect() async -> Bool {
        guard let server = state.withLock({ $0.server }) else { return true }
        return await server.revive()
    }

    func startServer(for remux: RemuxSession) async throws -> LoopbackServer {
        let existing = try state.withLock { state -> LoopbackServer? in
            if state.isClosed { throw MediaError.cancelled }
            return state.server
        }
        if let existing { return existing }
        let server = try await LoopbackServer.start(session: remux)
        let outcome = try state.withLock { state -> (LoopbackServer, lost: Bool) in
            if state.isClosed { throw MediaError.cancelled }
            if let existing = state.server { return (existing, true) }
            state.server = server
            return (server, false)
        }
        if outcome.lost { server.stop() }
        return outcome.0
    }

    /// Opens the main file and the linked files and joins the parts. Files that cannot be joined (their video is encoded
    /// differently) are dropped and the timeline is built again without them.
    static func makeTimeline(main byteSource: any ByteSource, info: MediaInfo, ordered: OrderedChapters, linked: [String: MediaSource],
                             overlay: (stream: Int, marker: Int?)? = nil, cancellation: CancellationFlag) throws -> (reader: TimelineReader, list: OrderedChapters, incompatible: Set<String>) {
        let served = ServedTracks(info: info)
        var excluded = Set<String>()
        while true {
            let list = ordered.available { linked[$0.uid] != nil && !excluded.contains($0.uid) }
            guard !list.pieces.isEmpty else { throw MediaError.unsupported(detail: "none of the parts of this play list can be played") }
            let main = try PacketReader(source: byteSource, cancellation: cancellation)
            let others = try list.segments.map { try PacketReader(source: linked[$0.uid]!.byteSource, cancellation: cancellation) }
            let parts = list.pieces.map { piece in
                TimelineReader.Part(source: piece.segment.flatMap { list.segments.firstIndex(of: $0) }.map { $0 + 1 } ?? 0,
                                    start: piece.start, end: piece.end, offset: piece.offset)
            }
            // For the overlay of one subtitle track the reader carries just that track and a cheap marker stream.
            let audio = overlay.map { [$0.marker].compactMap { $0 } } ?? served.audio.map(\.id)
            let subtitles = overlay.map { [$0.stream] } ?? served.subtitles.map(\.id)
            let reader = TimelineReader(main: main, others: others, parts: parts, video: served.video?.id, audio: audio, subtitles: subtitles)
            let bad = Set(reader.incompatible.compactMap { list.pieces[$0].segment?.uid })
            if bad.isEmpty { return (reader, list, excluded) }
            excluded.formUnion(bad)
        }
    }

    private nonisolated(unsafe) static var associationKey: UInt8 = 0

    /// Ties this session's lifetime to the item, so the server lives exactly as long as the item does.
    @MainActor
    func attach(_ item: AVPlayerItem) -> AVPlayerItem {
        objc_setAssociatedObject(item, &Self.associationKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return item
    }
}

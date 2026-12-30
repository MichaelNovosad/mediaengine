import AVFoundation
#if !os(macOS)
import AVKit
#endif
import CoreGraphics
import Foundation
import Observation
import os

/// Where a player is in its life.
public enum PlaybackState: Sendable, Equatable {
    /// Opening the file and getting the first picture ready.
    case loading
    /// Ready to play from the current time.
    case ready
    case playing
    case paused
    /// Played to the end; ``PlaybackController/play()`` starts again from the beginning.
    case ended
    /// Could not continue; see ``PlaybackController/error``.
    case failed
}

/// The one interface to a player, whichever way the engine plays the file: through AVPlayer (``AVPlayerController``:
/// native files, and MKV and others remuxed for the system player) or with the engine's own decoders
/// (``SoftwareController``: codecs Apple cannot decode). An app written against this protocol does not care which
/// one it got; ``PlaybackSession/makeController()`` picks it. State is `@Observable`, so SwiftUI views follow it.
///
/// ```swift
/// let session = try await PlaybackSession(url: fileURL)
/// let controller = try await session.makeController()
/// controller.play()
/// ```
@MainActor
public protocol PlaybackController: AnyObject, Observable {
    var session: PlaybackSession { get }
    /// `.native` and `.remux` play through AVPlayer, `.software` with the engine's decoders.
    var path: PlaybackPath { get }
    var state: PlaybackState { get }
    /// What went wrong, when ``state`` is `.failed`.
    var error: MediaError? { get }
    /// Seconds into the film (updated ten times a second while playing).
    var currentTime: TimeInterval { get }
    var duration: TimeInterval? { get }
    /// 0 while paused, otherwise the playback speed; below 0 while the film plays backwards.
    var rate: Float { get }
    /// Silences the sound without pausing (a mute button). Observable; applies at once.
    var isMuted: Bool { get set }

    func play()
    func pause()
    /// Plays at another speed (0.5 to 2, and up to 4 for a film the system's player scans by itself: `AVPlayerItem.canPlayFastForward`); the
    /// player is paused with 0. Below 0 the film plays backwards, where the system's player can (`AVPlayerItem.canPlayReverse`; any other film
    /// plays forward at that speed), and is paused when it reaches its start.
    func setRate(_ rate: Float)
    /// Moves to a time; returns when the picture is there.
    func seek(to time: TimeInterval) async
    /// The current time: ten times a second while the film plays; while it does not (paused, ready, loading), only when the time changed
    /// (a jump), looked at four times a second. From the moment of the call until the film ends or the controller is closed.
    var timeUpdates: AsyncStream<TimeInterval> { get }

    var audioChoices: [TrackChoice] { get }
    /// Subtitle tracks this player can show: the system player's text tracks, and tracks the engine draws itself
    /// (picture subtitles; everything in the software path).
    var subtitleChoices: [TrackChoice] { get }
    /// Switches to an audio or subtitle track.
    func select(_ choice: TrackChoice) async throws
    func deselectSubtitles() async throws
    /// What to draw over the video for subtitles the engine renders itself (`nil` when none is selected or the system
    /// player shows them). `size` is the video area on screen, in pixels.
    func subtitleFrame(size: CGSize) -> SubtitleFrame?
    /// The same with `roomBelow` pixels free below the picture, where lines of dialogue stand when they fit
    /// (see ``SubtitleRenderer/frame(at:size:roomBelow:)``).
    func subtitleFrame(size: CGSize, roomBelow: Double) -> SubtitleFrame?
    /// The size and text colour the viewer wants for the subtitles the engine draws (see ``SubtitleAppearance``); it holds for every track
    /// that is chosen later too.
    var subtitleAppearance: SubtitleAppearance { get set }
    /// Seconds by which the viewer wants the subtitles that the engine draws later (negative: earlier); it holds for every track that is
    /// chosen later too. Subtitles that the system player draws itself (a plain MP4's own) are not moved.
    var subtitleDelay: TimeInterval { get set }
    /// Which sound the system may render as spatial audio on headphones that support it (`AVPlayerItem.allowedAudioSpatializationFormats`
    /// of the item that plays the sound). On iOS and macOS an app chooses only this; fixed or head-tracked is the person's choice in
    /// Control Center. The default leaves the system's own (video: mono, stereo and multichannel).
    var allowedAudioSpatialization: AVAudioSpatializationFormats { get set }
    #if os(macOS)
    /// The Core Audio device that plays the sound, by its unique ID (`kAudioDevicePropertyDeviceUID`); `nil`: the one the Mac uses. It may
    /// change while the film plays. Give only a device that is connected: with any other, also one that is disconnected while it plays, the
    /// system's player fails for good (error -11800, -12746), and the film needs a new controller.
    var audioOutputDeviceID: String? { get set }
    #endif

    /// Makes the sound go through the session's ``PlaybackSession/soundProcessor`` from where it plays (or, `processing` false, as
    /// the file has it), without touching the picture: after a change of the processor's settings (an equalizer).
    /// See ``PlaybackSession/applySoundProcessing(_:on:)``.
    func applySoundProcessing(_ processing: Bool) async throws

    /// Stops playback and releases the file.
    func close()
}

extension PlaybackController {
    public func subtitleFrame(size: CGSize) -> SubtitleFrame? { subtitleFrame(size: size, roomBelow: 0) }

    public var timeUpdates: AsyncStream<TimeInterval> {
        AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                var last: TimeInterval?
                while !Task.isCancelled, let controller = self {
                    let time = controller.currentTime, playing = controller.state == .playing
                    if playing || time != last {
                        continuation.yield(time)
                        last = time
                    }
                    if controller.state == .ended { break }
                    // A film that does not play is looked at four times a second, so that Play shows within a quarter second.
                    try? await Task.sleep(for: playing ? .milliseconds(100) : .milliseconds(250))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Plays through AVPlayer: native files, and files the engine remuxes (`path` says which). ``player`` is the plain
/// `AVPlayer` for `AVPlayerViewController`, `AVPlayerView` or `VideoPlayer`.
@MainActor @Observable
public final class AVPlayerController: PlaybackController {
    public let session: PlaybackSession
    public let path: PlaybackPath
    public let player: AVPlayer
    /// The item playing. For a remuxed film it is replaced while AirPlay plays it elsewhere (``followExternalPlayback()``).
    public private(set) var item: AVPlayerItem
    /// A layer showing the picture, for ``MediaVideoView`` (no controls); use ``player`` with `AVPlayerViewController` for the system controls.
    ///
    /// Made the first time it is asked for. An `AVPlayerLayer` watches its player from the moment it exists, also when nothing shows it,
    /// and such a layer took part in a deadlock inside AVFoundation: the main thread, in the player's rate-change callback, held the
    /// player's own queue and waited for its CoreMedia queue, while that queue told the layer about a new presentation size and the
    /// layer waited for the player's queue (Eiga's review 2026-11-18, N1: a film shown just as the next one was asked for). Eiga draws
    /// AVPlayer films with its own layer or `AVPlayerViewController`, so this one is made only for ``MediaVideoView``.
    public var videoLayer: AVPlayerLayer {
        if let madeVideoLayer { return madeVideoLayer }
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        madeVideoLayer = layer
        return layer
    }
    @ObservationIgnored private var madeVideoLayer: AVPlayerLayer?
    /// Whether ``videoLayer`` has been made (tests).
    var hasVideoLayer: Bool { madeVideoLayer != nil }
    public private(set) var state: PlaybackState = .loading
    public private(set) var error: MediaError?
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var rate: Float = 0
    public var isMuted = false { didSet { player.isMuted = isMuted } }
    public var duration: TimeInterval? { session.duration }
    /// ASS tracks play through the system player as plain WebVTT text. Turn this on to have the engine draw them with
    /// their full styling instead (see ``subtitleFrame(size:)``).
    public var drawsASSItself = false
    public var subtitleAppearance = SubtitleAppearance.standard { didSet { overlay?.appearance = subtitleAppearance } }
    public var subtitleDelay: TimeInterval = 0 { didSet { overlay?.delay = subtitleDelay } }
    public var allowedAudioSpatialization: AVAudioSpatializationFormats {
        get { item.allowedAudioSpatializationFormats }
        set { item.allowedAudioSpatializationFormats = newValue }
    }
    #if os(macOS)
    public var audioOutputDeviceID: String? {
        get { player.audioOutputDeviceUniqueID }
        set { player.audioOutputDeviceUniqueID = newValue }
    }
    #endif

    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// Writes the item's own error log (`AVPlayerItemErrorLog`: documented status codes, domains and comments) to the system log, so
    /// that what the player itself counts as an error can be told apart from the undocumented internal codes it prints.
    @ObservationIgnored private var errorWatcher: Task<Void, Never>?
    /// AVPlayer's own word that the item played to its end. The time alone is not enough: a remuxed film whose last picture ends before
    /// the length its container gives stops short of it (Fool Night episode 2: 0.19 s), and its end was never reported (Eiga's owner,
    /// 2026-12-09: no Play Next after some episodes).
    @ObservationIgnored private var endWatcher: Task<Void, Never>?
    private static let logger = Logger(subsystem: "dev.mediaengine", category: "player")
    @ObservationIgnored private var overlay: SubtitleRenderer?
    /// The track the engine draws (`overlay`), to hand it to the system while AirPlay plays the film and back after.
    @ObservationIgnored private var overlayChoice: TrackChoice?
    /// 0 while the person has paused, otherwise the speed that is playing.
    @ObservationIgnored private var wantedRate: Float = 1
    /// The speed chosen with `setRate` (0.5 to 4, below 0 backwards), applied whenever playback starts, as far as the film goes (`playableSpeed`).
    @ObservationIgnored private var speed: Float = 1
    /// Above 2 only where the item says that it can. A remuxed film (HLS) does not: at 3 and 4 its picture jumps from piece to piece while the
    /// clock runs on (macOS 27.2, 2026-12-28; the app's Jira EGA-233). Asked at every start, because the item knows only once it is ready.
    /// Backwards only where the item says that it can: a remuxed film's picture stands still or stutters (the app's Jira EGA-137).
    private var playableSpeed: Float {
        if speed < 0, item.canPlayReverse {
            return (speed < -1 && !item.canPlayFastReverse) || (speed > -1 && !item.canPlaySlowReverse) ? -1 : speed
        }
        return item.canPlayFastForward ? abs(speed) : min(abs(speed), 2)
    }
    /// The item is the one served on the network address, for AirPlay.
    @ObservationIgnored private var servesNetwork = false
    /// AirPlay plays this film on another screen (a remuxed film, once its item is served there).
    public private(set) var isAirPlaying = false
    /// While AirPlay plays the film: `true` (the default) sends a text subtitle along to that screen and draws none here; `false` keeps the
    /// subtitles on this device only (Eiga's owner, 2026-12-18: "a possibility to switch to present subtitles on the screen or on their
    /// device"). Picture subtitles stay on this device either way.
    public var subtitlesGoWithAirPlay = true {
        didSet {
            guard oldValue != subtitlesGoWithAirPlay, servesNetwork else { return }
            handOverSubtitles()
        }
    }
    /// Set by the host while the film shows in Picture in Picture (the app's Jira EGA-34). That window holds only what the system draws, so
    /// a text subtitle goes to the system for as long, in its plain style and without ``subtitleDelay``; the engine draws it again after.
    /// Picture subtitles have no text to give and do not show there.
    public var isInPictureInPicture = false {
        didSet { if oldValue != isInPictureInPicture { handOverSubtitles() } }
    }
    @ObservationIgnored private var subtitleHandover: Task<Void, Never>?

    /// Chooses the showing track again for whoever draws it now. One after another: a window opened and closed quickly must not leave a
    /// line drawn twice, or by nobody.
    private func handOverSubtitles() {
        let before = subtitleHandover
        subtitleHandover = Task { @MainActor [weak self] in
            await before?.value
            guard let self, let choice = self.currentSubtitle else { return }
            do { try await self.select(choice) } catch {
                Self.logger.error("Subtitles: the track could not change hands (\(String(describing: error), privacy: .public))")
            }
        }
    }
    /// The last hand-over is done (tests).
    func subtitlesHandedOver() async { await subtitleHandover?.value }
    /// The subtitle track showing, whoever draws it.
    @ObservationIgnored private var currentSubtitle: TrackChoice?
    /// An item is being replaced for AirPlay or after it.
    @ObservationIgnored private var replacingItem = false
    /// Looks in a row at which the player did something else than this controller asked for, and when it was last stopped that way.
    @ObservationIgnored private var looksPastUs = 0
    /// The jump under way, by its number and place (`seek`).
    @ObservationIgnored private var jump = 0
    @ObservationIgnored private var jumpTarget: Double?
    /// Looks in a row at which an unfinished download stood still where its data end (`endWithTheData`).
    @ObservationIgnored private var looksAtTheEnd = 0
    @ObservationIgnored private var stoppedByOthers: ContinuousClock.Instant?

    init(session: PlaybackSession, item: AVPlayerItem, path: PlaybackPath) {
        self.session = session
        self.item = item
        self.path = path
        player = AVPlayer(playerItem: item)
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled, let controller = self {
                controller.refresh()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        watch(item)
    }

    /// The item's error log and its end, for the item playing.
    private func watch(_ item: AVPlayerItem) {
        errorWatcher?.cancel()
        endWatcher?.cancel()
        errorWatcher = Task { @MainActor [item] in
            var seen = item.errorLog()?.events.count ?? 0
            for await _ in NotificationCenter.default.notifications(named: AVPlayerItem.newErrorLogEntryNotification, object: item) {
                guard let events = item.errorLog()?.events, events.count > seen else { continue }
                for event in events[seen...] {
                    Self.logger.error("Player error log: \(event.errorDomain, privacy: .public) \(event.errorStatusCode, privacy: .public): \(event.errorComment ?? "no comment", privacy: .public)")
                }
                seen = events.count
            }
        }
        endWatcher = Task { @MainActor [weak self, item] in
            for await _ in NotificationCenter.default.notifications(named: AVPlayerItem.didPlayToEndTimeNotification, object: item) {
                guard let self, self.state != .failed else { continue }
                // Backwards, the same word means the film's start, also when `refresh` was there first and has paused the film.
                if self.wantedRate < 0 || item.currentTime().seconds <= 0.1 { self.stopAtTheStart(); continue }
                self.currentTime = max(item.currentTime().seconds.isFinite ? item.currentTime().seconds : self.currentTime, 0)
                self.state = .ended
            }
        }
    }

    deinit {
        ticker?.cancel()
        errorWatcher?.cancel()
        endWatcher?.cancel()
    }

    private func refresh() {
        // AVPlayer waits without end for a place that an unfinished download doesn't have: the jump is taken back, and `seek` goes to the last
        // place there is.
        if let jumpTarget, withinTheData(jumpTarget) < jumpTarget { item.cancelPendingSeeks() }
        followExternalPlayback()
        currentTime = max(item.currentTime().seconds.isFinite ? item.currentTime().seconds : 0, 0)
        session.notePlayhead(currentTime)
        rate = player.rate
        if rate != 0 { session.notePlaying() }
        // While the item is replaced for AirPlay, the old one's failure (the TV could not reach the device's own address) is not the film's.
        guard !replacingItem else { return }
        switch item.status {
        case .failed:
            if state != .failed { error = MediaError.engine(detail: item.error.map { "\($0)" } ?? "the player failed"); state = .failed }
        case .readyToPlay:
            stopAtTheStart()
            wakeBackwards()
            let finished = (duration.map { currentTime >= $0 - 0.1 } ?? false) && player.rate == 0 && state != .ready
            if finished || (state == .playing && player.rate == 0 && item.duration.isNumeric && item.currentTime() >= item.duration - CMTime(value: 1, timescale: 10)) {
                state = .ended
            } else if state == .loading { state = .ready }
            else if state == .playing, player.timeControlStatus == .paused, wantedRate == 0 { state = .paused }
            endWithTheData()
            followOthers()
        default: break
        }
    }

    /// The film played backwards to its start: it is paused there, not ended. The time is the start's before anyone hears of the pause: the last
    /// one read is up to a tenth of a second old, which is 0.3 s of a film at three times the speed.
    private func stopAtTheStart() {
        let time = item.currentTime().seconds
        guard state == .playing, wantedRate < 0, player.rate == 0, time <= 0.1 else { return }
        currentTime = max(time, 0)
        pause()
    }

    /// Backwards, the system's player now and then says that it plays and stands still: after a jump and two changes of speed right after it (10
    /// of 32 test runs, 2026-12-29). Told once more, it goes on.
    private func wakeBackwards() {
        guard state == .playing, wantedRate < 0, jumpTarget == nil, player.timeControlStatus == .playing, currentTime == backwardsAt.time else {
            backwardsAt = (currentTime, 0)
            return
        }
        backwardsAt.looks += 1
        guard backwardsAt.looks >= 5 else { return }
        backwardsAt.looks = 0
        Self.logger.notice("Stands still backwards at \(self.currentTime, privacy: .public) s: told to play again")
        player.pause()
        player.playImmediately(atRate: wantedRate)
    }

    /// Where the film played backwards was at the last look, and how often in a row it was there.
    @ObservationIgnored private var backwardsAt: (time: TimeInterval, looks: Int) = (0, 0)

    /// An unfinished download is over where its data end. AVPlayer does not say so: it stands still and waits for pictures the file never had,
    /// for as long as the file says it lasts (the app's Jira EGA-261). At rest counts within two seconds of that place, after a second of it:
    /// just after a jump the player rests for a moment too.
    private func endWithTheData() {
        guard state == .playing, wantedRate >= 0, let end = session.dataEnd, currentTime >= end - 2 else { looksAtTheEnd = 0; return }
        looksAtTheEnd = player.timeControlStatus == .playing && currentTime < end - 0.05 ? 0 : looksAtTheEnd + 1
        guard looksAtTheEnd >= 10 || currentTime >= end - 0.02 else { return }
        looksAtTheEnd = 0
        wantedRate = 0
        player.pause()
        state = .ended
    }

    /// The nearest place an unfinished download has: a jump behind its data goes to their last half second.
    private func withinTheData(_ time: Double) -> Double { session.dataEnd.map { min(time, max($0 - 0.5, 0)) } ?? time }

    /// The player was stopped or started past this controller: by the button of Picture in Picture or of `AVPlayerView`, by the system when the
    /// app left the screen or a call came in. The state follows, or the film would stand still while its host says that it plays (the app's
    /// Jira EGA-261). Believed at the third look in a row (0.3 s), so that a moment between two rates is not taken for it.
    private func followOthers() {
        let stopped = state == .playing && player.timeControlStatus == .paused
        let started = (state == .paused || state == .ready) && player.timeControlStatus == .playing
        looksPastUs = stopped || started ? looksPastUs + 1 : 0
        guard looksPastUs >= 3 else { return }
        looksPastUs = 0
        stoppedByOthers = stopped ? .now : nil
        wantedRate = stopped ? 0 : player.rate
        state = stopped ? .paused : .playing
    }

    public func play() {
        guard state != .failed else { return }
        // Backwards, the end is where it starts from.
        if state == .ended, playableSpeed > 0 { Task { await seek(to: 0); play() }; return }
        looksPastUs = 0
        stoppedByOthers = nil
        // The speed the person chose (1 unless `setRate` said otherwise), also after a pause: `wantedRate` is 0 while paused.
        wantedRate = playableSpeed
        // Plays what is loaded at once instead of first waiting until AVPlayer judges the buffer enough not to stall (for a movie on a
        // server that wait was several pieces long); with too little loaded it waits as for a stall and goes on by itself (AVPlayer.h).
        player.playImmediately(atRate: wantedRate)
        state = .playing
    }

    /// Loads and decodes the first pictures at the place the film stands, still paused, so that `play()` starts there at once. For a player that
    /// takes another one's place on the screen: with a start waiting for these first pictures, AVPlayer changes its layer while it holds a lock
    /// of its own; the main thread, which asks it for its rate at that moment, waits for the lock, and the app stands still for good (the app's
    /// Jira EGA-275: 9 of 137 changes in the simulator, none of 1,580 with this). Five seconds at most: a file far away loads slowly.
    public func prepareToPlay() async {
        guard player.rate == 0, player.status == .readyToPlay, item.status != .failed, !player.isExternalPlaybackActive else { return }
        let limit = Task { [player] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { player.cancelPendingPrerolls() }
        }
        defer { limit.cancel() }
        _ = await player.preroll(atRate: playableSpeed)
    }

    public func pause() {
        player.pause()
        looksPastUs = 0
        stoppedByOthers = nil
        wantedRate = 0
        if state == .playing { state = .paused }
    }

    public func setRate(_ rate: Float) {
        if rate == 0 { pause(); return }
        let size = min(max(abs(rate), 0.5), 4)
        speed = rate < 0 ? -size : size
        player.defaultRate = playableSpeed                          // what the system's own Play button starts with
        if state == .playing { wantedRate = playableSpeed; player.playImmediately(atRate: wantedRate) }
    }

    public func seek(to time: TimeInterval) async {
        var target = withinTheData(min(max(time, 0), duration ?? .greatestFiniteMagnitude))
        jump += 1
        let mine = jump
        jumpTarget = target
        await item.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        // Only the jump itself found out that the file has nothing there.
        while mine == jump, withinTheData(target) < target {
            target = withinTheData(target)
            jumpTarget = target
            await item.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if mine == jump { jumpTarget = nil }
        currentTime = target
        if state == .ended { state = .paused }
        // After a jump too: the picture goes on as soon as the first piece there has arrived.
        if state == .playing, wantedRate != 0 { player.playImmediately(atRate: wantedRate) }
    }

    public var audioChoices: [TrackChoice] { session.audioChoices }
    public var subtitleChoices: [TrackChoice] {
        let system = session.subtitleChoices
        let engineOnly = session.overlayChoices.filter { $0.isBitmap && !system.map(\.id).contains($0.id) }
        return system + engineOnly
    }

    public func select(_ choice: TrackChoice) async throws {
        if choice.kind == .audio { try await session.select(choice, on: item); return }
        overlay?.close(); overlay = nil; overlayChoice = nil
        let systemIDs = Set(session.subtitleChoices.map(\.id))
        // While AirPlay plays the film elsewhere, a text track goes to the system, which sends it along (lines the engine draws stay on
        // this screen: Eiga's owner, 2026-12-18, a Jellyfin film without subtitles on the Mac); in Picture in Picture too. Picture tracks
        // have no text to send.
        currentSubtitle = choice
        let elsewhere = isInPictureInPicture || (servesNetwork && subtitlesGoWithAirPlay)
        let systemShows = elsewhere && systemIDs.contains(choice.id) && !choice.isBitmap
        let engineDraws = !systemShows && (choice.isBitmap || (drawsASSItself && session.overlayChoices.contains { $0.id == choice.id }))
        if engineDraws {
            try await session.deselectSubtitles(on: item)
            let renderer = try await session.makeSubtitleRenderer(for: choice)
            do { try await renderer.prepareForChoice(at: currentTime) } catch {
                Self.logger.notice("Subtitles: the lines around \(Int(self.currentTime), privacy: .public) s were not read ahead (\(String(describing: error), privacy: .public)); they come as the film plays")
            }
            renderer.appearance = subtitleAppearance
            renderer.delay = subtitleDelay
            overlay = renderer
            overlayChoice = choice
        } else if systemIDs.contains(choice.id) {
            try await session.select(choice, on: item)
        } else {
            throw MediaError.unsupported(detail: "the track \"\(choice.title)\" cannot be shown")
        }
    }

    public func deselectSubtitles() async throws {
        overlay?.close(); overlay = nil; overlayChoice = nil; currentSubtitle = nil
        try await session.deselectSubtitles(on: item)
    }

    public func applySoundProcessing(_ processing: Bool) async throws {
        guard path != .native else { return }                     // the system plays it: no served sound to process
        try await session.applySoundProcessing(processing, on: item)
    }

    public func subtitleFrame(size: CGSize, roomBelow: Double) -> SubtitleFrame? {
        guard let overlay else { return nil }
        // The item's own clock rather than `currentTime`, which is refreshed every 100 ms: lines then start and end on time.
        let now = item.currentTime().seconds
        return overlay.frame(at: now.isFinite ? max(now, 0) : currentTime, size: size, roomBelow: roomBelow)
    }

    /// AirPlay started or ended for a remuxed film: the item is made again on the address the device that plays it can reach (the network
    /// address while AirPlay plays it, the device's own loopback after), at the same place, with the same sound and subtitles. The film
    /// played through AirPlay is logged with the route's state (category `player`).
    private func followExternalPlayback() {
        guard path == .remux, !replacingItem else { return }
        let external = player.isExternalPlaybackActive
        guard external != servesNetwork else { return }
        replacingItem = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.replacingItem = false }
            do {
                let next = external ? try await self.session.makeNetworkPlayerItem() : try await self.session.makeLoopbackPlayerItem()
                let subtitle = await self.replace(with: next)
                self.servesNetwork = external
                self.isAirPlaying = external
                // The subtitles chosen go to whoever draws them now: the system while AirPlay plays the film, the engine after.
                if let subtitle { try? await self.select(subtitle) }
                if !external { self.session.stopServingNetwork() }
                Self.logger.notice("AirPlay \(external ? "started" : "ended", privacy: .public): the film now comes from \(external ? "the network address" : "the device's own address", privacy: .public)")
            } catch {
                self.servesNetwork = external              // not tried again on every tick
                Self.logger.error("AirPlay: the film could not be served on the network (\(String(describing: error), privacy: .public))")
            }
        }
    }

    /// Plays `next` in place of the item, at the same place, with the same sound chosen. Returns the subtitle track that was showing
    /// (the system's or the one the engine draws), for the caller to choose again once it knows who draws it.
    private func replace(with next: AVPlayerItem) async -> TrackChoice? {
        let time = currentTime
        // Stopped just now without being asked: the other screen could not reach the item, which is why it is replaced.
        let playing = wantedRate != 0 || stoppedByOthers.map { ContinuousClock.now - $0 < .seconds(5) } ?? false
        let audio = await session.selectedChoice(of: .audio, on: item)
        let systemSubtitle = await session.selectedChoice(of: .subtitle, on: item)
        let subtitle = overlayChoice ?? systemSubtitle
        overlay?.close(); overlay = nil; overlayChoice = nil
        next.allowedAudioSpatializationFormats = item.allowedAudioSpatializationFormats
        #if !os(macOS)
        // The app may have given the film a name and picture of its own (`describe` loaded AVKit, which this property comes from).
        if item.responds(to: NSSelectorFromString("setExternalMetadata:")) { next.externalMetadata = item.externalMetadata }
        #endif
        if let audio { try? await session.select(audio, on: next) }
        try? await session.deselectSubtitles(on: next)
        item = next
        watch(next)
        player.replaceCurrentItem(with: next)
        error = nil
        state = .loading
        await next.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = time
        if playing {
            await prepareToPlay()
            wantedRate = playableSpeed
            player.playImmediately(atRate: wantedRate)
            state = .playing
        }
        return subtitle
    }

    public func close() {
        ticker?.cancel()
        errorWatcher?.cancel()
        endWatcher?.cancel()
        player.pause()
        // The player lets go of the item before the local server stops: a paused item still loads pieces, and those requests went to a
        // server that was gone ("Connection refused" to 127.0.0.1 in the log, 2026-11-08).
        player.replaceCurrentItem(with: nil)
        // An item of a file that the system reads itself keeps the file open: an empty one takes its place, so that whoever still holds this
        // closed player holds no file (the app's Jira EGA-277: a drive with an open file cannot be ejected).
        item = AVPlayerItem(asset: AVMutableComposition())
        overlay?.close()
        session.close()
    }
}

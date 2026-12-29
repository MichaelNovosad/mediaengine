import AVFoundation
import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import MediaEngine

private let isExtendedBuild = MediaEngine.availableProfiles.contains(.extended)

#if os(macOS)
/// The software player (the engine's own decoders, AVPlayer for the sound) and the controller protocol. Real-time tests:
/// listed in `PLAYBACK_SUITES` (scripts/lib/tests.sh).
@Suite("Software player", .serialized)
@MainActor
struct SoftwareControllerPlaybackTests {
    private func controller(_ name: String) async throws -> SoftwareController {
        let session = try await PlaybackSession(url: Fixture.url(name))
        let made = try await session.makeController()
        made.isMuted = true
        return try #require(made as? SoftwareController, "\(name) is not played by the software path: \(session.info.playbackPlan.path)")
    }

    @Test("a software-decoded file plays from start to end with its sound, in step, and reports its end",
          .enabled(if: isExtendedBuild), arguments: ["fixture-avi-xvid", "fixture-flv", "fixture-wmv", "fixture-mpeg2", "fixture-realmedia", "fixture-ogm"])
    func playsToTheEnd(name: String) async throws {
        let player = try await controller(name)
        defer { player.close() }
        #expect(player.state == .ready && player.path == .software && player.error == nil)
        #expect(abs((player.duration ?? 0) - 3) < 0.2)
        let times = Mutex<[Double]>([])
        player.onFrame { frame in times.withLock { $0.append(frame.time) } }
        player.play()
        #expect(player.state == .playing)
        #expect(await waitUntil(8) { player.currentTime > 1.2 }, "\(name) stuck at \(player.currentTime): \(player.statistics)")
        if let lead = player.soundLead { #expect(abs(lead) < 0.12, "\(name): the sound is \(lead) s ahead of the picture") }
        var furthest = 0.0
        #expect(await waitUntil(10) {
            furthest = max(furthest, player.currentTime)
            return player.state == .ended
        }, "\(name) did not end: \(player.state) at \(player.currentTime), \(player.statistics)")
        #expect(abs(player.currentTime - (player.duration ?? 0)) < 0.2)
        #expect(furthest <= player.duration ?? 0, "the time never passes the film's end")
        // Pictures that are late are dropped: how many were shown is a speed measurement, made on a plain full-speed run only
        // (background priority and sanitizers set `testPatience` above 1; the benchmark is where speed is gated).
        if testPatience == 1 { #expect(player.statistics.displayedFrames >= 68 && player.statistics.droppedFrames <= 3, "\(player.statistics)") }
        let seen = times.withLock { $0 }
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $1 > $0 })
    }

    @Test("a skip button pressed quickly while the film plays: it goes on from the last place, picture and sound (the app's EGA-261)",
          .enabled(if: isExtendedBuild))
    func quickJumps() async throws {
        let player = try await controller("fixture-mpeg2")
        defer { player.close() }
        player.play()
        for last in [1.2, 0.3, 0.9, 0.2] {
            let jumps = [2.0, 0.6, 1.5, last].map { place in Task { await player.seek(to: place) } }
            for jump in jumps { await jump.value }
            #expect(player.state == .playing)
            #expect(await waitUntil(5) { player.currentTime > last + 0.1 })
            #expect(player.currentTime < last + 1.5 || testPatience > 1, "asked for \(last), at \(player.currentTime)")
            if let lead = player.soundLead { #expect(abs(lead) < 0.3, "the sound is \(lead) s ahead of the picture") }
        }
        player.close()
        await player.seek(to: 1)                                // after the close: nothing starts again
        #expect(player.state == .paused)
    }

    /// VP8, VP9 and AV1 streams of the codec projects, in the formats the converter shows (8 and 10 bit, 4:2:0 and 4:4:4, film
    /// grain, a size change in the middle). Needs `scripts/fetch-conformance.sh`.
    @Test("VP8, VP9 and AV1 vectors play to the end through the software path, picture by picture",
          .enabled(if: isExtendedBuild && Conformance.vectors.count >= 60),
          arguments: ["vp80-00-comprehensive-001", "vp90-2-02-size-66x66", "vp91-2-04-yuv444", "vp92-2-20-10bit-yuv420",
                      "av1-1-b8-01-size-66x66", "av1-1-b10-23-film_grain-50", "av1-1-b8-03-sizeup"])
    func playsVectors(name: String) async throws {
        // Macs and iPhones with an AV1 decoder in hardware would play AV1 through AVPlayer: take the software path here.
        setenv("MEDIAENGINE_DISABLE_HARDWARE_AV1", "1", 1)
        let session = try await PlaybackSession(url: Conformance.stream(name))
        let made = try await session.makeController()
        made.isMuted = true
        let player = try #require(made as? SoftwareController, "\(name): \(session.info.playbackPlan.path)")
        defer { player.close() }
        let expected = try Conformance.references(name).count
        let widths = Mutex<Set<Int>>([])
        player.onFrame { frame in widths.withLock { _ = $0.insert(CVPixelBufferGetWidth(frame.pixelBuffer)) } }
        player.play()
        #expect(await waitUntil(15) { player.state == .ended }, "\(name): \(player.state) at \(player.currentTime), \(player.statistics), \(String(describing: player.error))")
        #expect(player.error == nil)
        #expect(player.statistics.decodedFrames >= expected - 1, "\(name): \(expected) frames expected, \(player.statistics)")
        if testPatience == 1 { #expect(player.statistics.displayedFrames >= expected - 3, "\(name): \(expected) frames expected, \(player.statistics)") }   // sanitizers make pictures late
        if name == "av1-1-b8-03-sizeup", testPatience == 1 { #expect(widths.withLock { $0.count } >= 2, "the picture size never changed: \(widths.withLock { $0 })") }
    }

    @Test("pause stops the picture, play goes on from the same place, and a seek shows the picture it was moved to",
          .enabled(if: isExtendedBuild))
    func pauseAndSeek() async throws {
        let player = try await controller("fixture-avi-xvid")
        defer { player.close() }
        let times = Mutex<[Double]>([])
        player.onFrame { frame in times.withLock { $0.append(frame.time) } }
        player.play()
        #expect(await waitUntil(8) { player.currentTime > 0.6 })
        player.pause()
        #expect(player.state == .paused && player.rate == 0)
        let stopped = player.currentTime
        try await Task.sleep(for: .milliseconds(600))
        #expect(abs(player.currentTime - stopped) < 0.05, "time moved while paused: \(stopped) to \(player.currentTime)")

        // A seek while paused shows the picture at the target: the first picture after it is at or after 2.0 s.
        times.withLock { $0 = [] }
        await player.seek(to: 2.0)
        #expect(player.state == .paused && abs(player.currentTime - 2.0) < 0.05)
        #expect(await waitUntil(5) { times.withLock { !$0.isEmpty } }, "no picture after the seek")
        let first = try #require(times.withLock { $0.first })
        #expect(first >= 1.95 && first < 2.2, "first picture after the seek is at \(first)")

        player.play()
        #expect(await waitUntil(10) { player.state == .ended }, "\(player.state) at \(player.currentTime)")
        // Playing again from the end starts over.
        player.play()
        #expect(await waitUntil(6) { player.state == .playing && player.currentTime > 0.3 && player.currentTime < 2.5 }, "\(player.state) at \(player.currentTime)")
    }

    @Test("with the picture suspended the clock goes on and nothing is decoded; resumed, pictures come again (the app's EGA-112)",
          .enabled(if: isExtendedBuild))
    func pictureSuspended() async throws {
        let player = try await controller("fixture-avi-xvid")
        defer { player.close() }
        player.play()
        #expect(await waitUntil(8) { player.currentTime > 0.3 })
        await player.setPictureSuspended(true)
        #expect(player.isPictureSuspended)
        try await Task.sleep(for: .milliseconds(200))
        let decoded = player.statistics.decodedFrames, time = player.currentTime
        try await Task.sleep(for: .milliseconds(700))
        #expect(player.currentTime > time + 0.3, "the clock goes on: \(time) then \(player.currentTime)")
        #expect(player.statistics.decodedFrames <= decoded + 1, "nothing is decoded: \(decoded) then \(player.statistics.decodedFrames)")
        await player.setPictureSuspended(false)
        #expect(await waitUntil(4) { player.statistics.decodedFrames > decoded + 3 }, "\(player.statistics)")
    }

    @Test("seeking while playing keeps playing from the new place; a seek back repeats pictures", .enabled(if: isExtendedBuild))
    func seekWhilePlaying() async throws {
        let player = try await controller("fixture-flv")
        defer { player.close() }
        player.play()
        #expect(await waitUntil(8) { player.currentTime > 1.5 })
        await player.seek(to: 0.4)
        #expect(player.state == .playing)
        #expect(await waitUntil(5) { player.currentTime > 0.4 && player.currentTime < 1.4 }, "at \(player.currentTime)")
        #expect(await waitUntil(10) { player.state == .ended })
    }

    @Test("double speed plays a 3 s film in about half the time", .enabled(if: isExtendedBuild))
    func fast() async throws {
        let player = try await controller("fixture-ogm")
        defer { player.close() }
        player.setRate(2)
        let start = ContinuousClock.now
        player.play()
        #expect(player.rate == 2)
        #expect(await waitUntil(6) { player.state == .ended })
        let took = ContinuousClock.now - start
        #expect(took > .seconds(1.2), "\(took)")                                        // never faster than double speed allows
        if testPatience == 1 { #expect(took < .seconds(2.6), "\(took)") }                // a slow machine plays it later
    }

    @Test("subtitles from a file are drawn over the picture by the engine, at the right time", .enabled(if: isExtendedBuild))
    func subtitles() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-avi-xvid"))
        try session.add(SubtitleTrack(data: Data("1\n00:00:01,000 --> 00:00:02,000\nHello there\n".utf8), name: "Film.en.srt"))
        let player = try #require(try await session.makeController() as? SoftwareController)
        player.isMuted = true
        defer { player.close() }
        let choice = try #require(player.subtitleChoices.first)
        #expect(choice.isExternal && player.subtitleFrame(size: CGSize(width: 640, height: 360)) == nil, "nothing drawn before one is chosen")
        try await player.select(choice)
        await player.seek(to: 1.5)
        let frame = try #require(player.subtitleFrame(size: CGSize(width: 640, height: 360)))
        #expect(frame.images.count == 1)
        await player.seek(to: 2.5)
        #expect(player.subtitleFrame(size: CGSize(width: 640, height: 360))?.images.isEmpty == true)
        try await player.deselectSubtitles()
        #expect(player.subtitleFrame(size: CGSize(width: 640, height: 360)) == nil)
        player.close()
        player.play()                                       // a host that was still setting the film up
        #expect(player.state == .paused, "a closed film does not play on unseen")
    }

    @Test("in Picture in Picture the system draws a text subtitle, before and after it the engine; quick changes end with one of them")
    func subtitlesInPictureInPicture() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        let player = try #require(try await session.makeController() as? AVPlayerController)
        player.isMuted = true
        player.drawsASSItself = true
        defer { player.close() }
        let size = CGSize(width: 640, height: 360)
        let choice = try #require(player.subtitleChoices.first { !$0.isBitmap })
        try await player.select(choice)
        #expect(player.subtitleFrame(size: size) != nil)
        #expect(await session.selectedChoice(of: .subtitle, on: player.item) == nil)

        player.isInPictureInPicture = true
        await player.subtitlesHandedOver()
        #expect(player.subtitleFrame(size: size) == nil)
        #expect(await session.selectedChoice(of: .subtitle, on: player.item)?.id == choice.id)
        try await player.select(choice)
        #expect(player.subtitleFrame(size: size) == nil, "a track chosen meanwhile goes to the system too")

        for on in [false, true, false] { player.isInPictureInPicture = on }
        await player.subtitlesHandedOver()
        #expect(player.subtitleFrame(size: size) != nil)
        #expect(await session.selectedChoice(of: .subtitle, on: player.item) == nil)

        try await player.deselectSubtitles()
        player.isInPictureInPicture = true
        await player.subtitlesHandedOver()
        #expect(player.subtitleFrame(size: size) == nil)
        #expect(await session.selectedChoice(of: .subtitle, on: player.item) == nil, "switched off stays off")
    }

    @Test("picture subtitles stay with the engine in Picture in Picture: there is no text to give the system")
    func pictureSubtitlesInPictureInPicture() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-bitmap"))
        let player = try #require(try await session.makeController() as? AVPlayerController)
        player.isMuted = true
        player.drawsASSItself = true
        defer { player.close() }
        try await player.select(try #require(player.subtitleChoices.first { $0.isBitmap }))
        player.isInPictureInPicture = true
        await player.subtitlesHandedOver()
        #expect(player.subtitleFrame(size: CGSize(width: 640, height: 360)) != nil)
    }

    @Test("the audio tracks of the file can be listed and switched while playing")
    func audioChoices() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-avi-xvid"))
        guard isExtendedBuild else { return }
        let player = try #require(try await session.makeController() as? SoftwareController)
        player.isMuted = true
        defer { player.close() }
        #expect(player.audioChoices.count == 1)
        try await player.select(player.audioChoices[0])
    }

    @Test("files AVPlayer plays are controlled through the same protocol: play, pause, seek, time, end", arguments: ["fixture-basic", "fixture-ts"])
    func avPlayerController(name: String) async throws {
        let session = try await PlaybackSession(url: Fixture.url(name))
        let player = try await session.makeController()
        player.isMuted = true
        defer { player.close() }
        #expect(player is AVPlayerController && player.path == .remux)
        #expect(await waitUntil(10) { player.state == .ready })
        player.play()
        #expect(await waitUntil(10) { player.currentTime > 0.8 && player.state == .playing }, "\(player.state) at \(player.currentTime)")
        player.pause()
        #expect(player.state == .paused)
        await player.seek(to: 1.5)
        #expect(abs(player.currentTime - 1.5) < 0.2)
        player.play()
        #expect(await waitUntil(10) { player.state == .ended }, "\(player.state) at \(player.currentTime)")
        var updates = 0
        for await time in player.timeUpdates { _ = time; updates += 1; if updates >= 2 { break } }
        #expect(updates >= 1, "the time stream gives the time")
    }

    @Test("AVPlayer's word that the item played to its end ends the film, also when its last picture ends short of the container's length")
    func endNotice() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        let player = try #require(try await session.makeController() as? AVPlayerController)
        player.isMuted = true
        defer { player.close() }
        #expect(await waitUntil(10) { player.state == .ready })
        player.play()
        #expect(await waitUntil(10) { player.currentTime > 0.3 && player.state == .playing })
        player.pause()
        let duration = try #require(player.duration)
        #expect(player.currentTime < duration - 0.5, "well before the end")
        // What AVPlayer posts when its last picture ends before the length the container gives.
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: player.item)
        #expect(await waitUntil(2) { player.state == .ended }, "\(player.state) at \(player.currentTime)")
        try await Task.sleep(for: .milliseconds(300))
        #expect(player.state == .ended, "the time check does not take it back")
        player.play()
        #expect(await waitUntil(10) { player.state == .playing && player.currentTime < duration - 0.5 }, "Play after the end starts again")
    }

    /// The first part of a file whose index sits at its end, with the length its header states changed to `stated` seconds.
    private func unfinished(_ name: String, part: Double, stated: Double?) throws -> URL {
        var data = try Fixture.data(name)
        data = data.prefix(Int(Double(data.count) * part))
        if let stated {
            let field = try #require(data.range(of: Data([0x44, 0x89, 0x88])), "no Duration element of 8 bytes")       // milliseconds
            data.replaceSubrange(field.upperBound..<field.upperBound + 8, with: withUnsafeBytes(of: (stated * 1000).bitPattern.bigEndian) { Data($0) })
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("unfinished-\(UUID().uuidString).mkv")
        try data.write(to: url)
        return url
    }

    @Test("an unfinished download ends where its data end, played on from the start or after a jump behind them", .timeLimit(.minutes(1)), arguments: [nil, 90.0, 600.0])
    func unfinishedDownload(stated: Double?) async throws {
        let url = try unfinished("fixture-subs-long", part: 0.5, stated: stated)          // about 7 of 14 s
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try await PlaybackSession(url: url)
        let player = try await session.makeController()
        player.isMuted = true
        defer { player.close() }
        #expect(await waitUntil(10) { player.state == .ready })
        player.play()
        #expect(await waitUntil(20) { player.state == .ended }, "\(player.state) at \(player.currentTime) of \(player.duration ?? 0) s, data to \(session.dataEnd ?? -1)")
        #expect(player.currentTime > 4.5 && player.currentTime < 8.5, "ended at \(player.currentTime) s")
        #expect(abs((player.duration ?? 0) - (stated ?? 14)) < 0.5, "the length stays the stated one")
        // Again from the start, and to a place the file never had.
        player.play()
        #expect(await waitUntil(10) { player.state == .playing && player.currentTime > 0.3 && player.currentTime < 4 }, "\(player.state) at \(player.currentTime)")
        await player.seek(to: (stated ?? 14) - 2)
        #expect(await waitUntil(10) { player.state == .ended }, "\(player.state) at \(player.currentTime)")
        #expect(player.currentTime > 4.5 && player.currentTime < 8.5, "ended at \(player.currentTime) s")
    }

    @Test("how far a file goes: the first read that came to its end says it, a jump that missed does not")
    func reach() {
        var reach = RemuxSession.Reach()
        reach.note(last: 6.1, finished: false, windowStart: 0, planned: 90)
        #expect(reach.end == nil)
        reach.note(last: nil, finished: true, windowStart: 84, planned: 90)          // a jump behind the end: somewhere before it
        #expect(reach.end == 84)
        reach.note(last: 6.9, finished: true, windowStart: 6, planned: 90)
        #expect(reach.end == 6.9)
        reach.note(last: 6.9, finished: true, windowStart: 12, planned: 90)
        #expect(reach.end == 6.9)
        // A whole file, a little shorter than it says.
        var whole = RemuxSession.Reach()
        whole.note(last: 88.5, finished: true, windowStart: 84, planned: 90)
        #expect(whole.end == nil)
        // A jump that found nothing in the middle of a file whose index is damaged: packets behind that place take it back, before or after.
        var missed = RemuxSession.Reach()
        missed.note(last: nil, finished: true, windowStart: 30, planned: 90)
        missed.note(last: 42, finished: false, windowStart: 36, planned: 90)
        #expect(missed.end == nil)
        missed.note(last: nil, finished: true, windowStart: 30, planned: 90)
        #expect(missed.end == nil)
    }

    @Test("a jump behind the data of an unfinished download that has not played yet goes to its last half second", .timeLimit(.minutes(1)),
          arguments: [(90.0, 88.0), (90, 40), (3600, 3000)])
    func jumpBehindTheData(stated: Double, target: Double) async throws {
        let url = try unfinished("fixture-subs-long", part: 0.5, stated: stated)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try await PlaybackSession(url: url)
        let player = try await session.makeController()
        player.isMuted = true
        defer { player.close() }
        #expect(await waitUntil(10) { player.state == .ready })
        let began = ContinuousClock.now
        await player.seek(to: target)
        #expect(ContinuousClock.now - began < .seconds(5), "the jump took \(ContinuousClock.now - began), data to \(session.dataEnd ?? -1)")
        #expect(player.currentTime > 4.5 && player.currentTime < 8.5, "at \(player.currentTime) s, data to \(session.dataEnd ?? -1)")
    }

    @Test("the time stream is quiet while the film does not play, gives the new time after a jump, and runs while it plays")
    func quietWhilePaused() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        let player = try await session.makeController()
        player.isMuted = true
        defer { player.close() }
        #expect(await waitUntil(10) { player.state == .ready })
        var times: [TimeInterval] = []
        let listening = Task { @MainActor in for await time in player.timeUpdates { times.append(time) } }
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(times.count <= 1, "\(times.count) updates in 1.2 s without playing")
        await player.seek(to: 0.5)
        #expect(await waitUntil(5) { times.contains { abs($0 - 0.5) < 0.2 } }, "the jump's time: \(times)")
        times.removeAll()
        player.play()
        // How many updates arrive in a given time depends on the machine's load (the checks run at background priority, where
        // timers are coalesced); that the stream follows the playing film does not.
        #expect(await waitUntil(5) { Set(times).count >= 3 }, "the stream follows the playing film: \(times)")
        listening.cancel()
    }

    @Test("playing again after a pause goes on at the chosen speed, not at half speed")
    func resumeKeepsSpeed() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        let made = try await session.makeController()
        made.isMuted = true
        let player = try #require(made as? AVPlayerController)
        defer { player.close() }
        #expect(await waitUntil(10) { player.state == .ready })
        player.play()
        #expect(player.player.rate == 1)
        player.pause()
        player.play()
        #expect(player.player.rate == 1, "resumed at \(player.player.rate)")
        player.setRate(1.5)
        #expect(player.player.rate == 1.5)
        player.pause()
        #expect(player.player.rate == 0)
        player.play()
        #expect(player.player.rate == 1.5, "the chosen speed is kept over a pause: \(player.player.rate)")
        player.setRate(1)
        player.pause()
        player.setRate(2)
        #expect(player.player.rate == 0, "choosing a speed while paused does not start playing")
        player.play()
        #expect(player.player.rate == 2)
    }

    @Test("a film the system's player can reverse plays backwards at the chosen speed: a pause and a jump keep it, its start pauses it (the app's EGA-137)")
    func backwards() async throws {
        let session = try await PlaybackSession(url: Fixture.root.appendingPathComponent("Fixtures/fixture-native.mp4"))
        let player = try #require(try await session.makeController() as? AVPlayerController)
        player.isMuted = true
        defer { player.close() }
        #expect(await waitUntil(10) { player.state == .ready && player.item.canPlayReverse })
        let end = try #require(player.duration)
        player.play()
        #expect(await waitUntil(15) { player.state == .ended }, "\(player.state) at \(player.currentTime)")
        player.setRate(-1)
        #expect(player.state == .ended && player.player.rate == 0, "choosing a direction does not start playing")
        player.play()
        #expect(player.player.rate == -1)
        #expect(await waitUntil(5) { player.currentTime < end - 0.5 }, "from the end back: \(player.currentTime)")
        #expect(player.state == .playing && player.rate < 0)
        player.pause()
        #expect(player.state == .paused)
        await player.seek(to: end - 0.5)
        player.play()
        #expect(player.player.rate == -1, "kept over a pause and a jump")
        await player.seek(to: end - 1)
        #expect(player.state == .playing && player.player.rate == -1, "a jump while it plays goes on backwards")
        player.setRate(-0.5)
        #expect(player.player.rate == -0.5)
        player.setRate(-2)
        #expect(player.player.rate == -2)
        #expect(await waitUntil(10) { player.state == .paused },
                "\(player.state) at \(player.currentTime), rate \(player.player.rate), \(player.player.timeControlStatus.rawValue) \(player.player.reasonForWaitingToPlay?.rawValue ?? "")")
        #expect(player.currentTime <= 0.1, "paused at the start, not ended: \(player.currentTime)")
        try await Task.sleep(for: .milliseconds(500))
        #expect(player.state == .paused && player.player.rate == 0)
        player.play()
        #expect(await waitUntil(3) { player.state == .paused }, "nothing is before the start: \(player.state)")
        player.setRate(1)
        player.play()
        #expect(await waitUntil(5) { player.currentTime > 0.3 })
    }

    @Test("a film that can't be reversed plays forward when asked to go backwards", .timeLimit(.minutes(1)))
    func noBackwards() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        let player = try #require(try await session.makeController() as? AVPlayerController)
        player.isMuted = true
        defer { player.close() }
        #expect(await waitUntil(10) { player.state == .ready })
        player.setRate(-1.5)
        player.play()
        #expect(player.player.rate == 1.5)
    }

    @Test("the state follows a player that something else stopped or started (Picture in Picture's button, the system), at the chosen speed")
    func followsOthers() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        let player = try #require(try await session.makeController() as? AVPlayerController)
        player.isMuted = true
        defer { player.close() }
        #expect(await waitUntil(10) { player.state == .ready })
        player.setRate(0.5)
        player.play()
        #expect(await waitUntil(10) { player.currentTime > 0.1 && player.player.timeControlStatus == .playing })
        player.player.pause()
        #expect(await waitUntil(3) { player.state == .paused }, "\(player.state) at \(player.currentTime)")
        player.player.play()
        #expect(await waitUntil(3) { player.state == .playing }, "\(player.state) at \(player.currentTime)")
        #expect(player.player.rate == 0.5)
        player.pause()
        try await Task.sleep(for: .milliseconds(600))
        #expect(player.state == .paused && player.player.rate == 0, "its own pause stays")
    }

    @Test("prepared, a film stands still at its place and then starts there; one that plays or is closed meanwhile is left alone (the app's EGA-275)",
          .timeLimit(.minutes(1)))
    func prepared() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        let player = try #require(try await session.makeController() as? AVPlayerController)
        player.isMuted = true
        await player.seek(to: 1)
        await player.prepareToPlay()
        #expect(player.player.rate == 0 && player.state != .playing && abs(player.currentTime - 1) < 0.1, "\(player.state) at \(player.currentTime)")
        player.play()
        #expect(await waitUntil(5) { player.player.timeControlStatus == .playing && player.currentTime > 1.1 })
        await player.prepareToPlay()
        #expect(player.player.rate == 1 && player.state == .playing, "one that plays goes on")
        player.pause()
        let preparing = Task { await player.prepareToPlay() }
        await Task.yield()
        player.close()
        await preparing.value                                   // comes back, also without a film
        #expect(player.player.rate == 0)
    }

    @Test("a file that cannot be played gives no controller")
    func unsupported() async throws {
        let session = try await PlaybackSession(url: Fixture.url("fixture-licensed-audio"))
        if session.info.playbackPlan.path == .unsupported {
            await #expect(throws: MediaError.self) { _ = try await session.makeController() }
        }
    }
}
#endif

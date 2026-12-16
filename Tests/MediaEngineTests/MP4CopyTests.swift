import Foundation
import Testing
@testable import MediaEngine
#if os(macOS)
import AVFoundation
#endif

/// A film saved as an MP4 file (the app's Make an MP4 Copy, Jira EGA-89).
@Suite("An MP4 copy", .serialized, .timeLimit(.minutes(3)))
struct MP4CopyTests {
    private let folder = Fixture.root.appendingPathComponent("build/test-scratch/mp4-\(UUID().uuidString)", isDirectory: true)

    /// Makes the copy, hands it over, and removes it.
    private func copy(_ name: String, audio: (TrackChoice) -> Bool = { _ in true }, subtitles: (TrackChoice) -> Bool = { _ in true },
                      _ body: (PlaybackSession, URL) async throws -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await PlaybackSession(url: Fixture.url(name))
        defer { session.close() }
        let file = folder.appendingPathComponent("copy.mp4")
        try await session.makeMP4Copy(at: file, audio: session.audioChoices.filter(audio), subtitles: session.subtitleChoices.filter { session.canCopyToMP4($0) && subtitles($0) })
        try await body(session, file)
    }

    private func packets(_ url: URL) throws -> (reader: PacketReader, packets: [Int: [MediaPacket]]) {
        let reader = try PacketReader(source: FileByteSource(url: url), cancellation: CancellationFlag())
        var result: [Int: [MediaPacket]] = [:]
        while let packet = try reader.next() { result[packet.stream, default: []].append(packet) }
        return (reader, result)
    }

    @Test("the picture and the sound the system plays are the film's own bytes, at the film's own times",
          arguments: ["fixture-basic", "fixture-bframes", "fixture-hevc", "fixture-hdr10", "fixture-ts"])
    func sameBytes(name: String) async throws {
        try await copy(name) { session, file in
            let (original, theirs) = try packets(Fixture.url(name)), (made, ours) = try packets(file)
            let video = try #require(session.info.videoTracks.first)
            let pictures = try #require(theirs[video.id]), copied = try #require(ours[0])
            #expect(copied.map(\.data) == pictures.map(\.data), "\(copied.count) of \(pictures.count) pictures")
            let late = zip(copied, pictures).map { made.timeBase(0).seconds($0.pts) - original.timeBase(video.id).seconds($1.pts) }
            #expect(late.allSatisfy { abs($0 - late[0]) < 0.0015 } && abs(late[0]) < 0.05, "\(late.min() ?? 0) to \(late.max() ?? 0) s")
            #expect(copied.allSatisfy { $0.dts <= $0.pts } && zip(copied, copied.dropFirst()).allSatisfy { $0.dts < $1.dts })
            for (index, choice) in session.audioChoices.enumerated() {
                let treatment = session.info.playbackPlan.tracks.first { $0.trackID == choice.id }?.treatment
                guard treatment == .passthrough else { continue }
                let sound = try #require(ours[index + 1])
                #expect(sound.map(\.data) == theirs[choice.id]?.map(\.data), "\(choice.title)")
                let base = made.timeBase(index + 1)
                #expect(zip(sound, sound.dropFirst()).dropLast().allSatisfy { abs(base.seconds($1.pts - $0.pts) - base.seconds(sound[1].pts - sound[0].pts)) < 0.0001 }, "back to back")
            }
        }
    }

    @Test("other sound is converted without a loss and without a seam")
    func convertedSound() async throws {
        try await copy("fixture-flac24", subtitles: { _ in false }) { session, file in
            let info = try await MediaSource(url: file).probe()
            #expect(info.audioTracks.map(\.codec.name) == ["alac"])
            let (made, ours) = try packets(file), (_, theirs) = try packets(Fixture.url("fixture-flac24"))
            let track = try #require(session.info.audioTracks.first), base = made.timeBase(1)
            let sound = try #require(ours[1]), source = try #require(theirs[track.id])
            let rate = try #require(track.audio?.sampleRate)
            let wanted = session.info.duration ?? 0
            let length = base.seconds(sound[sound.count - 1].pts + sound[sound.count - 1].duration - sound[0].pts)
            #expect(abs(length - wanted) < 0.1, "\(length) of \(wanted) s from \(source.count) packets at \(rate)")
            #expect(zip(sound, sound.dropFirst()).allSatisfy { $0.pts + $0.duration == $1.pts }, "no gap and no overlap")
        }
    }

    @Test("title, languages, chapters and subtitles come along")
    func descriptions() async throws {
        try await copy("fixture-basic") { session, file in
            let info = try await MediaSource(url: file).probe()
            #expect(info.title == session.info.title && info.duration.map { abs($0 - (session.info.duration ?? 0)) < 0.1 } == true, "\(info.duration ?? 0)")
            #expect(info.chapters.map(\.title) == session.info.chapters.map(\.title) && zip(info.chapters, session.info.chapters).allSatisfy { abs($0.start - $1.start) < 0.01 })
            #expect(info.audioTracks.map { $0.language?.languageCode?.identifier } == session.audioChoices.map { $0.language?.languageCode?.identifier })
            let choice = try #require(session.subtitleChoices.first)
            let text = try #require(info.subtitleTracks.first { $0.codec.name == "mov_text" })
            #expect(text.language?.languageCode?.identifier == choice.language?.languageCode?.identifier)
            let lines = try await session.subtitleLines(of: choice)
            let samples = try packets(file)
            let shown = try #require(samples.packets[text.id]).filter { $0.data.count > 2 }
            #expect(shown.map { String(decoding: $0.data.dropFirst(2), as: UTF8.self).replacingOccurrences(of: "\n", with: " ") } == lines.map(\.text))
            #expect(zip(shown, lines).allSatisfy { abs(samples.reader.timeBase(text.id).seconds($0.pts) - $1.start) < 0.01 })
        }
    }

    @Test("lines that overlap share a sample; nothing is written before every line of its time is known")
    func overlappingLines() {
        var track = TimedTextTrack()
        track.add(SubtitleCue(start: 1, end: 3, text: "<i>One</i> &amp;\ntwo"))
        track.add(SubtitleCue(start: 2, end: 5, text: "Three"))
        #expect(track.samples(until: 1_500).isEmpty)
        #expect(track.samples(until: 3_000).map(\.text) == ["One &\ntwo", "One &\ntwo\nThree"])
        track.add(SubtitleCue(start: 2.5, end: 2.9, text: "too late"))
        track.add(SubtitleCue(start: 8, end: 9, text: "Four"))
        #expect(track.samples(until: .max) == [.init(start: 3_000, end: 5_000, text: "Three"), .init(start: 8_000, end: 9_000, text: "Four")])
        #expect(TimedTextTrack.Sample(start: 0, end: 1, text: "é").data == Data([0, 2, 0xC3, 0xA9]))
    }

    @Test("decode times of any order of pictures go forward and never pass the picture's own time")
    func decodeTimes() {
        func picture(_ pts: Int64, key: Bool = false) -> MediaPacket { MediaPacket(stream: 0, data: Data(), pts: pts, dts: pts, duration: 0, isKeyframe: key) }
        let opening = [picture(0, key: true), picture(160), picture(80), picture(40), picture(120)]
        var clock = DecodeClock(opening: opening, declaredDelay: 1, isMatroska: true)
        // The same order again, then two pictures with one time, then a picture reordered deeper than the opening showed.
        let rest = opening.map { picture($0.pts + 200, key: $0.isKeyframe) } + [picture(400), picture(400), picture(440), picture(380)]
        var previous = Int64.min
        for packet in opening + rest {
            var stamped = packet
            clock.stamp(&stamped)
            #expect(stamped.dts > previous && stamped.dts <= stamped.pts, "\(packet.pts): \(stamped.dts), \(stamped.pts)")
            #expect(packet.pts == 380 || stamped.pts - packet.pts <= 1, "shown when the film says")
            previous = stamped.dts
        }
    }

    @Test("a copy that is cancelled, cannot be written or asks for a track that cannot go in leaves nothing; an existing file is not touched")
    func leavesNothing() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await PlaybackSession(url: Fixture.url("fixture-basic"))
        defer { session.close() }
        let file = folder.appendingPathComponent("copy.mp4")
        let copying = Task { try await session.makeMP4Copy(at: file, audio: session.audioChoices) { _ in withUnsafeCurrentTask { $0?.cancel() } } }
        copying.cancel()
        await #expect(throws: MediaError.cancelled) { try await copying.value }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await #expect(throws: POSIXError.self) { try await session.makeMP4Copy(at: folder.appendingPathComponent("no folder/copy.mp4"), audio: []) }
        try Data("mine".utf8).write(to: file)
        await #expect(throws: POSIXError.self) { try await session.makeMP4Copy(at: file, audio: []) }
        #expect(try Data(contentsOf: file) == Data("mine".utf8))

        let pictures = try await PlaybackSession(url: Fixture.url("fixture-bitmap"))
        defer { pictures.close() }
        let bitmap = try #require(pictures.overlayChoices.first { $0.isBitmap })
        #expect(!pictures.canCopyToMP4(bitmap))
        await #expect(throws: MediaError.self) { try await pictures.makeMP4Copy(at: folder.appendingPathComponent("b.mp4"), audio: [], subtitles: [bitmap]) }
        let ordered = try await PlaybackSession(url: Fixture.url("fixture-ordered"))
        defer { ordered.close() }
        #expect(!ordered.canMakeMP4Copy)
    }

    #if os(macOS)
    @Test("Apple's own reader opens the copy and decodes every picture and all the sound", arguments: ["fixture-basic", "fixture-bframes", "fixture-hevc", "fixture-opus-vorbis", "fixture-ts", "fixture-licensed-audio"])
    func appleReadsIt(name: String) async throws {
        try await copy(name) { session, file in
            let asset = AVURLAsset(url: file)
            #expect(try await asset.load(.isPlayable))
            #expect(abs(try await asset.load(.duration).seconds - (session.info.duration ?? 0)) < 0.1)
            #expect(try await asset.loadTracks(withMediaType: .audio).count == session.audioChoices.count)
            #expect(try await asset.loadTracks(withMediaType: .subtitle).count == session.subtitleChoices.filter(session.canCopyToMP4).count)
            let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
            #expect(try await video.load(.timeRange).start == .zero)
            let frames = try await video.load(.nominalFrameRate)
            #expect(abs(Double(frames) - (session.info.videoTracks.first?.video?.frameRate ?? 0)) < 0.1, "\(frames)")

            for track in try await asset.load(.tracks) where [.audio, .video].contains(track.mediaType) {
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: track.mediaType == .audio
                    ? [AVFormatIDKey: kAudioFormatLinearPCM] : [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
                let provider = reader.outputProvider(for: output)
                try reader.start()
                var count = 0, seconds = 0.0
                while let buffer = try await provider.next() {
                    count += 1
                    // A decoded picture has no duration.
                    seconds = max(seconds, (buffer.duration.isNumeric ? buffer.presentationTimeStamp + buffer.duration : buffer.presentationTimeStamp).seconds)
                }
                #expect(count > 0 && abs(seconds - (session.info.duration ?? 0)) < 0.12, "\(track.mediaType.rawValue): \(count) buffers to \(seconds) s")
            }
        }
    }
    #endif
}

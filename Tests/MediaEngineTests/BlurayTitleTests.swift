import Foundation
import Testing
@testable import MediaEngine
#if os(macOS)
import AVFoundation
#endif

private func be(_ value: Int64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> Int64(8 * (count - 1 - $0))) } }

/// A playlist file as a disc has it: the play items, then the marks (the play item and its time on the clip's clock, and the type).
private func playlistFile(_ items: [BlurayPlaylist.Item], marks: [(item: Int, time: Int64, type: Int64)] = []) -> Data {
    var list: [UInt8] = be(0, 2) + be(Int64(items.count), 2) + be(0, 2)
    for item in items {
        let body = Array((item.clip + "M2TS").utf8) + be(1, 2) + be(0, 1) + be(item.start / 2, 4) + be(item.end / 2, 4) + be(0, 12)
        list += be(Int64(body.count), 2) + body
    }
    list = be(Int64(list.count), 4) + list
    var table = be(Int64(marks.count), 2)
    for mark in marks { table += be(0, 1) + be(mark.type, 1) + be(Int64(mark.item), 2) + be(mark.time / 2, 4) + be(0xFFFF, 2) + be(0, 4) }
    table = be(Int64(table.count), 4) + table
    let head = Array("MPLS0200".utf8) + be(40, 4) + be(Int64(40 + list.count), 4) + be(0, 4) + [UInt8](repeating: 0, count: 20)
    return Data(head + list + table)
}

/// `fixture-ts` cut at its second keyframe into two stream files with a clock of their own each, as a disc would have them.
private struct Disc {
    let whole: Data, files: [Data], points: [[DiscInfo.EntryPoint]], items: [BlurayPlaylist.Item]
    func source(_ order: [Int]) throws -> BlurayTitleByteSource {
        try BlurayTitleByteSource(playlist: BlurayPlaylist(items: order.map { items[$0] }, chapters: [0, 1.5]),
                                  clips: order.map { (ServerLikeSource(files[$0]), DiscInfo.entryPoints(blurayClipInfo: clipInfo(points[$0]))) })
    }
}

private func makeDisc() throws -> Disc {
    let whole = try bluRayStream(), pid = 0x100
    let exact = keyframes(of: whole, pid: pid, exact: true)
    try #require(exact.count == 3)
    // The second file gets the stream's tables in front, as every stream file begins with them.
    let tables = whole.prefix(Int(exact[0].offset))
    let cut = Int(exact[1].offset)
    let files = [Data(whole[0..<cut]), Data(tables + whole[cut...])]
    let last = exact[0].time + 3 * 90_000                            // the stream's 75 pictures
    return Disc(whole: whole, files: files, points: files.map { keyframes(of: $0, pid: pid) },
                items: [BlurayPlaylist.Item(clip: "00001", start: exact[0].time, end: exact[1].time), BlurayPlaylist.Item(clip: "00002", start: exact[1].time, end: last)])
}

/// A film a Blu-ray keeps in several stream files (the app's Jira EGA-35), on a disc made from `fixture-ts`.
@Suite("Blu-ray films in several files", .timeLimit(.minutes(2)))
struct BlurayTitleTests {
    private typealias Item = BlurayPlaylist.Item

    @Test("a playlist's items and chapters; anything cut, damaged or of another kind gives none")
    func parses() throws {
        let items = [Item(clip: "00055", start: 54_000_000, end: 54_900_000), Item(clip: "00056", start: 900_000, end: 2_700_000)]
        let data = playlistFile(items, marks: [(0, 54_000_000, 1), (0, 54_450_000, 1), (1, 900_000, 1), (1, 1_000_000, 2), (1, 1_800_000, 1), (7, 0, 1)])
        let playlist = try #require(BlurayPlaylist(data: data))
        #expect(playlist.items == items && playlist.duration == 30)
        #expect(playlist.chapters == [0, 5, 10, 20], "a mark of another type and one of a missing item are left out")
        #expect(BlurayPlaylist(data: Data("HDMV0200".utf8)) == nil && BlurayPlaylist(data: Data()) == nil)
        for length in 0..<data.count { _ = BlurayPlaylist(data: data.prefix(length)) }
        var random = SplitMix64(state: 35)
        for _ in 0..<500 {
            var bytes = [UInt8](data)
            for _ in 0..<4 { bytes[Int(random.next() % UInt64(bytes.count - 4)) + 4] = UInt8(truncatingIfNeeded: random.next()) }
            _ = BlurayPlaylist(data: Data(bytes))
        }
    }

    @Test("which playlist a stream file plays: the film it is a part of, and nothing for a film or an episode of its own")
    func choosesTheFilm() {
        func list(_ parts: (String, Double)...) -> BlurayPlaylist { BlurayPlaylist(items: parts.map { Item(clip: $0.0, start: 0, end: Int64($0.1 * 90_000)) }) }
        let film = list(("00001", 3600), ("00002", 600), ("00003", 3000)), shorter = list(("00001", 3600), ("00003", 3000))
        let loop = list(("00001", 3600), ("00001", 3600), ("00009", 5000)), trailer = list(("00020", 120))
        #expect(BlurayPlaylist.film(ofClip: "00001", in: [trailer, shorter, loop, film]) == film, "the longest, not the one that repeats")
        #expect(BlurayPlaylist.film(ofClip: "00002", in: [shorter, film]) == film)
        #expect(BlurayPlaylist.film(ofClip: "00020", in: [film, trailer]) == nil && BlurayPlaylist.film(ofClip: "00077", in: [film]) == nil)
        let first = list(("00031", 1400)), all = list(("00031", 1400), ("00032", 1400))
        #expect(BlurayPlaylist.film(ofClip: "00031", in: [all, first]) == nil, "an episode with a playlist of its own plays alone")
        #expect(BlurayPlaylist.film(ofClip: "00041", in: [list(("00040", 20), ("00041", 7000))]) == nil, "a logo before the film does not change it")
    }

    private func pictures(_ reader: PacketReader, _ stream: Int) throws -> [MediaPacket] {
        reader.limit(to: [stream])
        var result: [MediaPacket] = []
        while let packet = try reader.next() { if packet.stream == stream { result.append(packet) } }
        return result
    }

    @Test("two files as one film: the same pictures at the same times as the uncut stream, the playlist's length and chapters, jumps into either file")
    func joins() async throws {
        let disc = try makeDisc()
        let session = try await PlaybackSession(source: MediaSource(byteSource: disc.source([0, 1])),
                                                disc: DiscInfo.Facts(entryPoints: disc.points[0]))         // the opened file's: not taken for the title
        defer { session.close() }
        let video = try #require(session.info.videoTracks.first)
        #expect(abs((session.info.duration ?? 0) - disc.items.reduce(0) { $0 + $1.duration }) < 0.001)
        #expect(session.info.chapters.map(\.start) == [0, 1.5])

        let joined = try PacketReader(source: session.source.byteSource, cancellation: CancellationFlag())
        let single = try PacketReader(source: ServerLikeSource(disc.whole), cancellation: CancellationFlag())
        let parts = try pictures(joined, video.id), uncut = try pictures(single, video.id)
        #expect(parts.map(\.data) == uncut.map(\.data), "\(parts.count) and \(uncut.count) pictures")
        let shift = uncut[0].pts - parts[0].pts
        #expect(parts[0].pts == 0 && zip(parts, uncut).allSatisfy { abs($1.pts - $0.pts - shift) <= 2 })

        let index = joined.keyframeIndex(stream: video.id).map { Double($0.timestamp) / 90_000 }
        #expect(index.count == 3 && zip(index, [0.0, 1, 2]).allSatisfy { abs($0 - $1) < 0.01 }, "\(index)")
        for (time, landed) in [(2.5, 2.0), (1.2, 1.0), (0.4, 0.0)] {
            try joined.seek(stream: video.id, to: Int64(time * 90_000))
            let first = try #require(try joined.next())
            #expect(first.isKeyframe && abs(Double(first.pts) / 90_000 - landed) < 0.01, "\(time) landed at \(Double(first.pts) / 90_000)")
        }
    }

    @Test("parts whose clocks jump, and a part that is a stretch of its file: one timeline from 0, nothing from outside the stretch")
    func clocksAndStretches() throws {
        let disc = try makeDisc()
        let swapped = try PacketReader(source: try disc.source([1, 0]), cancellation: CancellationFlag())
        let stream = try #require((0..<swapped.streamCount).first { swapped.parameters($0).pointee.codec_type.rawValue == 0 })
        let pictures = try pictures(swapped, stream)
        let second = disc.items[1].duration
        #expect(pictures[0].pts == 0)
        #expect(pictures.contains { abs(Double($0.pts) / 90_000 - second) < 0.01 }, "the first file's pictures follow at \(second) s")
        #expect(pictures.filter(\.isKeyframe).count == 3)

        // From the second second of the uncut stream to its third.
        let exact = keyframes(of: disc.whole, pid: 0x100, exact: true), points = keyframes(of: disc.whole, pid: 0x100)
        let item = Item(clip: "00001", start: exact[1].time, end: exact[2].time)
        let part = try BlurayTitleByteSource(playlist: BlurayPlaylist(items: [item, item]), clips: [(ServerLikeSource(disc.whole), points), (ServerLikeSource(disc.whole), points)])
        let twice = try self.pictures(PacketReader(source: part, cancellation: CancellationFlag()), stream)
        let times = twice.map { Double($0.pts) / 90_000 }
        #expect(twice.count % 2 == 0 && times.allSatisfy { $0 >= 0 && $0 < item.duration * 2 }, "\(times.first ?? -1) to \(times.last ?? -1)")
        #expect(twice.prefix(twice.count / 2).map(\.data) == twice.suffix(twice.count / 2).map(\.data))
    }

    @Test("the remuxer's pieces hold every packet of the film once, on one timeline, across files whose clocks jump back", arguments: [[0, 1], [1, 0]])
    func remuxes(order: [Int]) async throws {
        let source = try makeDisc().source(order)
        let info = try await MediaSource(byteSource: source).probe()
        let reader = try PacketReader(source: source, cancellation: CancellationFlag())
        var expected: [Int: Int] = [:]
        while let packet = try reader.next() { expected[packet.stream, default: 0] += 1 }
        let session = try RemuxSession(source: source, info: info, cancellation: CancellationFlag(), maxSegmentBytes: 60_000)
        #expect(session.plan.segments.count >= 2 && abs(session.plan.totalDuration - 3) < 0.01, "\(session.plan.segments)")
        for track in info.tracks where session.hasOutput(track.id) {
            let prefix = track.kind == .video ? "video" : "audio-\(track.id)"
            var samples = 0, previousEnd: UInt64?
            // The last piece first, as after a jump: each is built by itself.
            let pieces = try session.plan.segments.indices.reversed().map { try facts(#require(try session.resource(path: "\(prefix)-\($0).m4s")).data) }
            for (index, fact) in pieces.reversed().enumerated() {
                samples += fact.sampleCount
                if let previousEnd {
                    let gap = Double(Int64(fact.baseDecodeTime) - Int64(previousEnd)) / Double(session.timescale(track.id))
                    #expect(abs(gap) < 0.07, "\(prefix), piece \(index): \(gap) s")
                }
                previousEnd = fact.baseDecodeTime + fact.totalDuration
            }
            #expect(samples == expected[track.id], "\(prefix): \(samples) samples, \(expected[track.id] ?? -1) packets")
        }
    }

    @Test("without a file or its keyframes the film is not joined (the opened file then plays alone)")
    func refuses() throws {
        let disc = try makeDisc()
        let playlist = BlurayPlaylist(items: disc.items)
        #expect(throws: MediaError.self) { try BlurayTitleByteSource(playlist: playlist, clips: [(ServerLikeSource(disc.files[0]), disc.points[0])]) }
        #expect(throws: MediaError.self) { try BlurayTitleByteSource(playlist: playlist, clips: [(ServerLikeSource(disc.files[0]), disc.points[0]), (ServerLikeSource(disc.files[1]), [])]) }
        #expect(throws: MediaError.self) { try BlurayTitleByteSource(playlist: playlist, clips: [(ServerLikeSource(disc.files[0]), disc.points[0]), (ServerLikeSource(Data()), disc.points[1])]) }
        #expect(BlurayPlaylist.folder(forStream: URL(fileURLWithPath: "/a/BDMV/STREAM/00001.m2ts"))?.path.hasSuffix("/a/BDMV/PLAYLIST") == true)
        #expect(BlurayPlaylist.folder(forStream: URL(fileURLWithPath: "/a/film.m2ts")) == nil)
    }
}

#if os(macOS)
/// The joined film in AVPlayer, as Eiga plays an H.264 Blu-ray (a playback suite: muted, alone on the machine).
@Suite("Blu-ray films in several files, in AVPlayer", .serialized)
struct BlurayTitlePlaybackTests {
    @Test("plays across the join, jumps into either file and reaches the end", arguments: [[0, 1], [1, 0]])
    func plays(order: [Int]) async throws {
        let session = try await PlaybackSession(source: MediaSource(byteSource: try makeDisc().source(order)))
        defer { session.close() }
        let item = try await session.makePlayerItem()
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        #expect(player.isMuted)
        try #require(await waitUntil(30) { item.status != .unknown } && item.status == .readyToPlay, "\(String(describing: item.error))")
        #expect(abs(item.duration.seconds - 3) < 0.1, "\(item.duration.seconds)")
        player.play()
        for target in [2.2, 0.4, 1.6] {
            await item.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            #expect(await waitUntil(30) { item.currentTime().seconds > target + 0.1 && player.timeControlStatus == .playing }, "after a jump to \(target): \(item.currentTime().seconds)")
        }
        #expect(await waitUntil(30) { item.currentTime().seconds >= item.duration.seconds - 0.15 }, "stopped at \(item.currentTime().seconds)")
        #expect(item.error == nil, "\(String(describing: item.error))")
        player.pause()
    }
}
#endif

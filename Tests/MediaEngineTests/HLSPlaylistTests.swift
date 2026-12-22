import Foundation
import Testing
@testable import MediaEngine

/// The HLS text the remuxer serves to AVPlayer: the main playlist with its renditions and the media playlists.
@Suite("HLS playlists")
struct HLSPlaylistTests {
    private func audio(_ id: Int, _ name: String, isDefault: Bool = false, autoselect: Bool = true) -> HLSPlaylists.AudioRendition {
        HLSPlaylists.AudioRendition(id: id, name: name, language: "en", channels: 2, codecs: "mp4a.40.2", isDefault: isDefault,
                                    autoselect: autoselect)
    }

    private func lines(_ text: String) -> [String] { text.split(separator: "\n").map(String.init) }

    @Test("sound only (the engine's own player): the one variant names the audio group, so a chosen track is the one that plays")
    func soundOnly() {
        let text = HLSPlaylists.master(video: nil, audio: [audio(3, "Hungarian", isDefault: true), audio(4, "English")], videoPlaylist: "",
                                       audioPlaylist: { "audio-\($0).m3u8" })
        let variant = lines(text).first { $0.hasPrefix("#EXT-X-STREAM-INF:") }
        #expect(variant?.contains("AUDIO=\"audio\"") == true, "the bug of 2026-11-17: the variant did not name its group")
        #expect(lines(text).last == "audio-3.m3u8", "the first track's playlist is the variant's own")
        #expect(lines(text).filter { $0.hasPrefix("#EXT-X-MEDIA:TYPE=AUDIO") }.count == 2)
    }

    @Test("with a picture: every track in its group, the variant names both groups, copies and forced subtitles chosen as they should")
    func full() {
        let video = HLSPlaylists.VideoRendition(codecs: "avc1.640028", width: 1920, height: 1080, frameRate: 23.976, range: "PQ",
                                                bandwidth: 8_000_000, averageBandwidth: 5_000_000)
        let subtitles = [HLSPlaylists.SubtitleRendition(id: 7, name: "Signs \"and\" songs", language: "en", isDefault: false, isForced: true,
                                                        isHearingImpaired: false),
                         HLSPlaylists.SubtitleRendition(id: 8, name: "SDH", language: "en", isDefault: false, isForced: false,
                                                        isHearingImpaired: true)]
        let text = HLSPlaylists.master(video: video, audio: [audio(1, "Main", isDefault: true), audio(2, HLSPlaylists.soundCopyName("Main", slot: 0),
                                       autoselect: false)], subtitles: subtitles, videoPlaylist: "video.m3u8",
                                       audioPlaylist: { "a\($0).m3u8" }, subtitlePlaylist: { "s\($0).m3u8" })
        let all = lines(text)
        let variant = all.first { $0.hasPrefix("#EXT-X-STREAM-INF:") } ?? ""
        #expect(variant.contains("AUDIO=\"audio\"") && variant.contains("SUBTITLES=\"subs\"") && variant.contains("VIDEO-RANGE=PQ"))
        #expect(variant.contains("CODECS=\"avc1.640028,mp4a.40.2\"") && variant.contains("FRAME-RATE=23.976"))
        #expect(variant.contains("BANDWIDTH=8000000,") && variant.contains("AVERAGE-BANDWIDTH=5000000"), "the peak and the average apart")
        #expect(all.last == "video.m3u8")
        let copy = all.first { $0.contains("processed 1") } ?? ""
        #expect(copy.contains("DEFAULT=NO") && copy.contains("AUTOSELECT=NO"), "the player never picks a processed copy by itself")
        let forced = all.first { $0.contains("FORCED=YES") } ?? ""
        #expect(forced.contains("AUTOSELECT=YES") && forced.contains("NAME=\"Signs 'and' songs\""), "quotes cannot break the attribute")
        #expect(all.contains { $0.contains("SDH") && $0.contains("public.accessibility.transcribes-spoken-dialog") })
    }

    @Test("a media playlist marks the parts an audio file does not reach as gaps (and says version 8 then); the target is the longest part")
    func gaps() throws {
        let plan = SegmentPlan(segments: [.init(index: 0, start: 0, end: 4.2), .init(index: 1, start: 4.2, end: 10.5),
                                          .init(index: 2, start: 10.5, end: 12)], totalDuration: 12)
        let all = lines(HLSPlaylists.media(plan: plan, initURI: "init.mp4", gaps: [1], segmentURI: { "p\($0).m4s" }))
        #expect(all.contains("#EXT-X-VERSION:8") && all.contains("#EXT-X-TARGETDURATION:7") && all.contains("#EXT-X-MAP:URI=\"init.mp4\""))
        let gap = try #require(all.firstIndex(of: "#EXT-X-GAP"))
        #expect(all[gap + 2] == "p1.m4s", "the gap mark stands before the part it marks")
        #expect(all.last == "#EXT-X-ENDLIST")
        #expect(!lines(HLSPlaylists.media(plan: plan, initURI: "i", segmentURI: { "\($0)" })).contains("#EXT-X-GAP"))
    }
}

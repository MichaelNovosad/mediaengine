import Foundation
import Testing
@testable import MediaEngine

/// The built pieces kept for the player stay within their budgets, and what the player needs next stays.
@Suite("Built pieces' budget")
struct FragmentBudgetTests {
    private typealias Key = RemuxSession.CacheKey
    private static let video = 0, sound = 1

    private func cache(focus: Int = 0) -> RemuxSession.FragmentCache {
        var cache = RemuxSession.FragmentCache()
        cache.videoStream = Self.video
        cache.focus = focus
        return cache
    }

    private func pieces(_ cache: RemuxSession.FragmentCache, of stream: Int) -> [Int] {
        cache.entries.keys.filter { $0.stream == stream }.map(\.segment).sorted()
    }

    @Test("over the picture's budget, pieces behind the player or far ahead go first, even when a near one is older")
    func farFirst() {
        var cache = cache(focus: 5)
        for segment in [6, 5, 1, 7] { cache.insert(Key(stream: Self.video, segment: segment), Data(count: 100), budget: 300, audioBudget: 1_000) }
        #expect(pieces(cache, of: Self.video) == [5, 6, 7])
        #expect(cache.videoBytes == 300)
        cache.insert(Key(stream: Self.video, segment: 8), Data(count: 100), budget: 300, audioBudget: 1_000)
        #expect(pieces(cache, of: Self.video) == [5, 7, 8], "then the oldest, but never the piece the player asked for")
    }

    @Test("the piece just built, the one the player asked for and a prepared one stay, even over the budget")
    func kept() {
        var cache = cache(focus: 2)
        cache.held = 9
        for segment in [9, 2, 4] { cache.insert(Key(stream: Self.video, segment: segment), Data(count: 100), budget: 100, audioBudget: 1_000) }
        #expect(pieces(cache, of: Self.video) == [2, 4, 9])
        #expect(cache.videoBytes == 300, "over the budget only by what must stay")
    }

    @Test("sound has a budget of its own, oldest first, and does not push out pictures")
    func sound() {
        var cache = cache()
        cache.insert(Key(stream: Self.video, segment: 0), Data(count: 100), budget: 100, audioBudget: 250)
        for segment in 0..<3 { cache.insert(Key(stream: Self.sound, segment: segment), Data(count: 100), budget: 100, audioBudget: 250) }
        #expect(pieces(cache, of: Self.sound) == [1, 2])
        #expect(cache.audioBytes == 200 && cache.videoBytes == 100)
    }

    @Test("a piece built again counts once; a stream's pieces can be dropped, and all of them")
    func counting() {
        var cache = cache()
        let key = Key(stream: Self.sound, segment: 3)
        cache.insert(key, Data(count: 100), budget: 1_000, audioBudget: 1_000)
        cache.insert(key, Data(count: 60), budget: 1_000, audioBudget: 1_000)
        #expect(cache.audioBytes == 60 && cache.order.count == 1)
        cache.insert(Key(stream: Self.video, segment: 0), Data(count: 100), budget: 1_000, audioBudget: 1_000)
        cache.removeAll { $0.stream == Self.sound }
        #expect(cache.audioBytes == 0 && cache.bytes == 100)
        cache.removeAll()
        #expect(cache.bytes == 0 && cache.entries.isEmpty && cache.order.isEmpty)
    }

    @Test("a session with a tiny budget keeps a few pictures while the player jumps about, and nothing after closing")
    func session() async throws {
        let info = try await Fixture.probe("fixture-subs-long")
        let session = try RemuxSession(source: FileByteSource(url: Fixture.url("fixture-subs-long")), info: info,
                                       cancellation: CancellationFlag(), cacheBudget: 1, maxSegmentBytes: 64 << 10)
        let video = try #require(info.videoTracks.first?.id)
        let count = session.plan.segments.count
        try #require(count >= 5, "\(count) pieces")
        for number in [0, count - 1, 2, 1, count / 2, 3, 0] {
            _ = try #require(try session.resource(path: "video-\(number).m4s"))
            let built = (0..<count).filter { session.isBuilt(stream: video, segment: $0) }
            #expect(built.count <= 3, "pieces \(built) kept after asking for \(number)")
            #expect(built.contains(number), "the piece asked for stays")
        }
        session.close()
        #expect(session.cachedBytes == 0)
    }
}

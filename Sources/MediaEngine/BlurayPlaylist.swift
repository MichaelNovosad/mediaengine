import Foundation

/// A Blu-ray playlist (`BDMV/PLAYLIST/00800.mpls`): the stream files a title plays, in order, and its chapters. Most films are one stream
/// file; some are cut into several (a long film, or one whose versions share parts), and one of those files alone is a part of
/// the film. ``BlurayTitleByteSource`` plays such a playlist as one film.
///
/// The layout, from the public descriptions (the pages MPLS, PlayList, PlayItem and PlayListMark of the wiki `lw/BluRay` on GitHub, and
/// Wikibooks' "mpls"; the format book is licensed and was not read): "MPLS" with a version; at bytes 8 and 12 the starts of the play items and
/// of the marks; a play item is a length, the clip's five digits, "M2TS", two bytes whose low four bits say how it joins the one before, a
/// byte, and its start and end in 45 kHz ticks; a mark is 14 bytes: a reserved byte, its type (1: a chapter), the play item, and its time.
/// **Not checked against a real disc yet** (2026-12-16: the owner's share was not mounted).
public struct BlurayPlaylist: Sendable, Equatable {
    /// A part of a stream file.
    public struct Item: Sendable, Equatable {
        /// The clip's name, five digits: `BDMV/STREAM/00055.m2ts` and `BDMV/CLIPINF/00055.clpi`.
        public let clip: String
        /// Where the part starts and ends on the stream file's own clock, in 90 kHz ticks.
        public let start: Int64
        public let end: Int64
        public var duration: TimeInterval { Double(end - start) / 90_000 }

        public init(clip: String, start: Int64, end: Int64) {
            self.clip = clip
            self.start = start
            self.end = end
        }
    }

    public let items: [Item]
    /// Where the chapters start on the playlist's timeline.
    public let chapters: [TimeInterval]
    public var duration: TimeInterval { items.reduce(0) { $0 + $1.duration } }

    public init(items: [Item], chapters: [TimeInterval] = []) {
        self.items = items
        self.chapters = chapters
    }

    /// `nil` when the data is not a playlist, or one that cannot be read to its end.
    public init?(data: Data) {
        let bytes = [UInt8](data)
        func value(_ at: Int, _ count: Int) -> Int64? {
            guard at >= 0, at + count <= bytes.count else { return nil }
            return bytes[at..<(at + count)].reduce(Int64(0)) { $0 << 8 | Int64($1) }
        }
        guard bytes.count >= 20, bytes[0..<4].elementsEqual("MPLS".utf8), let list = value(8, 4).map(Int.init), let count = value(list + 6, 2) else { return nil }
        var items: [Item] = [], at = list + 10
        for _ in 0..<count {
            guard let length = value(at, 2).map(Int.init), length >= 20, at + 2 + length <= bytes.count,
                  let start = value(at + 14, 4), let end = value(at + 18, 4), end > start else { return nil }
            let name = String(decoding: bytes[(at + 2)..<(at + 7)], as: UTF8.self)
            guard name.allSatisfy(\.isNumber) else { return nil }
            items.append(Item(clip: name, start: start * 2, end: end * 2))
            at += 2 + length
        }
        guard !items.isEmpty else { return nil }

        var chapters: [TimeInterval] = []
        if let marks = value(12, 4).map(Int.init), marks > 0, let number = value(marks + 4, 2) {
            let starts = items.reduce(into: [0.0]) { $0.append(($0.last ?? 0) + $1.duration) }
            for index in 0..<Int(number) {
                let mark = marks + 6 + 14 * index
                guard let type = value(mark + 1, 1), let item = value(mark + 2, 2).map(Int.init), let time = value(mark + 4, 4) else { break }
                guard type == 1, items.indices.contains(item) else { continue }
                let within = Double(time * 2 - items[item].start) / 90_000
                if within >= 0, within <= items[item].duration { chapters.append(starts[item] + within) }
            }
        }
        self.items = items
        self.chapters = chapters.sorted()
    }

    /// The playlist to play for a stream file that was opened, when the file is only a part of a film: the longest one that has the clip,
    /// plays no clip twice (a menu's loop does) and is mostly other clips too. `nil` when the file is a film of its own: it fills a playlist
    /// alone (an episode beside a "play all"), or nearly does (a studio's logo before it).
    public static func film(ofClip clip: String, in playlists: [BlurayPlaylist]) -> BlurayPlaylist? {
        let own = playlists.filter { $0.items.contains { $0.clip == clip } }
        guard !own.contains(where: { $0.isFilm(ofClip: clip) }) else { return nil }
        let whole = own.filter { $0.items.count > 1 && Set($0.items.map(\.clip)).count == $0.items.count }
            .max { ($0.duration, $0.chapters.count) < ($1.duration, $1.chapters.count) }
        guard let whole, let part = whole.items.first(where: { $0.clip == clip }), part.duration < whole.duration * 0.95 else { return nil }
        return whole
    }

    /// Whether the playlist plays this one clip and nothing else, for long enough to be a film or an episode.
    public func isFilm(ofClip clip: String) -> Bool { items.count == 1 && items[0].clip == clip && duration >= 300 }

    /// The folder with a disc's playlists for one of its stream files: `…/BDMV/PLAYLIST` for `…/BDMV/STREAM/00055.m2ts`.
    public static func folder(forStream url: URL) -> URL? {
        DiscInfo.clipInfoLocation(forStream: url)?.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("PLAYLIST", isDirectory: true)
    }
}

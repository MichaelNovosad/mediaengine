import Foundation

/// Lines of a subtitle track as the samples of an MP4 text track (3GPP Timed Text, `tx3g`): one after another, never two at once. Lines that
/// overlap share a sample for as long as both show.
struct TimedTextTrack {
    struct Sample: Equatable {
        /// Milliseconds on the film's timeline.
        var start: Int64
        var end: Int64
        var text: String
        /// A length in two bytes, then the text.
        var data: Data {
            let bytes = Array(text.utf8.prefix(Int(UInt16.max)))
            return Data([UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)] + bytes)
        }
    }

    private var lines: [Sample] = []
    private var written: Int64 = 0

    mutating func add(_ cue: SubtitleCue) {
        let text = PlaybackSession.plain(cue.text, keepingLines: true)
        let start = Int64((cue.start * 1000).rounded()), end = Int64((cue.end * 1000).rounded())
        if !text.isEmpty, end > max(start, written) { lines.append(Sample(start: start, end: end, text: text)) }
    }

    /// The samples that end by `time`, when every line that starts before it has been added.
    mutating func samples(until time: Int64) -> [Sample] {
        var samples: [Sample] = []
        while let start = lines.map({ max($0.start, written) }).min() {
            let end = lines.flatMap { [$0.start, $0.end] }.filter { $0 > start }.min() ?? start
            guard end > start, end <= time else { break }
            var shown: [String] = []
            for line in lines where line.start <= start && !shown.contains(line.text) { shown.append(line.text) }
            samples.append(Sample(start: start, end: end, text: shown.joined(separator: "\n")))
            written = end
            lines.removeAll { $0.end <= written }
        }
        return samples
    }

    /// The track's description (the part of the `tx3g` sample entry that FFmpeg leaves to its caller): white text without a box behind it,
    /// at the bottom in the middle.
    static let description: Data = {
        let font = Array("Helvetica".utf8)
        var bytes: [UInt8] = [0, 0, 0, 0, 1, 0xFF, 0, 0, 0, 0]                   // flags, centred, at the bottom, no background
        bytes += [0, 0, 0, 0, 0, 0, 0, 0]                                        // the text box: the whole track
        bytes += [0, 0, 0, 0, 0, 1, 0, 18, 0xFF, 0xFF, 0xFF, 0xFF]               // characters, font 1, plain, size, colour
        bytes += [0, 0, 0, UInt8(8 + 2 + 3 + font.count)] + Array("ftab".utf8) + [0, 1, 0, 1, UInt8(font.count)] + font
        return Data(bytes)
    }()
}

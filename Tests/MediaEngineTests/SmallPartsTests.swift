import Foundation
import Testing
@testable import MediaEngine

/// Picture sizes read from headers (cover art and attached pictures), without decoding.
@Suite("Image headers")
struct ImageHeaderTests {
    private func size(_ bytes: [UInt8]) -> (width: Int, height: Int)? {
        bytes.withUnsafeBufferPointer { ImageHeader.size(of: $0) }
    }

    @Test("PNG: the width and height of its IHDR chunk")
    func png() {
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52,
                            0, 0, 0x07, 0x80, 0, 0, 0x04, 0x38, 8, 2, 0, 0, 0]
        #expect(size(png).map { [$0.width, $0.height] } == [1920, 1080])
        #expect(size(Array(png.prefix(20))) == nil, "a cut-off header gives nothing")
    }

    @Test("JPEG: the frame header after other segments, fill bytes and a Huffman table, which looks like one but is not")
    func jpeg() {
        let app0: [UInt8] = [0xFF, 0xE0, 0, 16] + Array(repeating: 0, count: 14)
        let huffman: [UInt8] = [0xFF, 0xC4, 0, 6, 1, 2, 3, 4]
        let frame: [UInt8] = [0xFF, 0xC2, 0, 11, 8, 0x02, 0xD0, 0x05, 0x00, 3, 0, 0, 0]  // progressive, 1280 × 720
        let jpeg = [0xFF, 0xD8] + app0 + [0xFF, 0xFF] + huffman + frame
        #expect(size(jpeg).map { [$0.width, $0.height] } == [1280, 720])
        #expect(size([0xFF, 0xD8] + app0 + [0xFF, 0xDA, 0, 2, 0, 0]) == nil, "the data starts without a frame header")
        #expect(size([0xFF, 0xD8, 0x00, 0x11, 0x22, 0x33]) == nil, "bytes that are not a segment")
    }

    @Test("anything else, and zero sizes, give nothing")
    func neither() {
        #expect(size(Array("GIF89a and more bytes here".utf8)) == nil)
        #expect(size([]) == nil)
        #expect(size([0xFF, 0xD8, 0xFF, 0xC0, 0, 11, 8, 0, 0, 0x05, 0x00, 3]) == nil, "a height of 0")
    }
}

/// Text subtitles turned into an ASS script for the engine's own drawing.
@Suite("Cue scripts")
struct CueScriptTests {
    @Test("cue text: italic, bold and underline become ASS tags; braces and entities cannot start an override block")
    func text() {
        #expect(CueScript.assText(fromCue: "<i>Hello</i> <b>you</b> <u>there</u>") == "{\\i1}Hello{\\i0} {\\b1}you{\\b} {\\u1}there{\\u0}",
                "the end of bold is the style's own weight: the person may have made all lines bold")
        #expect(CueScript.assText(fromCue: "{\\pos(1,1)}a &lt;b&gt; &amp; c&nbsp;d") == "(\\pos(1,1))a <b> & c\u{00A0}d")
        #expect(CueScript.assText(fromCue: "one\r\ntwo\nthree") == "one\\Ntwo\\Nthree")
    }

    @Test("times as H:MM:SS.cc, rounded to hundredths, never negative")
    func times() {
        #expect(CueScript.time(0) == "0:00:00.00")
        #expect(CueScript.time(3_723.456) == "1:02:03.46")
        #expect(CueScript.time(59.999) == "0:01:00.00")
        #expect(CueScript.time(-2) == "0:00:00.00")
    }

    @Test("a script lists its cues in time order, each lasting at least a hundredth of a second")
    func script() {
        let cues = [SubtitleCue(start: 5, end: 6, text: "second"), SubtitleCue(start: 1, end: 1, text: "first")]
        let events = CueScript.script(cues: cues).split(separator: "\n").filter { $0.hasPrefix("Dialogue:") }
        #expect(events == ["Dialogue: 0,0:00:01.00,0:00:01.01,Default,,0,0,0,,first",
                           "Dialogue: 0,0:00:05.00,0:00:06.00,Default,,0,0,0,,second"])
        #expect(CueScript.script(cues: []).hasPrefix("[Script Info]"))
    }
}

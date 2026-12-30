import CoreGraphics
import Foundation
import Testing
@testable import MediaEngine

/// A small picture on the screen (a wide film in a tall window): dialogue that can still be read, and dialogue below the picture (the app's
/// Jira EGA-242). A script 360 lines high, its dialogue 20 of them, drawn with a font of solid blocks, one after the other in time.
@Suite("Subtitles of a small picture: a least size and the room below", .fontsAreReady)
struct SubtitleRoomTests {
    private static let picture = (width: 640, height: 360)

    private func script(_ lines: [String], dialogue: Int = 20) -> String {
        """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 640
        PlayResY: 360

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Media Blocks,\(dialogue),&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,2,0,0,12,1
        Style: Title,Media Blocks,60,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,2,0,0,12,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        \(lines.enumerated().map { "Dialogue: 0,0:00:0\($0.offset).00,0:00:0\($0.offset).90,\($0.element)" }.joined(separator: "\n"))
        """
    }

    private func renderer(_ script: String) throws -> SubtitleRenderer {
        let backend = try #require(ASSBackend(script: Data(script.utf8), fonts: try blockFont(), videoSize: CGSize(width: 640, height: 360)))
        return SubtitleRenderer(backend: backend, loader: nil, cancellation: CancellationFlag(), offset: { 0 })
    }

    /// The line that shows `second` seconds into the script, in a picture 640 x 360 with `room` pixels below it.
    private func look(_ renderer: SubtitleRenderer, _ second: Int, room: Int = 0) -> (shot: Shot, roomBelow: Double) {
        let frame = renderer.frame(at: Double(second) + 0.5, size: CGSize(width: 640, height: 360), roomBelow: Double(room))
        return (Shot(images: frame.images.map { ($0.image, $0.frame) }, frame: (640, 360 + 400)), frame.roomBelow)
    }

    private func height(_ shot: Shot) throws -> Int {
        let box = try #require(shot.bounds())
        return box.maxY - box.minY + 1
    }

    private static let mixed = ["Default,,0,0,0,,ABC", "Default,,0,0,0,,{\\pos(320,200)}ABC", "Default,,0,0,0,,{\\move(100,100,100,100)\\k50}AB{\\k50}C",
                                "Default,,0,0,0,,{\\an8}ABC", "Default,,0,0,0,,AB\\NC"]

    @Test("dialogue smaller than the least size is enlarged to it, the viewer's own size on top; signs keep the file's size to the pixel")
    func leastSize() throws {
        let renderer = try renderer(script(Self.mixed))
        defer { renderer.close() }
        let file = (0..<5).map { look(renderer, $0).shot }
        renderer.appearance = SubtitleAppearance(leastLineHeight: 0.1)             // 36 of 360 lines, the file has 20
        let normal = try height(file[0]), large = try height(look(renderer, 0).shot)
        #expect(abs(Double(large) / Double(normal) - 1.8) < 0.12, "\(normal) to \(large)")
        #expect(look(renderer, 1).shot.rgba == file[1].rgba && look(renderer, 2).shot.rgba == file[2].rgba, "signs and karaoke with a place")
        #expect(try height(look(renderer, 3).shot) > normal * 3 / 2, "dialogue at the top too")

        renderer.appearance = SubtitleAppearance(scale: 1.5, leastLineHeight: 0.1)
        #expect(abs(Double(try height(look(renderer, 0).shot)) / Double(normal) - 2.7) < 0.15)
        renderer.appearance = .standard
        for second in 0..<5 { #expect(look(renderer, second).shot.rgba == file[second].rgba, "line \(second): the file's again") }
    }

    @Test("dialogue that is large enough stays as it is, the viewer's own size going for signs too, as without a least size")
    func largeEnough() throws {
        let renderer = try renderer(script(Self.mixed))
        defer { renderer.close() }
        for scale in [1, 1.5] {
            renderer.appearance = SubtitleAppearance(scale: scale)
            let before = (0..<5).map { look(renderer, $0).shot.rgba }
            renderer.appearance = SubtitleAppearance(scale: scale, leastLineHeight: 0.05)
            for second in 0..<5 { #expect(look(renderer, second).shot.rgba == before[second], "scale \(scale), line \(second)") }
        }
    }

    @Test("the size that most lines have decides, not the one of a title or of signs")
    func usualSize() throws {
        let lines = ["Title,,0,0,0,,ABC", "Title,,0,0,0,,{\\pos(1,1)}A", "Title,,0,0,0,,{\\pos(1,1)}B", "Default,,0,0,0,,ABC", "Default,,0,0,0,,CBA"]
        let renderer = try renderer(script(lines))
        defer { renderer.close() }
        let normal = try height(look(renderer, 3).shot)
        renderer.appearance = SubtitleAppearance(leastLineHeight: 0.1)
        #expect(abs(Double(try height(look(renderer, 3).shot)) / Double(normal) - 1.8) < 0.12)
    }

    @Test("a script whose sizes make no sense is not blown up without end")
    func tinyScript() throws {
        let renderer = try renderer(script(["Default,,0,0,0,,ABC"], dialogue: 5))
        defer { renderer.close() }
        let normal = try height(look(renderer, 0).shot)
        renderer.appearance = SubtitleAppearance(leastLineHeight: 0.5)
        #expect(try height(look(renderer, 0).shot) <= normal * 5)
        #expect(SubtitleAppearance(leastLineHeight: .nan).leastLineHeight == nil && SubtitleAppearance(leastLineHeight: -1).isStandard)
        #expect(!SubtitleAppearance(leastLineHeight: 0.1).isStandard)
    }

    @Test("with enough room below, dialogue stands under the picture at one place, one line or two; the top and signs do not move")
    func roomBelow() throws {
        let renderer = try renderer(script(Self.mixed))
        defer { renderer.close() }
        let onPicture = (0..<5).map { look(renderer, $0).shot }
        let one = look(renderer, 0, room: 300), two = look(renderer, 4, room: 300)
        let first = try #require(one.shot.bounds()), second = try #require(two.shot.bounds()), before = try #require(onPicture[0].bounds())
        #expect(first.minY >= 360 && second.minY >= 360, "below the picture: \(first), \(second)")
        #expect(first.maxY == second.maxY, "the last line is always at the same height")
        #expect(one.roomBelow == two.roomBelow && one.roomBelow == Double(first.maxY - before.maxY), "moved down by the room that is used")
        #expect(one.roomBelow < 80, "right below the picture, not at the end of the room: \(one.roomBelow)")
        #expect(first.minX == before.minX && first.maxX == before.maxX && first.maxY - first.minY == before.maxY - before.minY, "the same size")
        for second in 1...3 { #expect(look(renderer, second, room: 300).shot.rgba == onPicture[second].rgba, "line \(second) stays on the picture") }

        #expect(look(renderer, 0, room: 20).shot.rgba == onPicture[0].rgba && look(renderer, 0, room: 20).roomBelow == 0, "too little room: on the picture")
        #expect(look(renderer, 0).shot.rgba == onPicture[0].rgba && look(renderer, 0).roomBelow == 0)
    }

    @Test("enlarged dialogue needs more room below, and has it or stays on the picture")
    func largeBelow() throws {
        let renderer = try renderer(script(Self.mixed))
        defer { renderer.close() }
        let small = look(renderer, 4, room: 300).roomBelow
        renderer.appearance = SubtitleAppearance(leastLineHeight: 0.1)
        let two = look(renderer, 4, room: 300)
        let box = try #require(two.shot.bounds())
        #expect(two.roomBelow > small && box.minY >= 360)
        #expect(look(renderer, 4, room: Int(two.roomBelow)).roomBelow == two.roomBelow && look(renderer, 4, room: Int(two.roomBelow) - 1).roomBelow == 0)
    }

    @Test("plain text stands below the picture too; the room is told while no line shows, and a change of it is a change of the frame")
    func plain() throws {
        let renderer = try #require(SubtitleRenderer.sample("Hello"))
        defer { renderer.close() }
        let size = CGSize(width: 640, height: 360)
        let on = renderer.frame(at: 1, size: size), below = renderer.frame(at: 1, size: size, roomBelow: 200)
        let line = try #require(on.images.first).frame, moved = try #require(below.images.first).frame
        #expect(on.roomBelow == 0 && below.changed && moved.minY >= 360 && moved.size == line.size && moved.minY - line.minY == below.roomBelow)
        #expect(!renderer.frame(at: 1, size: size, roomBelow: 200).changed)
        #expect(renderer.frame(at: 1, size: size, roomBelow: .infinity).roomBelow == 0 && renderer.frame(at: 1, size: size, roomBelow: -5).roomBelow == 0)
        let gone = renderer.frame(at: 90_000, size: size, roomBelow: 200)
        #expect(gone.images.isEmpty && gone.roomBelow == below.roomBelow)
    }

    @Test("what makes a line a sign, and the size it sets itself", arguments: [
        ("Words", false, nil), ("{\\an8}Words", false, nil), ("{\\pos(1,2)}Words", true, nil), ("Words {\\i1}and{\\clip(1,2,3,4)} more", true, nil),
        ("{\\k20}Wo{\\k30}rds", false, nil), ("{a plain note}Words", false, nil), ("\\{\\pos(1,2)}", false, nil), ("{\\fs30}Words", false, 30),
        ("{\\b1\\fs12.5\\fscx90}Words", false, 12.5), ("Words {\\fs30}later", false, nil), ("{\\fs+5}Words", false, nil), ("{\\fsp3}Words", false, nil),
        ("{\\p1}m 0 0 l 1 1{\\p0}", true, nil), ("{\\org(0,0)", true, nil), ("", false, nil), ("\\", false, nil),
    ] as [(String, Bool, Double?)])
    func reading(text: String, isSign: Bool, size: Double?) {
        let read = Array(text.utf8).withUnsafeBufferPointer(DialogueLines.read)
        #expect(read.isSign == isSign && read.size == size, "\(read)")
    }
}

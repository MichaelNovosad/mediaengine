import CoreGraphics
import Foundation
internal import LibASS
import Synchronization

/// Messages libass prints (font selection, script problems), kept for diagnostics and tests.
final class ASSMessageLog: @unchecked Sendable {
    private let lines = Mutex<[String]>([])
    private static let limit = 400

    func add(_ line: String) {
        lines.withLock { lines in
            if lines.count >= Self.limit { lines.removeFirst(Self.limit / 4) }
            lines.append(line)
        }
    }

    var all: [String] { lines.withLock { $0 } }
}

/// Formats and stores one libass message. (The callback itself is a closure written where it is passed: a C `va_list`
/// parameter can be named only in the position of an imported function pointer.)
private func record(_ level: Int32, _ format: UnsafePointer<CChar>?, _ arguments: CVaListPointer?, _ data: UnsafeMutableRawPointer?) {
    guard let format, let arguments, let data else { return }
    var buffer = [CChar](repeating: 0, count: 1024)
    _ = vsnprintf(&buffer, buffer.count, format, arguments)
    let text = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    Unmanaged<ASSMessageLog>.fromOpaque(data).takeUnretainedValue().add("[\(level)] \(text)")
}

/// libass: one library, one renderer and one track. Not thread-safe; ``SubtitleRenderer`` serialises access.
///
/// Fonts come from the container's attachments (added here) and from the system through the CoreText font provider,
/// which also finds fallbacks for CJK, Indic and other scripts; letters the system has only in a font libass cannot open
/// come from ``SystemLetters``. Shaping goes through HarfBuzz and bidirectional text through FriBidi inside libass.
final class ASSRenderCore {
    /// What one frame of subtitles looks like: a single image over the union of everything libass drew.
    struct Rendered {
        var image: CGImage
        var frame: CGRect
    }

    let log = ASSMessageLog()
    private let library: OpaquePointer
    /// `nil` only when libass could not start again (`updateLetters`): nothing is drawn then.
    private var renderer: OpaquePointer?
    private let fonts: [(name: String, data: Data)]
    private let storageSize: CGSize?
    private var letters = SystemLetters()
    /// The font of `letters` the renderer has.
    private var lettersFont: Data?
    private var appearance = SubtitleAppearance.standard
    private var track: UnsafeMutablePointer<ASS_Track>?
    private var frameSize = (width: 0, height: 0)
    /// The height below the picture that lines stand in now (``usedRoom(of:height:)``).
    private(set) var room = 0
    /// What the script's dialogue looks like, from its first `counted` events: looked at only while something asks for it.
    private var dialogue = DialogueLines()
    private var counted = 0
    /// How much larger dialogue is drawn so that it can be read (``SubtitleAppearance/leastLineHeight``).
    private var boost = 1.0
    private var cache: (time: Int64, rendered: Rendered?)?

    init?(fonts: [(name: String, data: Data)], storageSize: CGSize?, verbose: Bool = false) {
        guard let library = ass_library_init() else { return nil }
        self.library = library
        self.fonts = fonts
        self.storageSize = storageSize
        ass_set_message_cb(library, { level, format, arguments, data in record(level, format, arguments, data) },
                           Unmanaged.passUnretained(log).toOpaque())
        for font in fonts { Self.add(font, to: library) }
        guard let renderer = Self.renderer(library, storageSize: storageSize) else {
            ass_library_done(library)
            return nil
        }
        self.renderer = renderer
    }

    private static func add(_ font: (name: String, data: Data), to library: OpaquePointer) {
        font.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self), raw.count > 0 else { return }
            ass_add_font(library, font.name, base, Int32(raw.count))
        }
    }

    private static func renderer(_ library: OpaquePointer, storageSize: CGSize?) -> OpaquePointer? {
        guard let renderer = ass_renderer_init(library) else { return nil }
        ass_set_fonts(renderer, nil, "Helvetica", Int32(ASS_FONTPROVIDER_AUTODETECT.rawValue), nil, 1)
        ass_set_hinting(renderer, ASS_HINTING_NONE)
        ass_set_shaper(renderer, ASS_SHAPING_COMPLEX)
        if let storageSize, storageSize.width > 0, storageSize.height > 0 {
            ass_set_storage_size(renderer, Int32(storageSize.width), Int32(storageSize.height))
        }
        return renderer
    }

    /// Gives libass the letters that came with the last lines. The first font of them is taken up by the renderer there is. Later there is one
    /// larger font in place of the old one, because libass uses at most ten fonts for a style; it lets go of a font only with its renderer.
    private func updateLetters() {
        guard letters.isChanged, let data = letters.data() else { return }
        let isFirst = lettersFont == nil
        lettersFont = data
        guard !isFirst else { return Self.add(Self.named(data), to: library) }
        renewRenderer()
        setAppearance(appearance)
    }

    private static func named(_ letters: Data) -> (name: String, data: Data) { ("SystemLetters.ttf", letters) }

    /// A renderer that knows the fonts there are now. What the appearance sets has to be set again.
    private func renewRenderer() {
        if let renderer { ass_renderer_done(renderer) }
        ass_clear_fonts(library)
        for font in fonts { Self.add(font, to: library) }
        if let own { Self.add(("OwnFont", own.data), to: library) }
        if let lettersFont { Self.add(Self.named(lettersFont), to: library) }
        renderer = Self.renderer(library, storageSize: storageSize)
        frameSize = (0, 0)
    }

    deinit {
        if let track { ass_free_track(track) }
        if let renderer { ass_renderer_done(renderer) }
        ass_library_done(library)
    }

    /// A track made from the codec's private data (Matroska: the script header with the styles); events follow with
    /// ``addEvent(_:start:duration:)``.
    func startTrack(header: Data) -> Bool {
        guard let track = ass_new_track(library) else { return false }
        header.withUnsafeBytes { raw in
            if let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) { ass_process_codec_private(track, base, Int32(raw.count)) }
        }
        letters.add(header)
        // The engine removes repeated blocks itself (see ASSBackend): ReadOrder numbers restart in every file of a play list.
        ass_set_check_readorder(track, 0)
        enableUnicodeLineBreaking(track)
        self.track = track
        cache = nil
        return true
    }

    /// A track from a whole script (an external `.ass` file), UTF-8.
    func loadScript(_ script: Data) -> Bool {
        var bytes = script
        let track: UnsafeMutablePointer<ASS_Track>? = bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return nil }
            return ass_read_memory(library, base, raw.count, nil)
        }
        guard let track else { return false }
        letters.add(script)
        enableUnicodeLineBreaking(track)
        self.track = track
        cache = nil
        return true
    }

    /// Lines may break where Unicode allows (libunibreak): without it libass breaks only at spaces and a long Japanese,
    /// Chinese or Korean line never wraps. Latin text wraps at the same places either way.
    private func enableUnicodeLineBreaking(_ track: UnsafeMutablePointer<ASS_Track>) {
        _ = ass_track_set_feature(track, ASS_FEATURE_WRAP_UNICODE, 1)
    }

    /// One Matroska block (`ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`).
    func addEvent(_ data: Data, start: Int64, duration: Int64) {
        guard let track else { return }
        letters.add(data)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) { ass_process_chunk(track, base, Int32(raw.count), start, duration) }
        }
        cache = nil
    }

    /// The track is the engine's own plain script (``CueScript``), not an ASS file with a style of its own: only then do the font, bold and
    /// the outline of an appearance apply.
    var isPlain = false

    /// The person's own font. The renderer has it.
    private var own: FontFile?

    private func updateOwnFont(_ file: URL?) {
        guard isPlain, own?.url != file else { return }
        let had = own != nil
        own = file.flatMap(FontFile.init)
        if had || own != nil { renewRenderer() }
    }

    /// The viewer's size and look over the file's styling (see ``SubtitleAppearance``). The next frame is drawn again.
    func setAppearance(_ appearance: SubtitleAppearance) {
        self.appearance = appearance
        updateOwnFont(appearance.fontFile)
        guard let renderer else { return }
        ass_set_font_scale(renderer, appearance.scale * boost)
        let plain = SubtitleAppearance.Font.helvetica.family
        let family = isPlain ? own?.family ?? appearance.font.family : plain, bold = isPlain && appearance.bold, outline = isPlain ? appearance.outline : .thin
        var bits: UInt32 = 0
        // The sizes of an override count for a script 288 high, and libass scales them.
        var style = ASS_Style()
        if appearance.color != nil || appearance.box != nil {
            // libass colours are 0xRRGGBBAA with the last byte the transparency: 0 is opaque. The outline stays black and the shadow half clear,
            // like the style the engine gives plain text cues.
            let text = (appearance.color ?? 0xFFFFFF) << 8
            style.PrimaryColour = text
            style.SecondaryColour = text
            style.OutlineColour = 0x0000_0000
            style.BackColour = appearance.box.map(Self.libassColour) ?? Self.shadowColour
            bits |= ASS_OVERRIDE_BIT_COLORS.rawValue
        }
        if appearance.box != nil {
            // A background is libass's BorderStyle 4: one box behind all the lines of an event, in BackColour, reaching `Shadow` past them.
            style.BorderStyle = 4
            style.Outline = switch outline {
            case .none: 0
            case .thin: Self.boxOutline
            case .strong: Self.strongBoxOutline
            }
            style.Shadow = Self.boxPadding
            bits |= ASS_OVERRIDE_BIT_BORDER.rawValue
        } else if outline != .thin {
            style.BorderStyle = 1
            style.Outline = outline == .none ? 0 : Self.strongOutline
            style.Shadow = outline == .none ? 0 : Self.plainShadow
            bits |= ASS_OVERRIDE_BIT_BORDER.rawValue
        }
        if family != plain { bits |= ASS_OVERRIDE_BIT_FONT_NAME.rawValue }
        if bold {
            style.Bold = 1
            bits |= ASS_OVERRIDE_BIT_ATTRIBUTES.rawValue
        }
        if bits != 0 {
            style.Name = strdup("")
            style.FontName = strdup(family)
            ass_set_selective_style_override(renderer, &style)       // copies the font's name
            free(style.Name)
            free(style.FontName)
        }
        // Dialogue alone is enlarged. At the file's size the viewer's scale goes for signs too, as always.
        if boost > 1 { bits |= ASS_OVERRIDE_BIT_SELECTIVE_FONT_SCALE.rawValue }
        ass_set_selective_style_override_enabled(renderer, Int32(bits))
        cache = nil
    }

    /// The strong outline without a box: 5 pixels at 1080, where the plain style's is 3; its shadow stays the plain style's 1.
    static let strongOutline = 5 * 288.0 / 1080
    static let plainShadow = 288.0 / 1080
    /// Around the letters inside a box: thinner than the plain style's 3 at 1080 (0.8 at 288), enough to keep the edges clean on a shaded box.
    static let boxOutline = 0.6
    static let strongBoxOutline = 1.0
    /// How far the box reaches past the lines, at 288 (about 11 pixels at 1080).
    static let boxPadding = 3.0

    /// `BackColour` without a box: the shadow's half-clear black.
    static let shadowColour: UInt32 = 0x0000_0080

    /// A colour as libass takes it (`0xRRGGBBTT`, the last byte how clear) from `0xRRGGBBAA` (the last byte how opaque).
    static func libassColour(_ rgba: UInt32) -> UInt32 { rgba & 0xFFFF_FF00 | (0xFF - rgba & 0xFF) }

    /// The most a line is enlarged: a script whose sizes make no sense must not fill the screen.
    static let mostBoost = 4.0
    /// The lines that must fit below the picture, with a little space above them.
    static let linesBelow = 2.2

    /// The boost the dialogue needs now, in twentieths.
    private var neededBoost: Double {
        guard let least = appearance.leastLineHeight, let line = dialogue.usual, line.height > 0 else { return 1 }
        return min(max((least / line.height * 20 - 0.001).rounded(.up) / 20, 1), Self.mostBoost)
    }

    /// How much of the `room` pixels below a picture `height` pixels high the lines take: what two lines need, or nothing when that is more
    /// than there is. Always the same for a file, so that the lines keep their place.
    private func usedRoom(of room: Int, height: Int) -> Int {
        guard room > 0, let line = dialogue.usual else { return 0 }
        let needed = ((Self.linesBelow * line.height * appearance.scale * boost + line.margin) * Double(height)).rounded(.up)
        return needed <= Double(room) ? Int(needed) : 0
    }

    private static let scrolling = ["Banner;", "Scroll up;", "Scroll down;"]

    /// Looks at the events that came since the last time.
    private func countDialogue() {
        guard let track = track?.pointee, counted < Int(track.n_events) else { return }
        // Without a height of its own a script counts as libass has it.
        let lines = track.PlayResY > 0 ? Double(track.PlayResY)
            : track.PlayResX <= 0 ? 288 : track.PlayResX == 1280 ? 1024 : max(1, Double(track.PlayResX) * 3 / 4)
        for index in counted..<Int(track.n_events) {
            let event = track.events[index]
            guard let text = event.Text, event.Style >= 0, event.Style < track.n_styles else { continue }
            // A line that scrolls is a sign to libass.
            if let effect = event.Effect, Self.scrolling.contains(where: { strncmp(effect, $0, $0.utf8.count) == 0 }) { continue }
            let count = strlen(text)
            let read = text.withMemoryRebound(to: UInt8.self, capacity: count) { DialogueLines.read(UnsafeBufferPointer(start: $0, count: count)) }
            if read.isSign { continue }
            let style = track.styles[Int(event.Style)]
            dialogue.add(.init(height: (read.size ?? style.FontSize) * style.ScaleY / lines, margin: Double(max(style.MarginV, 0)) / lines))
        }
        counted = Int(track.n_events)
    }

    /// Draws the subtitles shown at `milliseconds` into one picture of `width` x `height` pixels, or `nil` when
    /// nothing is shown. `changed` is false when the result is exactly what the previous call at the same size returned.
    ///
    /// `roomBelow`: the pixels free below the picture. When two lines fit there, dialogue at the bottom stands in it (`room` of them) instead of
    /// on the picture, through libass's own margins; dialogue at the top and signs stay where they are.
    func render(atMilliseconds milliseconds: Int64, width: Int, height: Int, roomBelow: Int = 0) -> (rendered: Rendered?, changed: Bool) {
        guard let track, width > 0, height > 0 else { return (nil, false) }
        updateLetters()
        if roomBelow > 0 || appearance.leastLineHeight != nil { countDialogue() }
        if boost != neededBoost {
            boost = neededBoost
            setAppearance(appearance)
        }
        guard let renderer else { return (nil, false) }
        var sizeChanged = false
        let room = usedRoom(of: roomBelow, height: height)
        if frameSize.width != width || frameSize.height != height || room != self.room {
            ass_set_frame_size(renderer, Int32(width), Int32(height + room))
            ass_set_margins(renderer, 0, Int32(room), 0, 0)
            ass_set_use_margins(renderer, room > 0 ? 1 : 0)
            frameSize = (width, height)
            self.room = room
            sizeChanged = true
            cache = nil
        }
        var change: Int32 = 0
        let head = ass_render_frame(renderer, track, milliseconds, &change)
        if change == 0, !sizeChanged, let cache { return (cache.rendered, false) }
        let rendered = Self.composite(head)
        cache = (milliseconds, rendered)
        return (rendered, true)
    }

    // MARK: Compositing

    /// Blends libass's alpha masks (each with its own colour) over a transparent picture the size of their union.
    /// libass reports transparency, not opacity, in the low byte of the colour.
    private static func composite(_ head: UnsafeMutablePointer<ASS_Image>?) -> Rendered? {
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        var cursor = head
        var count = 0
        while let image = cursor {
            let w = Int(image.pointee.w), h = Int(image.pointee.h)
            if w > 0, h > 0 {
                minX = min(minX, Int(image.pointee.dst_x)); minY = min(minY, Int(image.pointee.dst_y))
                maxX = max(maxX, Int(image.pointee.dst_x) + w); maxY = max(maxY, Int(image.pointee.dst_y) + h)
                count += 1
            }
            cursor = image.pointee.next
        }
        guard count > 0, maxX > minX, maxY > minY else { return nil }
        let width = maxX - minX, height = maxY - minY
        var pixels = [UInt8](repeating: 0, count: width * height * 4)          // premultiplied RGBA

        pixels.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            cursor = head
            while let image = cursor {
                defer { cursor = image.pointee.next }
                let w = Int(image.pointee.w), h = Int(image.pointee.h), stride = Int(image.pointee.stride)
                guard w > 0, h > 0, let bitmap = image.pointee.bitmap else { continue }
                let color = image.pointee.color
                let opacity = 255 - Int(color & 0xFF)
                if opacity == 0 { continue }
                let red = Int((color >> 24) & 0xFF), green = Int((color >> 16) & 0xFF), blue = Int((color >> 8) & 0xFF)
                let x0 = Int(image.pointee.dst_x) - minX, y0 = Int(image.pointee.dst_y) - minY
                for row in 0..<h {
                    let source = bitmap + row * stride
                    var target = base + ((y0 + row) * width + x0) * 4
                    for column in 0..<w {
                        let mask = Int(source[column])
                        if mask != 0 {
                            let alpha = (mask * opacity + 127) / 255                  // 0...255
                            let inverse = 255 - alpha
                            target[0] = UInt8((red * alpha + 127) / 255 + (Int(target[0]) * inverse + 127) / 255)
                            target[1] = UInt8((green * alpha + 127) / 255 + (Int(target[1]) * inverse + 127) / 255)
                            target[2] = UInt8((blue * alpha + 127) / 255 + (Int(target[2]) * inverse + 127) / 255)
                            target[3] = UInt8(alpha + (Int(target[3]) * inverse + 127) / 255)
                        }
                        target += 4
                    }
                }
            }
        }
        guard let cgImage = ImageMaking.cgImage(premultipliedRGBA: pixels, width: width, height: height) else { return nil }
        return Rendered(image: cgImage, frame: CGRect(x: minX, y: minY, width: width, height: height))
    }
}

enum ImageMaking {
    static func cgImage(premultipliedRGBA pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, pixels.count >= width * height * 4,
              let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

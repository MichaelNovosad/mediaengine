import CoreGraphics
internal import FFmpegLGPL
import Foundation

/// One subtitle block as the container stores it, on the file's timeline.
struct OverlayEvent: Sendable {
    var data: Data
    var start: Double
    var duration: Double
    /// It comes right after the block given before it, with nothing left out between them, however far apart in time they are.
    var followsOn = false
}

/// Something that can draw the subtitles shown at one moment. Used from one thread at a time (see ``SubtitleRenderer``).
protocol OverlayBackend: AnyObject {
    /// New events (blocks seen again are ignored).
    func add(_ events: [OverlayEvent])
    /// The pictures to draw `time` seconds into the file, at the position and size they take in a frame of `size`.
    /// `changed` is false when they are exactly those returned last time. `loaded`: the file times whose blocks have all been given;
    /// a picture without an end of its own is not drawn across a stretch outside it (its end may be there).
    func render(at time: Double, size: CGSize, loaded: TimeRanges) -> (images: [SubtitleImage], changed: Bool)
    /// The viewer's size and colour for text; picture subtitles ignore it.
    func setAppearance(_ appearance: SubtitleAppearance)
    /// The pixels free below the picture for the next ``render(at:size:loaded:)``, and how many of them its lines may lie in: none for
    /// picture subtitles, which keep the place the disc gave them.
    var roomBelow: Double { get set }
    var usedRoomBelow: Double { get }
    /// Whether a block can depend on the blocks before it (PGS display sets that reuse an earlier picture), so that blocks given
    /// out of order should be given again in order.
    var decodesInOrder: Bool { get }
}

extension OverlayBackend {
    func setAppearance(_ appearance: SubtitleAppearance) {}
    var decodesInOrder: Bool { false }
    var roomBelow: Double { get { 0 } set {} }
    var usedRoomBelow: Double { 0 }

    /// With every block given (a whole script; tests).
    func render(at time: Double, size: CGSize) -> (images: [SubtitleImage], changed: Bool) {
        render(at: time, size: size, loaded: .everything)
    }
}

/// ASS and SSA through libass.
final class ASSBackend: OverlayBackend {
    let core: ASSRenderCore

    /// Streams from a container: `header` is the codec's private data, the blocks follow through ``add(_:)``. `isPlain`: the header is the
    /// engine's own (``CueScript/header``), for text without a style of its own.
    init?(header: Data, fonts: [(name: String, data: Data)], videoSize: CGSize?, isPlain: Bool = false) {
        guard let core = ASSRenderCore(fonts: fonts, storageSize: videoSize), core.startTrack(header: header) else { return nil }
        core.isPlain = isPlain
        self.core = core
    }

    /// A complete script: an external `.ass` file or, `isPlain`, one the engine made of text without a style of its own.
    init?(script: Data, fonts: [(name: String, data: Data)], videoSize: CGSize?, isPlain: Bool = false) {
        guard let core = ASSRenderCore(fonts: fonts, storageSize: videoSize), core.loadScript(script) else { return nil }
        core.isPlain = isPlain
        self.core = core
    }

    /// Blocks already given to libass. Windows overlap, so a block is read more than once; libass's own check goes by
    /// ReadOrder, which starts again at 0 in every file of a play list, so the blocks are compared by content instead.
    private struct Seen: Hashable {
        var start: Int64
        var duration: Int64
        var data: Data
    }
    private var seen = Set<Seen>()

    func setAppearance(_ appearance: SubtitleAppearance) { core.setAppearance(appearance) }

    var roomBelow = 0.0
    var usedRoomBelow: Double { Double(core.room) }

    func add(_ events: [OverlayEvent]) {
        for event in events {
            let key = Seen(start: Int64((event.start * 1000).rounded()), duration: Int64((max(event.duration, 0) * 1000).rounded()), data: event.data)
            guard seen.insert(key).inserted else { continue }
            core.addEvent(event.data, start: Int64((event.start * 1000).rounded()), duration: Int64((max(event.duration, 0) * 1000).rounded()))
        }
    }

    func render(at time: Double, size: CGSize, loaded: TimeRanges) -> (images: [SubtitleImage], changed: Bool) {
        // Every ASS event carries its own end: what is loaded does not change what shows.
        let result = core.render(atMilliseconds: Int64((time * 1000).rounded()), width: Int(size.width.rounded()), height: Int(size.height.rounded()),
                                 roomBelow: Int(roomBelow))
        return (result.rendered.map { [SubtitleImage(image: $0.image, frame: $0.frame)] } ?? [], result.changed)
    }
}

/// Picture subtitles (PGS, VobSub, DVB) through FFmpeg's decoders.
final class BitmapBackend: OverlayBackend {
    private struct Display {
        var start: Double
        var end: Double?                       // nil: until the next display
        var pictures: [Picture]
    }

    /// A picture as its rows of one colour: a film's subtitles together take a few megabytes this way, and hundreds as images.
    private struct Picture {
        var rect: CGRect
        /// Premultiplied RGBA, as the image's memory has it.
        var colors: [UInt32]
        /// The colour's number in the low 8 bits, how many pixels it goes on for above them.
        var runs: [UInt32]
    }

    private var context: UnsafeMutablePointer<AVCodecContext>
    /// A copy of the stream's parameters, to open the decoder afresh after a break in the blocks.
    private let parameters: UnsafeMutablePointer<AVCodecParameters>
    private let videoSize: CGSize
    private var displays: [Display] = []       // sorted by start
    /// Displays decoded with pictures, and those decoded empty: a clear, or a display set decoded before the one whose pictures
    /// it reuses (blocks given out of order), which a later decode in order replaces.
    private var known = Set<Int64>()
    private var empty = Set<Int64>()

    var decodesInOrder: Bool { true }
    private var lastShown: (start: Double, size: CGSize)?
    /// The images of the display on screen.
    private var drawn: (start: Double, images: [CGImage?])?
    /// The pictures are a file's beside the film, made for this frame: they are placed as ``placed(_:canvas:in:)`` says.
    private let canvas: CGSize?

    /// Blu-ray subtitles (PGS): after a display set's end segment, and after a break in the blocks, segments are passed over until the
    /// next display set begins with its composition segment. FFmpeg's PGS decoder keeps the last composition, its palettes and pictures across `avcodec_flush_buffers` (it has no
    /// flush), and in a Blu-ray transport stream every segment is a block of its own. A window after a jump starts in the middle of a
    /// display set; its end segment then drew the composition remembered from before the jump at the new time, so the line that was on
    /// screen before a jump came back after every jump (the app's owner, 2026-11-19: Lost in Translation, "until I moved the progress
    /// to the start"). A Matroska block holds a whole display set, which begins with its composition, so nothing changes there.
    private let isPGS: Bool
    private var awaitingComposition = true
    /// The time of the last block taken, to tell a break (a jump, blocks given out of order) from the blocks that follow on.
    private var lastTaken: Double?
    /// How far apart in time the segments of one display set can lie (the composition carries its display time, the palette and the
    /// picture an earlier one); blocks farther apart than this belong to different stretches of the file.
    static let setSpread = 3.0

    private static let pgsComposition: UInt8 = 0x16
    private static let pgsEnd: UInt8 = 0x80

    /// - Parameter canvas: For a file beside the film: the frame its pictures were made for, which may not be the film's own.
    init?(parameters: UnsafeMutablePointer<AVCodecParameters>, videoSize: CGSize?, canvas: CGSize? = nil) {
        FFmpegLogging.ensureInstalled()
        guard let copy = avcodec_parameters_alloc() else { return nil }
        guard avcodec_parameters_copy(copy, parameters) >= 0, let context = Self.open(copy) else {
            var pointer: UnsafeMutablePointer<AVCodecParameters>? = copy
            avcodec_parameters_free(&pointer)
            return nil
        }
        self.parameters = copy
        self.context = context
        isPGS = parameters.pointee.codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE
        let declared = CGSize(width: Int(context.pointee.width), height: Int(context.pointee.height))
        self.videoSize = declared.width > 0 && declared.height > 0 ? declared : (videoSize ?? CGSize(width: 1920, height: 1080))
        self.canvas = canvas
    }

    /// For the pictures of a file of their own. `setup`: what the decoder needs to know before the first block.
    convenience init?(codec: AVCodecID, setup: Data, canvas: CGSize) {
        guard let parameters = avcodec_parameters_alloc() else { return nil }
        defer {
            var pointer: UnsafeMutablePointer<AVCodecParameters>? = parameters
            avcodec_parameters_free(&pointer)
        }
        parameters.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        parameters.pointee.codec_id = codec
        if !setup.isEmpty {
            guard let memory = av_mallocz(setup.count + Int(AV_INPUT_BUFFER_PADDING_SIZE)) else { return nil }
            setup.withUnsafeBytes { raw in if let base = raw.baseAddress { memcpy(memory, base, raw.count) } }
            parameters.pointee.extradata = memory.assumingMemoryBound(to: UInt8.self)
            parameters.pointee.extradata_size = Int32(setup.count)
        }
        self.init(parameters: parameters, videoSize: canvas, canvas: canvas)
    }

    /// A decoder for `parameters`, opened; `nil` when FFmpeg has none or it does not open.
    private static func open(_ parameters: UnsafeMutablePointer<AVCodecParameters>) -> UnsafeMutablePointer<AVCodecContext>? {
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id), let context = avcodec_alloc_context3(codec) else { return nil }
        var pointer: UnsafeMutablePointer<AVCodecContext>? = context
        guard avcodec_parameters_to_context(context, parameters) >= 0 else {
            avcodec_free_context(&pointer)
            return nil
        }
        context.pointee.pkt_timebase = AVRational(num: 1, den: 1_000_000)
        guard avcodec_open2(context, codec, nil) >= 0 else {
            avcodec_free_context(&pointer)
            return nil
        }
        return context
    }

    deinit {
        var pointer: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&pointer)
        var copy: UnsafeMutablePointer<AVCodecParameters>? = parameters
        avcodec_parameters_free(&copy)
    }

    func add(_ events: [OverlayEvent]) {
        // Each window is decoded as one run from its start, in the order the file holds the packets: PGS display sets build on the
        // ones before them, and in an MPEG transport stream (a Blu-ray) each segment of a display set is a packet of its own whose
        // time differs from the others' (the composition is stamped with its display time, the palette and the picture earlier).
        // Sorted by time, the composition came after the palette and wiped it ("Invalid palette id 0"), and no Blu-ray subtitle
        // was drawn (the app's owner, 2026-11-17: Labyrinth). A Matroska block holds a whole display set, so order never mattered.
        avcodec_flush_buffers(context)
        for event in events {
            // Only PGS: DVD pictures stand alone, and DVB pages come whole but may build on regions sent before, which a fresh decoder
            // would not have.
            if isPGS, !event.followsOn, let last = lastTaken, abs(event.start - last) > Self.setSpread { startAfresh() }
            lastTaken = event.start
            if isPGS, awaitingComposition {
                // The rest of a display set whose beginning was not read: nothing to draw from it.
                guard event.data.first == Self.pgsComposition else { continue }
                awaitingComposition = false
            }
            let completed = decode(event)
            // A display set ends with its end segment: the next block must begin a new one, with its composition. Whatever comes
            // before that is the rest of a set whose start was not read (a jump), however close in time.
            if isPGS, completed || event.data.first == Self.pgsEnd { awaitingComposition = true }
        }
        displays.sort { $0.start < $1.start }
    }

    /// A break in the blocks: the decoder forgets what it built on (palettes, pictures, the last composition), and a PGS stream waits
    /// for the next display set to begin. What was decoded before stays.
    private func startAfresh() {
        if let fresh = Self.open(parameters) {
            var old: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&old)
            context = fresh
        }
        awaitingComposition = true
    }

    /// Decodes one block; `true` when it completed a display (for PGS: its end segment was read).
    @discardableResult
    private func decode(_ event: OverlayEvent) -> Bool {
        var packet = AVPacket()
        guard !event.data.isEmpty, av_new_packet(&packet, Int32(event.data.count)) >= 0 else { return false }
        defer { av_packet_unref(&packet) }
        event.data.withUnsafeBytes { raw in
            if let base = raw.baseAddress { memcpy(packet.data, base, raw.count) }
        }
        packet.pts = Int64((event.start * 1_000_000).rounded())
        packet.dts = packet.pts
        packet.duration = Int64((max(event.duration, 0) * 1_000_000).rounded())

        var subtitle = AVSubtitle()
        var got: Int32 = 0
        guard avcodec_decode_subtitle2(context, &subtitle, &got, &packet) >= 0, got != 0 else { return false }
        defer { avsubtitle_free(&subtitle) }

        // The decoder's time for the subtitle (microseconds): for PGS the composition's, which is the display time, while the block that
        // completes the display set (its end segment) may carry an earlier one in a Blu-ray stream.
        let base = subtitle.pts != Int64.min ? Double(subtitle.pts) / 1_000_000 : event.start
        let begin = base + Double(subtitle.start_display_time) / 1000
        let key = Int64((begin * 1000).rounded())
        guard !known.contains(key) else { return true }
        var end: Double?
        if subtitle.end_display_time != 0, subtitle.end_display_time != UInt32.max { end = base + Double(subtitle.end_display_time) / 1000 }
        if end == nil, event.duration > 0 { end = begin + event.duration }
        if let stop = end, stop <= begin { end = nil }

        var pictures: [Picture] = []
        for index in 0..<Int(subtitle.num_rects) {
            guard let rect = subtitle.rects[index]?.pointee, rect.type == SUBTITLE_BITMAP, let picture = Self.picture(of: rect) else { continue }
            pictures.append(picture)
        }
        if pictures.isEmpty {
            guard empty.insert(key).inserted else { return true }
        } else {
            known.insert(key)
            if empty.remove(key) != nil { displays.removeAll { Int64(($0.start * 1000).rounded()) == key && $0.pictures.isEmpty } }
        }
        displays.append(Display(start: begin, end: end, pictures: pictures))
        return true
    }

    func render(at time: Double, size: CGSize, loaded: TimeRanges) -> (images: [SubtitleImage], changed: Bool) {
        // The last display that has started; an empty one (PGS "clear") or one past its end shows nothing.
        var low = 0, high = displays.count
        while low < high {
            let middle = (low + high) / 2
            if displays[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return ([], changedTo(nil, size)) }
        let display = displays[low - 1]
        if display.pictures.isEmpty || (display.end.map { time >= $0 } ?? false) { return ([], changedTo(nil, size)) }
        // A picture without an end of its own (PGS) lasts until the next display, but only as far as the blocks are known: after a jump
        // the clear that ended it may lie in a stretch never read, and the line stayed on the new part of the film (2026-11-19).
        if display.end == nil, !loaded.covers(display.start...max(display.start, time)) { return ([], changedTo(nil, size)) }
        let frames: [CGRect]
        if let canvas {
            frames = Self.placed(display.pictures.map(\.rect), canvas: canvas, in: size)
        } else {
            let scaleX = size.width / videoSize.width, scaleY = size.height / videoSize.height
            frames = display.pictures.map { CGRect(x: $0.rect.minX * scaleX, y: $0.rect.minY * scaleY, width: $0.rect.width * scaleX, height: $0.rect.height * scaleY) }
        }
        if drawn?.start != display.start || drawn?.images.count != display.pictures.count { drawn = (display.start, display.pictures.map(Self.image)) }
        let images = zip(drawn?.images ?? [], frames).compactMap { image, frame in image.map { SubtitleImage(image: $0, frame: frame) } }
        return (images, changedTo(display.start, size))
    }

    /// Where the pictures of a file beside the film go. They were made for the disc's whole frame, and the film is often a copy without the
    /// black bars above and below (or at the sides): then the film's picture is the middle of that frame, and what lay on the bars moves
    /// inside it. A frame of the film's own shape is filled.
    static func placed(_ rects: [CGRect], canvas: CGSize, in size: CGSize) -> [CGRect] {
        guard canvas.width > 0, canvas.height > 0, size.width > 0, size.height > 0 else { return rects }
        let film = size.width / size.height
        // A DVD's 720 x 480 or 576 pixels are not square: they are a 4:3 or a 16:9 picture, whichever the film can be a part of.
        let isDVD = canvas.width <= 720 && [480, 576].contains(canvas.height)
        let shape = isDVD ? (film > 1.5 ? 16.0 / 9 : 4.0 / 3) : canvas.width / canvas.height
        var whole = size
        if film > shape * 1.02 { whole.height = size.width / shape } else if film < shape / 1.02 { whole.width = size.height * shape }
        let scaleX = whole.width / canvas.width, scaleY = whole.height / canvas.height
        let left = (size.width - whole.width) / 2, top = (size.height - whole.height) / 2
        var frames = rects.map { CGRect(x: left + $0.minX * scaleX, y: top + $0.minY * scaleY, width: $0.width * scaleX, height: $0.height * scaleY) }
        guard whole != size else { return frames }
        // Lines above one another move together, so that they do not end up on each other: those of the lower half up, of the upper half down.
        let margin = size.height * 0.02
        let isLower = frames.map { $0.midY > size.height / 2 }
        let up = max(0, (zip(frames, isLower).filter(\.1).map(\.0.maxY).max() ?? 0) - (size.height - margin))
        let down = max(0, margin - (zip(frames, isLower).filter { !$0.1 }.map(\.0.minY).min() ?? margin))
        for index in frames.indices {
            frames[index].origin.y += isLower[index] ? -up : down
            if frames[index].width <= size.width { frames[index].origin.x = min(max(frames[index].minX, 0), size.width - frames[index].width) }
        }
        return frames
    }

    private func changedTo(_ start: Double?, _ size: CGSize) -> Bool {
        let previous = lastShown
        lastShown = start.map { ($0, size) }
        if let start { return previous?.start != start || previous?.size != size }
        return previous != nil
    }

    /// A decoded palette picture, packed.
    private static func picture(of rect: AVSubtitleRect) -> Picture? {
        let width = Int(rect.w), height = Int(rect.h)
        guard width > 0, height > 0, let indices = rect.data.0, let palette = rect.data.1 else { return nil }
        let colors = palette.withMemoryRebound(to: UInt32.self, capacity: 256) { palette in
            (0..<256).map { number -> UInt32 in
                let argb = palette[number]
                let alpha = (argb >> 24) & 0xFF
                func part(_ shift: UInt32) -> UInt32 { (((argb >> shift) & 0xFF) * alpha + 127) / 255 }
                return (part(16) | part(8) << 8 | part(0) << 16 | alpha << 24).littleEndian
            }
        }
        var runs: [UInt32] = []
        for row in 0..<height {
            let line = indices + row * Int(rect.linesize.0)
            var column = 0
            while column < width {
                let color = line[column], first = column
                repeat { column += 1 } while column < width && line[column] == color
                runs.append(UInt32(column - first) << 8 | UInt32(color))
            }
        }
        return Picture(rect: CGRect(x: Int(rect.x), y: Int(rect.y), width: width, height: height), colors: colors, runs: runs)
    }

    /// A packed picture as an image.
    private static func image(of picture: Picture) -> CGImage? {
        let width = Int(picture.rect.width), height = Int(picture.rect.height)
        let pixels = [UInt8](unsafeUninitializedCapacity: width * height * 4) { bytes, count in
            bytes.withMemoryRebound(to: UInt32.self) { pixels in
                guard var next = pixels.baseAddress else { return }
                for run in picture.runs {
                    next.initialize(repeating: picture.colors[Int(run & 0xFF)], count: Int(run >> 8))
                    next += Int(run >> 8)
                }
            }
            count = width * height * 4
        }
        return ImageMaking.cgImage(premultipliedRGBA: pixels, width: width, height: height)
    }
}

/// Where blocks come from, a window of time at a time.
protocol OverlayEventSource: AnyObject {
    /// The blocks that start in `[from, to)`. Called from one thread at a time.
    func events(from: Double, to: Double) throws -> [OverlayEvent]
}

/// Opens the file only when a stretch of it must be read (2026-11-11). While the player's reading brings the blocks (an ``OverlayFeed``),
/// a renderer needs the file itself only after a jump, if at all; opening it as soon as a track was chosen meant, for a movie on a
/// server, reading its header and every attached font over the network again on each choice, and the track came seconds late.
final class DeferredEventSource: OverlayEventSource {
    private let open: () throws -> any OverlayEventSource
    private var opened: (any OverlayEventSource)?

    init(open: @escaping () throws -> any OverlayEventSource) { self.open = open }

    func events(from: Double, to: Double) throws -> [OverlayEvent] {
        let source: any OverlayEventSource
        if let opened { source = opened } else {
            source = try open()
            opened = source
        }
        return try source.events(from: from, to: to)
    }
}

/// Reads the blocks of one subtitle stream from a file (or a play list) a window at a time.
final class OverlayEventLoader: OverlayEventSource {
    private let source: any PacketSource
    private let stream: Int
    private let anchor: Int
    private let cancellation: CancellationFlag

    /// - Parameters:
    ///   - anchor: A stream with an index to seek by (the video, else an audio stream).
    ///   - marker: A cheap stream whose packets tell how far the file has been read (audio, else the video).
    init(source: any PacketSource, stream: Int, anchor: Int, marker: Int, cancellation: CancellationFlag) {
        self.source = source
        self.stream = stream
        self.anchor = anchor
        self.cancellation = cancellation
        source.limit(to: [stream, marker])
    }

    /// The blocks that start in `[from, to)`. Not thread-safe.
    func events(from: Double, to: Double) throws -> [OverlayEvent] {
        let subtitleBase = source.timeBase(stream)
        if from <= 0 { try source.rewind() } else { try source.seek(stream: anchor, to: source.timeBase(anchor).ticks(seconds: from)) }
        var result: [OverlayEvent] = []
        while let packet = try source.next() {
            if cancellation.isCancelled { throw MediaError.cancelled }
            let seconds = source.timeBase(packet.stream).seconds(packet.pts)
            if packet.stream == stream {
                let start = subtitleBase.seconds(packet.pts)
                if start >= from, start < to {
                    result.append(OverlayEvent(data: packet.data, start: start, duration: subtitleBase.seconds(max(packet.duration, 0))))
                }
            }
            if seconds >= to + 1.5 { break }                  // far enough: later blocks are not needed yet
        }
        return result
    }
}

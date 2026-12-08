import Foundation

/// How the person wants the subtitles that the engine draws: their size, the colour of the text and a background behind the lines. All
/// sit on top of what the file says; `standard` leaves the file alone.
///
/// Size applies to every text subtitle, styled ASS ones too. The colour and the background apply to lines that look like plain dialogue
/// (every SubRip, WebVTT and Timed Text line, and the ordinary lines of an ASS file); text that the ASS file positions or colours on purpose
/// (signs, karaoke) keeps its own look. With a background and no colour of its own the text is white: libass replaces the colours of a line
/// together, so the file's own text colour cannot be kept beside a box. Picture subtitles (PGS, VobSub, DVB) are not changed.
public struct SubtitleAppearance: Equatable, Sendable {
    /// What is drawn behind the lines of one subtitle, as presets of ``box``.
    public enum Background: Int, CaseIterable, Equatable, Sendable {
        /// Nothing: the file's outline and shadow.
        case none
        /// A black box at about 62 % that lets the picture show through.
        case shaded
        /// An opaque black box.
        case solid

        /// The box this preset draws (`0xRRGGBBAA`), or `nil` for none.
        public var box: UInt32? {
            switch self {
            case .none: nil
            case .shaded: 0x0000_009F
            case .solid: 0x0000_00FF
            }
        }
    }

    /// The range of ``scale``: from half to two and a half times the size the file asks for.
    public static let scaleRange: ClosedRange<Double> = 0.5...2.5

    /// 1 is the size in the file.
    public var scale: Double
    /// The colour of the text as `0xRRGGBB`, or `nil` to keep the file's.
    public var color: UInt32?
    /// One box behind all the lines of a subtitle, as `0xRRGGBBAA`: its colour and how opaque it is (`FF` hides the picture behind it,
    /// less lets it through). `nil`: no box, the file's outline and shadow. A box that is wholly clear counts as none.
    public var box: UInt32?

    public init(scale: Double = 1, color: UInt32? = nil, box: UInt32? = nil) {
        self.scale = scale.isFinite ? min(max(scale, Self.scaleRange.lowerBound), Self.scaleRange.upperBound) : 1
        self.color = color.map { $0 & 0xFFFFFF }
        self.box = box.flatMap { $0 & 0xFF == 0 ? nil : $0 }
    }

    /// The same with one of the preset backgrounds.
    public init(scale: Double = 1, color: UInt32? = nil, background: Background) {
        self.init(scale: scale, color: color, box: background.box)
    }

    public static let standard = SubtitleAppearance()

    public var isStandard: Bool { abs(scale - 1) < 0.001 && color == nil && box == nil }
}

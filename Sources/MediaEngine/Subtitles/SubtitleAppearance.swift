import Foundation

/// How the person wants the subtitles that the engine draws: their size, the colour of the text, a background behind the lines, the font,
/// bold letters and the outline. All sit on top of what the file says; `standard` leaves the file alone.
///
/// Size applies to every text subtitle, styled ASS ones too. The colour and the background apply to lines that look like plain dialogue
/// (every SubRip, WebVTT and Timed Text line, and the ordinary lines of an ASS file); text that the ASS file positions or colours on purpose
/// (signs, karaoke) keeps its own look. With a background and no colour of its own the text is white: libass replaces the colours of a line
/// together, so the file's own text colour cannot be kept beside a box. Picture subtitles (PGS, VobSub, DVB) are not changed.
///
/// The font, bold and the outline apply only to text without a style of its own (SubRip, WebVTT, Timed Text, lines made while a film
/// plays): an ASS file keeps the fonts and outlines its author chose.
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

    /// The fonts to choose from. Every iPhone, iPad and Mac has them in regular and bold, they hold Latin, Greek and Cyrillic letters, and
    /// libass draws them at nearly the same height, so that a change of the font is not a change of the size (Avenir Next came out a quarter
    /// smaller). Letters they lack (Chinese, Japanese, Korean, Hindi, Arabic …) come from the system's fallback font.
    public enum Font: String, CaseIterable, Sendable {
        /// The engine's plain style.
        case helvetica = "Helvetica"
        case trebuchet = "Trebuchet MS"
        case verdana = "Verdana"
        case georgia = "Georgia"

        /// The family's name, as fonts are listed everywhere.
        public var family: String { rawValue }
    }

    /// The dark edge around the letters.
    public enum Outline: Int, CaseIterable, Sendable {
        /// No edge and no shadow.
        case none
        /// The engine's plain style.
        case thin
        case strong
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
    public var font: Font
    /// A font file (TrueType or OpenType, also a collection) in place of ``font``. It is read by the engine and need not be registered with the
    /// system. Letters it lacks come from the system's fonts. A variable font is drawn in the weight its file begins with. `nil`, or a file that
    /// is gone or is none (``isFont(_:)``): ``font``.
    public var fontFile: URL?
    public var bold: Bool
    public var outline: Outline
    /// The least height of a line of dialogue at a ``scale`` of 1, as a share of the frame's height, for a picture so small on the screen
    /// that the file's size cannot be read there. Dialogue smaller than this is drawn larger, by one factor for the whole file, which goes
    /// by the size that most of its lines have, and ``scale`` comes on top. While dialogue is enlarged, the signs of an ASS file (text with
    /// a place or a shape of its own) keep exactly the file's size, which fits the picture. `nil`: the file's size, however small.
    ///
    /// A line's height is what a font size counts in ASS: the letters with the space above and below them.
    public var leastLineHeight: Double?

    public init(scale: Double = 1, color: UInt32? = nil, box: UInt32? = nil, font: Font = .helvetica, bold: Bool = false, outline: Outline = .thin,
                leastLineHeight: Double? = nil, fontFile: URL? = nil) {
        self.scale = scale.isFinite ? min(max(scale, Self.scaleRange.lowerBound), Self.scaleRange.upperBound) : 1
        self.color = color.map { $0 & 0xFFFFFF }
        self.box = box.flatMap { $0 & 0xFF == 0 ? nil : $0 }
        self.font = font
        self.fontFile = fontFile
        self.bold = bold
        self.outline = outline
        self.leastLineHeight = leastLineHeight.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    /// The same with one of the preset backgrounds.
    public init(scale: Double = 1, color: UInt32? = nil, background: Background) {
        self.init(scale: scale, color: color, box: background.box)
    }

    public static let standard = SubtitleAppearance()

    /// Whether subtitles can be drawn with the font in this file (``fontFile``). Reads the file.
    public static func isFont(_ file: URL) -> Bool { FontFile(file) != nil }

    public var isStandard: Bool { abs(scale - 1) < 0.001 && color == nil && box == nil && font == .helvetica && fontFile == nil && !bold && outline == .thin
        && leastLineHeight == nil }
}

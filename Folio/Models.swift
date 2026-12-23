import Foundation
import SwiftUI

// MARK: - Text Range (Codable / Sendable NSRange wrapper)

struct TextRange: Codable, Hashable, Sendable {
    var location: Int
    var length: Int

    var endLocation: Int { location + length }

    var nsRange: NSRange {
        NSRange(location: location, length: length)
    }

    init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }

    init(_ range: NSRange) {
        self.location = range.location
        self.length = range.length
    }

    func contains(_ offset: Int) -> Bool {
        offset >= location && offset < endLocation
    }
}

// MARK: - Library & Persistence Models

struct BookRecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    var author: String
    var language: String
    var epubFileName: String
    var coverFileName: String?
    var chapterCount: Int
    var addedAt: Date
    var lastOpenedAt: Date?
    var position: ReadingPosition
    var progressFraction: Double
    var bookmarks: [BookBookmark]

    init(
        id: UUID = UUID(),
        title: String,
        author: String,
        language: String = "en-US",
        epubFileName: String,
        coverFileName: String? = nil,
        chapterCount: Int,
        addedAt: Date = Date(),
        lastOpenedAt: Date? = nil,
        position: ReadingPosition = .start,
        progressFraction: Double = 0,
        bookmarks: [BookBookmark] = []
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.language = language
        self.epubFileName = epubFileName
        self.coverFileName = coverFileName
        self.chapterCount = chapterCount
        self.addedAt = addedAt
        self.lastOpenedAt = lastOpenedAt
        self.position = position
        self.progressFraction = progressFraction
        self.bookmarks = bookmarks
    }
}

struct ReadingPosition: Codable, Hashable, Sendable {
    var chapterIndex: Int
    var characterOffset: Int

    static let start = ReadingPosition(chapterIndex: 0, characterOffset: 0)
}

struct BookBookmark: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var chapterIndex: Int
    var characterOffset: Int
    var chapterTitle: String
    var excerpt: String
    var createdAt: Date

    init(
        id: UUID = UUID(),
        chapterIndex: Int,
        characterOffset: Int,
        chapterTitle: String,
        excerpt: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.characterOffset = characterOffset
        self.chapterTitle = chapterTitle
        self.excerpt = excerpt
        self.createdAt = createdAt
    }
}

// MARK: - Parsed EPUB Models

struct EPUBBook: Sendable {
    let title: String
    let author: String
    let language: String
    let coverImageData: Data?
    let chapters: [EPUBChapter]
    let toc: [TOCEntry]
}

struct EPUBChapter: Identifiable, Sendable {
    let id: String
    let index: Int
    let title: String
    let href: String
    let paragraphs: [EPUBParagraph]
    let fullText: String
    let paragraphRanges: [ParagraphSpan]
}

struct EPUBParagraph: Sendable {
    enum Kind: Sendable {
        case heading
        case body
        case blockquote
    }

    let kind: Kind
    let text: String
}

struct ParagraphSpan: Sendable {
    let kind: EPUBParagraph.Kind
    let range: TextRange
}

struct TOCEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let chapterIndex: Int
    let depth: Int

    init(id: UUID = UUID(), title: String, chapterIndex: Int, depth: Int = 0) {
        self.id = id
        self.title = title
        self.chapterIndex = chapterIndex
        self.depth = depth
    }
}

// MARK: - Pagination & Speech Indexing Models

struct BookPage: Identifiable, Sendable {
    let id: PageKey
    let chapterIndex: Int
    let pageIndexInChapter: Int
    let globalPageIndex: Int
    let chapterTitle: String
    let text: String
    let chapterCharacterRange: TextRange
    let paragraphSpans: [ParagraphSpan]
    let sentences: [TextSentence]
}

struct PageKey: Hashable, Codable, Sendable {
    let bookID: UUID
    let chapterIndex: Int
    let pageIndex: Int
}

struct TextSentence: Identifiable, Hashable, Codable, Sendable {
    let id: Int
    let text: String
    let range: TextRange
    let words: [TextWord]
    let endsParagraph: Bool
}

struct TextWord: Identifiable, Hashable, Codable, Sendable {
    let id: Int
    let text: String
    let range: TextRange
}

// MARK: - Synthesized Audio Cache Models

struct PageAudioArtifact: Codable, Sendable {
    let pageKey: PageKey
    let voiceIdentifier: String
    let textHash: String
    let audioFileName: String
    let sampleRate: Double
    let totalFrames: Int64
    let sentences: [SentenceTiming]
}

struct SentenceTiming: Codable, Sendable {
    let sentenceID: Int
    let range: TextRange
    let startFrame: Int64
    let endFrame: Int64
    let words: [WordTiming]
}

struct WordTiming: Codable, Sendable {
    let range: TextRange
    let startFrame: Int64
    let endFrame: Int64
}

enum PageCacheStatus: Equatable, Sendable {
    case idle
    case synthesizing
    case ready
    case failed(String)
}

// MARK: - Reader Appearance & Audio Settings

enum ReadingTheme: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case paper
    case sepia
    case midnight

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: "System"
        case .paper: "Paper"
        case .sepia: "Sepia"
        case .midnight: "Midnight"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .auto: nil
        case .paper, .sepia: .light
        case .midnight: .dark
        }
    }

    func palette(for colorScheme: ColorScheme) -> ThemePalette {
        switch self {
        case .auto:
            return colorScheme == .dark ? .midnight : .paper
        case .paper:
            return .paper
        case .sepia:
            return .sepia
        case .midnight:
            return .midnight
        }
    }
}

struct ThemePalette: Sendable {
    let background: UIColor
    let primaryText: UIColor
    let secondaryText: UIColor
    let sentenceHighlight: UIColor
    let wordHighlight: UIColor
    let wordUnderline: UIColor
    let accent: UIColor

    var swiftUIBackground: Color { Color(uiColor: background) }
    var swiftUIPrimaryText: Color { Color(uiColor: primaryText) }
    var swiftUISecondaryText: Color { Color(uiColor: secondaryText) }
    var swiftUIAccent: Color { Color(uiColor: accent) }

    static let paper = ThemePalette(
        background: UIColor(red: 0.980, green: 0.969, blue: 0.945, alpha: 1.0),
        primaryText: UIColor(red: 0.125, green: 0.125, blue: 0.133, alpha: 1.0),
        secondaryText: UIColor(red: 0.431, green: 0.416, blue: 0.392, alpha: 1.0),
        sentenceHighlight: UIColor(red: 0.933, green: 0.855, blue: 0.678, alpha: 0.42),
        wordHighlight: UIColor(red: 0.847, green: 0.616, blue: 0.220, alpha: 0.38),
        wordUnderline: UIColor(red: 0.725, green: 0.478, blue: 0.118, alpha: 0.90),
        accent: UIColor(red: 0.690, green: 0.420, blue: 0.125, alpha: 1.0)
    )

    static let sepia = ThemePalette(
        background: UIColor(red: 0.949, green: 0.906, blue: 0.827, alpha: 1.0),
        primaryText: UIColor(red: 0.212, green: 0.165, blue: 0.118, alpha: 1.0),
        secondaryText: UIColor(red: 0.475, green: 0.396, blue: 0.314, alpha: 1.0),
        sentenceHighlight: UIColor(red: 0.847, green: 0.729, blue: 0.514, alpha: 0.45),
        wordHighlight: UIColor(red: 0.749, green: 0.490, blue: 0.165, alpha: 0.36),
        wordUnderline: UIColor(red: 0.608, green: 0.369, blue: 0.098, alpha: 0.95),
        accent: UIColor(red: 0.608, green: 0.369, blue: 0.098, alpha: 1.0)
    )

    static let midnight = ThemePalette(
        background: UIColor(red: 0.067, green: 0.071, blue: 0.082, alpha: 1.0),
        primaryText: UIColor(red: 0.894, green: 0.886, blue: 0.867, alpha: 1.0),
        secondaryText: UIColor(red: 0.576, green: 0.584, blue: 0.608, alpha: 1.0),
        sentenceHighlight: UIColor(red: 0.345, green: 0.498, blue: 0.765, alpha: 0.26),
        wordHighlight: UIColor(red: 0.412, green: 0.635, blue: 0.965, alpha: 0.38),
        wordUnderline: UIColor(red: 0.518, green: 0.737, blue: 1.000, alpha: 0.95),
        accent: UIColor(red: 0.467, green: 0.690, blue: 0.980, alpha: 1.0)
    )
}

enum ReadingFontFamily: String, CaseIterable, Identifiable, Codable, Sendable {
    case newYork
    case charter
    case georgia
    case palatino
    case sfPro

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .newYork: "New York"
        case .charter: "Charter"
        case .georgia: "Georgia"
        case .palatino: "Palatino"
        case .sfPro: "SF Pro"
        }
    }

    func uiFont(size: CGFloat, bold: Bool = false, italic: Bool = false) -> UIFont {
        let baseFont: UIFont
        switch self {
        case .newYork:
            let base = UIFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
            if let desc = base.fontDescriptor.withDesign(.serif) {
                baseFont = UIFont(descriptor: desc, size: size)
            } else {
                baseFont = base
            }
        case .charter:
            baseFont = UIFont(name: bold ? "Charter-Bold" : "Charter-Roman", size: size)
                ?? UIFont.systemFont(ofSize: size)
        case .georgia:
            baseFont = UIFont(name: bold ? "Georgia-Bold" : "Georgia", size: size)
                ?? UIFont.systemFont(ofSize: size)
        case .palatino:
            baseFont = UIFont(name: bold ? "Palatino-Bold" : "Palatino-Roman", size: size)
                ?? UIFont.systemFont(ofSize: size)
        case .sfPro:
            baseFont = UIFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        }

        if italic {
            var traits = baseFont.fontDescriptor.symbolicTraits
            traits.insert(.traitItalic)
            if let desc = baseFont.fontDescriptor.withSymbolicTraits(traits) {
                return UIFont(descriptor: desc, size: size)
            }
        }
        return baseFont
    }
}

enum HighlightGranularity: String, CaseIterable, Identifiable, Codable, Sendable {
    case wordAndSentence
    case sentenceOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .wordAndSentence: "Sentence & Word"
        case .sentenceOnly: "Sentence Only"
        }
    }
}

struct ReaderSettings: Codable, Equatable, Sendable {
    var theme: ReadingTheme = .auto
    var fontFamily: ReadingFontFamily = .newYork
    var fontSize: Double = 19.0
    var lineSpacing: Double = 7.5
    var horizontalMargin: Double = 24.0
    var playbackRate: Float = 1.0
    var voiceIdentifier: String? = nil
    var lookaheadPageCount: Int = 3
    var highlightGranularity: HighlightGranularity = .wordAndSentence
    var autoTurnPages: Bool = true
}

enum SleepTimerOption: Hashable, Identifiable, Sendable {
    case off
    case minutes(Int)
    case endOfPage
    case endOfChapter

    var id: String {
        switch self {
        case .off: "off"
        case .minutes(let m): "min_\(m)"
        case .endOfPage: "end_page"
        case .endOfChapter: "end_chapter"
        }
    }

    var label: String {
        switch self {
        case .off: "Off"
        case .minutes(let m): "\(m) min"
        case .endOfPage: "End of Page"
        case .endOfChapter: "End of Chapter"
        }
    }

    static let presets: [SleepTimerOption] = [
        .off,
        .minutes(5),
        .minutes(15),
        .minutes(30),
        .minutes(45),
        .minutes(60),
        .endOfPage,
        .endOfChapter
    ]
}

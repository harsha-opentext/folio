import CoreText
import Foundation
import NaturalLanguage
import UIKit

/// Paginates an entire EPUBBook using CoreText CTFramesetter so every page fits the exact
/// reading viewport and typography settings cleanly, and pre-indexes every sentence & word.
enum BookPaginator {
    static func paginate(
        bookID: UUID,
        book: EPUBBook,
        pageSize: CGSize,
        settings: ReaderSettings
    ) -> [BookPage] {
        guard pageSize.width > 80, pageSize.height > 100 else { return [] }

        var allPages: [BookPage] = []
        let dummyPalette = ThemePalette.paper

        for chapter in book.chapters {
            let chapterAttributed = makeAttributedString(
                text: chapter.fullText,
                paragraphSpans: chapter.paragraphRanges,
                settings: settings,
                palette: dummyPalette
            )

            let framesetter = CTFramesetterCreateWithAttributedString(chapterAttributed as CFAttributedString)
            let totalLength = chapterAttributed.length
            var currentOffset = 0
            var pageInChapter = 0

            let pathRect = CGRect(origin: .zero, size: pageSize)
            let path = CGPath(rect: pathRect, transform: nil)

            while currentOffset < totalLength {
                let frame = CTFramesetterCreateFrame(
                    framesetter,
                    CFRange(location: currentOffset, length: 0),
                    path,
                    nil
                )
                let visibleRange = CTFrameGetVisibleStringRange(frame)
                let advance = max(1, visibleRange.length)
                let nsRange = NSRange(location: currentOffset, length: min(advance, totalLength - currentOffset))

                let nsChapterText = chapter.fullText as NSString
                let rawPageText = nsChapterText.substring(with: nsRange)

                // Trim leading blank newlines at the top of subsequent pages while keeping offset accurate
                var trimmedStartDelta = 0
                while trimmedStartDelta < rawPageText.utf16.count {
                    let ch = (rawPageText as NSString).character(at: trimmedStartDelta)
                    if ch == 10 || ch == 13 || ch == 32 {
                        trimmedStartDelta += 1
                    } else {
                        break
                    }
                }

                let adjustedLocation = nsRange.location + trimmedStartDelta
                let adjustedLength = max(0, nsRange.length - trimmedStartDelta)

                if adjustedLength > 0 {
                    let adjustedRange = NSRange(location: adjustedLocation, length: adjustedLength)
                    let pageText = nsChapterText.substring(with: adjustedRange)
                    let trimmedCheck = pageText.trimmingCharacters(in: .whitespacesAndNewlines)

                    if !trimmedCheck.isEmpty {
                        let localSpans = sliceParagraphSpans(
                            chapter.paragraphRanges,
                            intersecting: adjustedRange
                        )
                        let sentences = indexSentences(in: pageText, language: book.language)

                        let key = PageKey(
                            bookID: bookID,
                            chapterIndex: chapter.index,
                            pageIndex: pageInChapter
                        )

                        allPages.append(
                            BookPage(
                                id: key,
                                chapterIndex: chapter.index,
                                pageIndexInChapter: pageInChapter,
                                globalPageIndex: allPages.count,
                                chapterTitle: chapter.title,
                                text: pageText,
                                chapterCharacterRange: TextRange(adjustedRange),
                                paragraphSpans: localSpans,
                                sentences: sentences
                            )
                        )
                        pageInChapter += 1
                    }
                }

                currentOffset += advance
            }
        }

        return allPages
    }

    /// Builds the styled NSAttributedString used both for CoreText measurement and live rendering.
    static func makeAttributedString(
        text: String,
        paragraphSpans: [ParagraphSpan],
        settings: ReaderSettings,
        palette: ThemePalette
    ) -> NSMutableAttributedString {
        let baseSize = CGFloat(settings.fontSize)
        let bodyFont = settings.fontFamily.uiFont(size: baseSize)
        let headingFont = settings.fontFamily.uiFont(size: baseSize * 1.28, bold: true)
        let quoteFont = settings.fontFamily.uiFont(size: baseSize * 0.96, italic: true)

        let bodyParagraph = NSMutableParagraphStyle()
        bodyParagraph.lineSpacing = CGFloat(settings.lineSpacing)
        bodyParagraph.paragraphSpacing = CGFloat(settings.fontSize * 0.48)
        bodyParagraph.alignment = .natural
        bodyParagraph.hyphenationFactor = 0.65

        let headingParagraph = NSMutableParagraphStyle()
        headingParagraph.lineSpacing = CGFloat(settings.lineSpacing * 0.7)
        headingParagraph.paragraphSpacing = CGFloat(settings.fontSize * 0.7)
        headingParagraph.paragraphSpacingBefore = CGFloat(settings.fontSize * 0.25)
        headingParagraph.alignment = .natural

        let quoteParagraph = NSMutableParagraphStyle()
        quoteParagraph.lineSpacing = CGFloat(settings.lineSpacing)
        quoteParagraph.paragraphSpacing = CGFloat(settings.fontSize * 0.52)
        quoteParagraph.headIndent = 18
        quoteParagraph.firstLineHeadIndent = 18
        quoteParagraph.tailIndent = -14

        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: bodyFont,
                .foregroundColor: palette.primaryText,
                .paragraphStyle: bodyParagraph
            ]
        )

        let totalLength = attributed.length
        for span in paragraphSpans {
            let clampedLoc = max(0, min(span.range.location, totalLength))
            let clampedLen = max(0, min(span.range.length, totalLength - clampedLoc))
            guard clampedLen > 0 else { continue }
            let range = NSRange(location: clampedLoc, length: clampedLen)

            switch span.kind {
            case .heading:
                attributed.addAttributes([
                    .font: headingFont,
                    .paragraphStyle: headingParagraph,
                    .foregroundColor: palette.primaryText
                ], range: range)
            case .blockquote:
                attributed.addAttributes([
                    .font: quoteFont,
                    .paragraphStyle: quoteParagraph,
                    .foregroundColor: palette.secondaryText
                ], range: range)
            case .body:
                break
            }
        }

        return attributed
    }

    static func globalPageIndex(
        for position: ReadingPosition,
        in pages: [BookPage]
    ) -> Int {
        guard !pages.isEmpty else { return 0 }

        if let exact = pages.firstIndex(where: {
            $0.chapterIndex == position.chapterIndex &&
            $0.chapterCharacterRange.contains(position.characterOffset)
        }) {
            return exact
        }

        if let firstOfChapter = pages.firstIndex(where: { $0.chapterIndex == position.chapterIndex }) {
            let chapterPages = pages.filter { $0.chapterIndex == position.chapterIndex }
            if let last = chapterPages.last, position.characterOffset >= last.chapterCharacterRange.endLocation {
                return last.globalPageIndex
            }
            return firstOfChapter
        }

        return min(max(0, position.chapterIndex), pages.count - 1)
    }

    // MARK: - Private Helpers

    private static func sliceParagraphSpans(
        _ spans: [ParagraphSpan],
        intersecting pageRange: NSRange
    ) -> [ParagraphSpan] {
        var result: [ParagraphSpan] = []
        let pageEnd = pageRange.location + pageRange.length

        for span in spans {
            let start = max(span.range.location, pageRange.location)
            let end = min(span.range.endLocation, pageEnd)
            if end > start {
                result.append(
                    ParagraphSpan(
                        kind: span.kind,
                        range: TextRange(location: start - pageRange.location, length: end - start)
                    )
                )
            }
        }
        return result
    }

    private static func indexSentences(in pageText: String, language: String) -> [TextSentence] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = pageText
        if let nlLang = nlLanguage(from: language) {
            tokenizer.setLanguage(nlLang)
        }

        var sentences: [TextSentence] = []
        var nextID = 0

        tokenizer.enumerateTokens(in: pageText.startIndex..<pageText.endIndex) { tokenRange, _ in
            let rawSlice = String(pageText[tokenRange])
            let trimmed = rawSlice.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return true }

            let rawNSRange = NSRange(tokenRange, in: pageText)
            let trimmedRange = trimmedNSRange(within: pageText, rawRange: rawNSRange)
            guard trimmedRange.length > 0 else { return true }

            let sentenceText = (pageText as NSString).substring(with: trimmedRange)
            let words = indexWords(in: pageText, within: trimmedRange, language: language)
            let endsParagraph = rawSlice.contains("\n")

            sentences.append(
                TextSentence(
                    id: nextID,
                    text: sentenceText,
                    range: TextRange(trimmedRange),
                    words: words,
                    endsParagraph: endsParagraph
                )
            )
            nextID += 1
            return true
        }

        // Fallback if tokenizer yields nothing for short symbols/titles
        if sentences.isEmpty {
            let trimmed = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let fullNSRange = NSRange(location: 0, length: (pageText as NSString).length)
                let range = trimmedNSRange(within: pageText, rawRange: fullNSRange)
                let words = indexWords(in: pageText, within: range, language: language)
                sentences.append(
                    TextSentence(
                        id: 0,
                        text: trimmed,
                        range: TextRange(range),
                        words: words,
                        endsParagraph: true
                    )
                )
            }
        }

        return sentences
    }

    private static func indexWords(
        in pageText: String,
        within sentenceRange: NSRange,
        language: String
    ) -> [TextWord] {
        guard let swiftRange = Range(sentenceRange, in: pageText) else { return [] }

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = pageText
        if let nlLang = nlLanguage(from: language) {
            tokenizer.setLanguage(nlLang)
        }

        var words: [TextWord] = []
        var idx = 0
        tokenizer.enumerateTokens(in: swiftRange) { tokenRange, _ in
            let text = String(pageText[tokenRange])
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return true
            }
            let nsRange = NSRange(tokenRange, in: pageText)
            words.append(TextWord(id: idx, text: text, range: TextRange(nsRange)))
            idx += 1
            return true
        }
        return words
    }

    private static func trimmedNSRange(within text: String, rawRange: NSRange) -> NSRange {
        let ns = text as NSString
        var start = rawRange.location
        var end = rawRange.location + rawRange.length
        let whitespace = CharacterSet.whitespacesAndNewlines

        while start < end {
            let scalar = UnicodeScalar(ns.character(at: start))
            if let scalar, whitespace.contains(scalar) {
                start += 1
            } else {
                break
            }
        }
        while end > start {
            let scalar = UnicodeScalar(ns.character(at: end - 1))
            if let scalar, whitespace.contains(scalar) {
                end -= 1
            } else {
                break
            }
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    private static func nlLanguage(from bcp47: String) -> NLLanguage? {
        let primary = bcp47.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)?.lowercased() ?? "en"
        return NLLanguage(rawValue: primary)
    }
}

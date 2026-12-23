import Foundation
import UIKit

enum EPUBParserError: LocalizedError {
    case missingContainerXML
    case missingOPFPath
    case invalidOPF
    case emptyBook

    var errorDescription: String? {
        switch self {
        case .missingContainerXML: "EPUB is missing META-INF/container.xml."
        case .missingOPFPath: "Could not locate package OPF file in container.xml."
        case .invalidOPF: "Could not parse the book's OPF metadata and spine."
        case .emptyBook: "No readable text chapters were found in this EPUB."
        }
    }
}

/// Complete pure-Swift EPUB 2 & EPUB 3 parser.
enum EPUBParser {
    static func parse(fileURL: URL) throws -> EPUBBook {
        let archive = try ZipArchive(url: fileURL)

        // 1. Locate OPF path via META-INF/container.xml
        guard let containerData = try? archive.extractData(at: "META-INF/container.xml") else {
            throw EPUBParserError.missingContainerXML
        }
        guard let opfRelativePath = ContainerXMLParser.parseRootfilePath(data: containerData) else {
            throw EPUBParserError.missingOPFPath
        }

        // 2. Parse OPF package document
        let opfData = try archive.extractData(at: opfRelativePath)
        guard let opf = OPFParser.parse(data: opfData) else {
            throw EPUBParserError.invalidOPF
        }

        let opfBaseDir = directoryPath(of: opfRelativePath)

        // 3. Extract cover image (EPUB 3 cover-image property, EPUB 2 meta cover, or heuristic)
        let coverData = extractCoverImage(archive: archive, opf: opf, baseDir: opfBaseDir)

        // 4. Parse TOC (prefer EPUB 3 nav document, fall back to EPUB 2 NCX)
        let rawTOC = parseTOCEntries(archive: archive, opf: opf, baseDir: opfBaseDir)

        // 5. Parse each spine item into structured paragraphs & plain text
        var chapters: [EPUBChapter] = []
        var hrefToChapterIndex: [String: Int] = [:]

        for itemrefID in opf.spineItemIDs {
            guard let manifestItem = opf.manifest[itemrefID] else { continue }
            let resolvedPath = resolveRelativePath(manifestItem.href, relativeTo: opfBaseDir)
            guard let xhtmlData = try? archive.extractData(at: resolvedPath) else { continue }

            let extracted = XHTMLContentExtractor.extract(from: xhtmlData)
            guard !extracted.paragraphs.isEmpty else { continue }

            let chapterIndex = chapters.count
            let normalizedHref = ZipArchive.normalizePath(resolvedPath)
            hrefToChapterIndex[normalizedHref] = chapterIndex

            let tocTitle = rawTOC.first {
                ZipArchive.normalizePath($0.resolvedHref) == normalizedHref
            }?.title

            let title = tocTitle
                ?? extracted.inferredTitle
                ?? "Chapter \(chapterIndex + 1)"

            let (fullText, spans) = buildChapterText(from: extracted.paragraphs)
            guard !fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            chapters.append(
                EPUBChapter(
                    id: itemrefID,
                    index: chapterIndex,
                    title: title,
                    href: resolvedPath,
                    paragraphs: extracted.paragraphs,
                    fullText: fullText,
                    paragraphRanges: spans
                )
            )
        }

        guard !chapters.isEmpty else {
            throw EPUBParserError.emptyBook
        }

        // 6. Map TOC entries to resolved chapter indices
        var toc: [TOCEntry] = []
        for item in rawTOC {
            let normalized = ZipArchive.normalizePath(item.resolvedHref)
            if let index = hrefToChapterIndex[normalized] {
                toc.append(TOCEntry(title: item.title, chapterIndex: index, depth: item.depth))
            }
        }
        if toc.isEmpty {
            toc = chapters.map { TOCEntry(title: $0.title, chapterIndex: $0.index, depth: 0) }
        }

        let fallbackTitle = fileURL.deletingPathExtension().lastPathComponent
        return EPUBBook(
            title: opf.title.isEmpty ? fallbackTitle : opf.title,
            author: opf.author.isEmpty ? "Unknown Author" : opf.author,
            language: opf.language.isEmpty ? "en-US" : opf.language,
            coverImageData: coverData,
            chapters: chapters,
            toc: toc
        )
    }

    private static func buildChapterText(from paragraphs: [EPUBParagraph]) -> (String, [ParagraphSpan]) {
        var result = ""
        var spans: [ParagraphSpan] = []
        var utf16Offset = 0

        for (idx, paragraph) in paragraphs.enumerated() {
            let trimmed = paragraph.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if !result.isEmpty {
                result.append("\n\n")
                utf16Offset += 2
            }

            let length = trimmed.utf16.count
            spans.append(ParagraphSpan(kind: paragraph.kind, range: TextRange(location: utf16Offset, length: length)))
            result.append(trimmed)
            utf16Offset += length

            _ = idx
        }

        return (result, spans)
    }

    private static func extractCoverImage(
        archive: ZipArchive,
        opf: OPFPackage,
        baseDir: String
    ) -> Data? {
        // Priority 1: EPUB 3 properties="cover-image"
        if let item = opf.manifest.values.first(where: { $0.properties.contains("cover-image") }) {
            let path = resolveRelativePath(item.href, relativeTo: baseDir)
            if let data = try? archive.extractData(at: path), UIImage(data: data) != nil {
                return data
            }
        }

        // Priority 2: EPUB 2 <meta name="cover" content="itemID"/>
        if let coverID = opf.coverMetaID, let item = opf.manifest[coverID] {
            let path = resolveRelativePath(item.href, relativeTo: baseDir)
            if let data = try? archive.extractData(at: path), UIImage(data: data) != nil {
                return data
            }
        }

        // Priority 3: Heuristic image manifest item containing "cover"
        if let item = opf.manifest.values.first(where: {
            $0.mediaType.hasPrefix("image/") &&
            ($0.id.lowercased().contains("cover") || $0.href.lowercased().contains("cover"))
        }) {
            let path = resolveRelativePath(item.href, relativeTo: baseDir)
            if let data = try? archive.extractData(at: path), UIImage(data: data) != nil {
                return data
            }
        }

        return nil
    }

    private static func parseTOCEntries(
        archive: ZipArchive,
        opf: OPFPackage,
        baseDir: String
    ) -> [RawTOCItem] {
        // EPUB 3 Nav Document
        if let navItem = opf.manifest.values.first(where: { $0.properties.contains("nav") }) {
            let navPath = resolveRelativePath(navItem.href, relativeTo: baseDir)
            let navDir = directoryPath(of: navPath)
            if let data = try? archive.extractData(at: navPath) {
                let items = NavTOCParser.parse(data: data, baseDir: navDir)
                if !items.isEmpty { return items }
            }
        }

        // EPUB 2 NCX Document
        let ncxItem = opf.spineTOCManifestID.flatMap { opf.manifest[$0] }
            ?? opf.manifest.values.first(where: { $0.mediaType == "application/x-dtbncx+xml" })

        if let ncxItem {
            let ncxPath = resolveRelativePath(ncxItem.href, relativeTo: baseDir)
            let ncxDir = directoryPath(of: ncxPath)
            if let data = try? archive.extractData(at: ncxPath) {
                let items = NCXTOCParser.parse(data: data, baseDir: ncxDir)
                if !items.isEmpty { return items }
            }
        }

        return []
    }

    fileprivate static func directoryPath(of filePath: String) -> String {
        let normalized = filePath.replacingOccurrences(of: "\\", with: "/")
        guard let slash = normalized.lastIndex(of: "/") else { return "" }
        return String(normalized[..<slash])
    }

    fileprivate static func resolveRelativePath(_ href: String, relativeTo baseDir: String) -> String {
        let withoutFragment = href.split(separator: "#", maxSplits: 1).first.map(String.init) ?? href
        let decoded = withoutFragment.removingPercentEncoding ?? withoutFragment
        if baseDir.isEmpty {
            return decoded
        }
        return "\(baseDir)/\(decoded)"
    }
}

// MARK: - container.xml Parser

private final class ContainerXMLParser: NSObject, XMLParserDelegate {
    private var rootfilePath: String?

    static func parseRootfilePath(data: Data) -> String? {
        let delegate = ContainerXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.rootfilePath
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if local.lowercased() == "rootfile", let fullPath = attributeDict["full-path"] {
            rootfilePath = fullPath
            parser.abortParsing()
        }
    }
}

// MARK: - OPF Package Parser

private struct OPFManifestItem {
    let id: String
    let href: String
    let mediaType: String
    let properties: Set<String>
}

private struct OPFPackage {
    var title = ""
    var author = ""
    var language = ""
    var coverMetaID: String?
    var spineTOCManifestID: String?
    var manifest: [String: OPFManifestItem] = [:]
    var spineItemIDs: [String] = []
}

private final class OPFParser: NSObject, XMLParserDelegate {
    private var package = OPFPackage()
    private var currentElement = ""
    private var currentText = ""

    static func parse(data: Data) -> OPFPackage? {
        let delegate = OPFParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() || !delegate.package.spineItemIDs.isEmpty else {
            return nil
        }
        return delegate.package
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
        currentElement = local
        currentText = ""

        switch local {
        case "meta":
            if attributeDict["name"]?.lowercased() == "cover",
               let content = attributeDict["content"], !content.isEmpty {
                package.coverMetaID = content
            }
        case "item":
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                let mediaType = attributeDict["media-type"] ?? ""
                let props = Set((attributeDict["properties"] ?? "").split(separator: " ").map(String.init))
                package.manifest[id] = OPFManifestItem(
                    id: id,
                    href: href,
                    mediaType: mediaType,
                    properties: props
                )
            }
        case "spine":
            package.spineTOCManifestID = attributeDict["toc"]
        case "itemref":
            let linear = attributeDict["linear"]?.lowercased() ?? "yes"
            if linear != "no", let idref = attributeDict["idref"] {
                package.spineItemIDs.append(idref)
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        switch local {
        case "title":
            if package.title.isEmpty { package.title = trimmed }
        case "creator":
            if package.author.isEmpty { package.author = trimmed }
        case "language":
            if package.language.isEmpty { package.language = trimmed }
        default:
            break
        }
        currentText = ""
    }
}

// MARK: - TOC Parsers (EPUB 3 Nav + EPUB 2 NCX)

private struct RawTOCItem {
    let title: String
    let resolvedHref: String
    let depth: Int
}

private final class NavTOCParser: NSObject, XMLParserDelegate {
    private let baseDir: String
    private var items: [RawTOCItem] = []
    private var inTOCNac = false
    private var navDepth = 0
    private var listDepth = 0
    private var currentHref: String?
    private var currentLabel = ""

    init(baseDir: String) {
        self.baseDir = baseDir
    }

    static func parse(data: Data, baseDir: String) -> [RawTOCItem] {
        let delegate = NavTOCParser(baseDir: baseDir)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.items
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
        if local == "nav" {
            let epubType = attributeDict["epub:type"] ?? attributeDict["type"] ?? ""
            if epubType.lowercased().contains("toc") || !inTOCNac {
                inTOCNac = true
                navDepth += 1
            }
        } else if inTOCNac {
            if local == "ol" || local == "ul" {
                listDepth += 1
            } else if local == "a", let href = attributeDict["href"] {
                currentHref = href
                currentLabel = ""
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentHref != nil {
            currentLabel.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
        if local == "nav", inTOCNac {
            navDepth -= 1
            if navDepth <= 0 { inTOCNac = false }
        } else if inTOCNac {
            if local == "ol" || local == "ul" {
                listDepth = max(0, listDepth - 1)
            } else if local == "a", let href = currentHref {
                let label = currentLabel
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty {
                    let resolved = EPUBParser.resolveRelativePath(href, relativeTo: baseDir)
                    items.append(RawTOCItem(title: label, resolvedHref: resolved, depth: max(0, listDepth - 1)))
                }
                currentHref = nil
                currentLabel = ""
            }
        }
    }
}

private final class NCXTOCParser: NSObject, XMLParserDelegate {
    private let baseDir: String
    private var items: [RawTOCItem] = []
    private var depth = 0
    private var labelStack: [String] = []
    private var capturingText = false
    private var buffer = ""

    init(baseDir: String) {
        self.baseDir = baseDir
    }

    static func parse(data: Data, baseDir: String) -> [RawTOCItem] {
        let delegate = NCXTOCParser(baseDir: baseDir)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.items
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
        switch local {
        case "navpoint":
            depth += 1
            labelStack.append("")
        case "text":
            if depth > 0 {
                capturingText = true
                buffer = ""
            }
        case "content":
            if depth > 0, let src = attributeDict["src"] {
                let title = (labelStack.last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty {
                    let resolved = EPUBParser.resolveRelativePath(src, relativeTo: baseDir)
                    items.append(RawTOCItem(title: title, resolvedHref: resolved, depth: max(0, depth - 1)))
                }
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturingText {
            buffer.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
        switch local {
        case "text":
            if capturingText, !labelStack.isEmpty {
                let cleaned = buffer
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if labelStack[labelStack.count - 1].isEmpty {
                    labelStack[labelStack.count - 1] = cleaned
                }
            }
            capturingText = false
            buffer = ""
        case "navpoint":
            depth = max(0, depth - 1)
            if !labelStack.isEmpty { labelStack.removeLast() }
        default:
            break
        }
    }
}

// MARK: - Resilient XHTML Content Extractor

private struct ExtractedXHTML {
    let inferredTitle: String?
    let paragraphs: [EPUBParagraph]
}

private final class XHTMLContentExtractor: NSObject, XMLParserDelegate {
    private var paragraphs: [EPUBParagraph] = []
    private var inferredTitle: String?
    private var currentBuffer = ""
    private var currentKind: EPUBParagraph.Kind = .body
    private var insideBody = false
    private var skipDepth = 0
    private var insideHeading = false
    private var insideBlockquote = false
    private var parsedSuccessfully = false

    private static let blockTags: Set<String> = [
        "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6",
        "blockquote", "section", "article", "pre", "dd", "dt", "tr"
    ]
    private static let headingTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
    private static let ignoredTags: Set<String> = ["head", "script", "style", "svg", "nav", "noscript"]

    static func extract(from data: Data) -> ExtractedXHTML {
        let delegate = XHTMLContentExtractor()
        let sanitized = preprocessHTMLEntities(in: data)
        let parser = XMLParser(data: sanitized)
        parser.delegate = delegate
        delegate.parsedSuccessfully = parser.parse()
        delegate.flushBuffer()

        if !delegate.paragraphs.isEmpty {
            return ExtractedXHTML(
                inferredTitle: delegate.inferredTitle,
                paragraphs: delegate.paragraphs
            )
        }

        // Resilient fallback for malformed HTML chapters
        return fallbackExtract(from: data)
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let tag = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()

        if Self.ignoredTags.contains(tag) {
            skipDepth += 1
            return
        }
        guard skipDepth == 0 else { return }

        if tag == "body" {
            insideBody = true
            return
        }
        guard insideBody else { return }

        if tag == "br" {
            currentBuffer.append("\n")
            return
        }

        if Self.blockTags.contains(tag) {
            flushBuffer()
            if Self.headingTags.contains(tag) {
                insideHeading = true
                currentKind = .heading
            } else if tag == "blockquote" {
                insideBlockquote = true
                currentKind = .blockquote
            } else {
                currentKind = insideBlockquote ? .blockquote : .body
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideBody, skipDepth == 0 else { return }
        currentBuffer.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let tag = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()

        if Self.ignoredTags.contains(tag) {
            skipDepth = max(0, skipDepth - 1)
            return
        }
        guard skipDepth == 0 else { return }

        if tag == "body" {
            flushBuffer()
            insideBody = false
            return
        }

        if Self.blockTags.contains(tag) {
            flushBuffer()
            if Self.headingTags.contains(tag) { insideHeading = false }
            if tag == "blockquote" { insideBlockquote = false }
            currentKind = insideBlockquote ? .blockquote : .body
        }
    }

    private func flushBuffer() {
        let cleaned = normalizeWhitespace(currentBuffer)
        currentBuffer = ""
        guard !cleaned.isEmpty else { return }

        let kind: EPUBParagraph.Kind = insideHeading ? .heading : currentKind
        if kind == .heading, inferredTitle == nil {
            inferredTitle = cleaned
        }
        paragraphs.append(EPUBParagraph(kind: kind, text: cleaned))
    }

    private func normalizeWhitespace(_ raw: String) -> String {
        let lines = raw.components(separatedBy: .newlines)
        let normalized = lines
            .map { $0.replacingOccurrences(of: "[ \\t\\u{00A0}]+", with: " ", options: .regularExpression) }
            .joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized
    }

    /// Replaces common HTML named entities that strict XMLParser rejects.
    private static func preprocessHTMLEntities(in data: Data) -> Data {
        guard var html = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1) else {
            return data
        }

        let entities: [(String, String)] = [
            ("&nbsp;", "&#160;"),
            ("&mdash;", "&#8212;"),
            ("&ndash;", "&#8211;"),
            ("&hellip;", "&#8230;"),
            ("&ldquo;", "&#8220;"),
            ("&rdquo;", "&#8221;"),
            ("&lsquo;", "&#8216;"),
            ("&rsquo;", "&#8217;"),
            ("&copy;", "&#169;"),
            ("&reg;", "&#174;"),
            ("&trade;", "&#8482;"),
            ("&bull;", "&#8226;"),
            ("&middot;", "&#183;"),
            ("&eacute;", "&#233;"),
            ("&egrave;", "&#232;"),
            ("&agrave;", "&#224;"),
            ("&ouml;", "&#246;"),
            ("&uuml;", "&#252;")
        ]

        for (named, numeric) in entities {
            if html.contains(named) {
                html = html.replacingOccurrences(of: named, with: numeric)
            }
        }
        return Data(html.utf8)
    }

    private static func fallbackExtract(from data: Data) -> ExtractedXHTML {
        guard var raw = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1) else {
            return ExtractedXHTML(inferredTitle: nil, paragraphs: [])
        }

        // Remove head/style/script blocks
        raw = raw.replacingOccurrences(
            of: "(?is)<(head|script|style)[^>]*>.*?</\\1>",
            with: "",
            options: .regularExpression
        )
        // Mark paragraph boundaries
        raw = raw.replacingOccurrences(
            of: "(?i)</?(p|div|h[1-6]|li|blockquote|br)[^>]*>",
            with: "\n\n",
            options: .regularExpression
        )
        // Strip remaining tags
        raw = raw.replacingOccurrences(
            of: "<[^>]+>",
            with: "",
            options: .regularExpression
        )
        raw = decodeBasicEntities(raw)

        let blocks = raw
            .components(separatedBy: "\n\n")
            .map {
                $0.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }

        let paragraphs = blocks.enumerated().map { idx, text in
            EPUBParagraph(kind: idx == 0 && text.count < 80 ? .heading : .body, text: text)
        }
        return ExtractedXHTML(inferredTitle: paragraphs.first?.kind == .heading ? paragraphs.first?.text : nil, paragraphs: paragraphs)
    }

    private static func decodeBasicEntities(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&mdash;", with: "—")
            .replacingOccurrences(of: "&ndash;", with: "–")
            .replacingOccurrences(of: "&rsquo;", with: "’")
            .replacingOccurrences(of: "&lsquo;", with: "‘")
            .replacingOccurrences(of: "&rdquo;", with: "”")
            .replacingOccurrences(of: "&ldquo;", with: "“")
            .replacingOccurrences(of: "&hellip;", with: "…")
    }
}

// MARK: - Built-in Valid Sample EPUB Builder

enum SampleEPUBBuilder {
    /// Generates a complete, valid EPUB 3 archive so users can test reading, pagination,
    /// lookahead TTS caching, and word highlighting immediately on launch.
    static func writeSampleEPUB(to destinationURL: URL) throws {
        let coverPNG = renderSampleCoverPNG()

        let mimetype = Data("application/epub+zip".utf8)

        let containerXML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """.utf8)

        let contentOPF = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="uid">folio-sample-night-library-001</dc:identifier>
            <dc:title>Notes from the Quiet Library</dc:title>
            <dc:creator>Clara Vance</dc:creator>
            <dc:language>en-US</dc:language>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="cover-img" href="cover.png" media-type="image/png" properties="cover-image"/>
            <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch3" href="chapter3.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="ch1"/>
            <itemref idref="ch2"/>
            <itemref idref="ch3"/>
          </spine>
        </package>
        """.utf8)

        let navXHTML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <head><title>Contents</title></head>
        <body>
          <nav epub:type="toc">
            <ol>
              <li><a href="chapter1.xhtml">Chapter I: Rain on the Skylight</a></li>
              <li><a href="chapter2.xhtml">Chapter II: The Paper Map</a></li>
              <li><a href="chapter3.xhtml">Chapter III: Voices in the Margin</a></li>
            </ol>
          </nav>
        </body>
        </html>
        """.utf8)

        let ch1 = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><title>Chapter I: Rain on the Skylight</title></head>
        <body>
          <h1>Chapter I: Rain on the Skylight</h1>
          <p>The library did not close at dusk; it merely softened. Along the upper gallery, brass lamps warmed into an amber glow while fine coastal rain tapped steadily against the tall glass skylight.</p>
          <p>Julian climbed the narrow spiral stair with a clothbound notebook tucked under his arm. Every evening he chose a different alcove, believing that a room changes the cadence of the prose you read inside it.</p>
          <p>Tonight he settled beside the atlas shelves. The air carried the faint cedar scent of archival boxes and the crisp mineral smell of damp stone drifting up from the courtyard below.</p>
          <blockquote>A book read aloud does not hurry. It asks you to inhabit every comma, every breath, and every pause between two thoughts.</blockquote>
          <p>He opened the volume to a ribbon bookmark left there the previous autumn. Outside, a ferry horn sounded across the harbor, low and unhurried, answering the quiet rhythm of the rain.</p>
          <p>Downstairs, the reading tables stood mostly empty. Only two students remained near the east window, turning heavy pages with the careful reverence usually reserved for museum glass.</p>
          <p>Julian traced the first paragraph with his thumb. Reading silently had always felt like sketching a landscape in pencil; hearing the sentences spoken felt like watching sunlight slowly fill the valley with color.</p>
          <p>He turned to the second leaf, already curious about the next passage waiting just ahead.</p>
        </body>
        </html>
        """.utf8)

        let ch2 = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><title>Chapter II: The Paper Map</title></head>
        <body>
          <h1>Chapter II: The Paper Map</h1>
          <p>Folded between pages forty-two and forty-three lay a hand-drawn map of the northern islands, inked in slate blue on cotton paper so thin it felt almost like silk.</p>
          <p>Whoever had drafted it cared less about roads than about sound. Tiny cursive annotations marked where wind funneled through sea caves, where cedar groves hushed the surf, and where church bells echoed twice across the inlet.</p>
          <p>Julian spread the sheet flat under the lamp. At the western headland, a neat circle enclosed three words: listen before sunrise.</p>
          <p>He wondered how many travelers had passed through those coves without ever stopping to notice how a coastline speaks when the tide turns. Most journeys were measured in miles and schedules, rarely in attention.</p>
          <p>As the rain eased to a silver mist, the skylight cleared enough to reveal a thin crescent moon sliding behind fast Atlantic clouds.</p>
          <p>He folded the map back along its worn creases and resolved to take the morning ferry before the first commuters reached the pier.</p>
        </body>
        </html>
        """.utf8)

        let ch3 = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><title>Chapter III: Voices in the Margin</title></head>
        <body>
          <h1>Chapter III: Voices in the Margin</h1>
          <p>On the final leaves of the notebook, three distinct handwritings answered one another across decades. The oldest ink had faded to sepia; the newest still shone slightly dark under the desk lamp.</p>
          <p>None of the writers signed a full name. They left initials, dates, and small observations about weather, tea, and paragraphs that had steadied them through difficult winters.</p>
          <blockquote>We think we read alone, yet every well-loved chapter is a quiet room still warm from the people who sat there before us.</blockquote>
          <p>Julian uncapped his fountain pen, hesitated a moment, and added a single line near the bottom margin: heard the rain stop over the harbor; ready for the morning boat.</p>
          <p>When he closed the cover, the silence in the gallery felt bright and companionable, like the pause right after a favorite melody finishes its final note.</p>
        </body>
        </html>
        """.utf8)

        let zipData = SimpleZipWriter.buildArchive(files: [
            .init(path: "mimetype", data: mimetype),
            .init(path: "META-INF/container.xml", data: containerXML),
            .init(path: "OEBPS/content.opf", data: contentOPF),
            .init(path: "OEBPS/nav.xhtml", data: navXHTML),
            .init(path: "OEBPS/cover.png", data: coverPNG),
            .init(path: "OEBPS/chapter1.xhtml", data: ch1),
            .init(path: "OEBPS/chapter2.xhtml", data: ch2),
            .init(path: "OEBPS/chapter3.xhtml", data: ch3)
        ])

        try zipData.write(to: destinationURL, options: .atomic)
    }

    private static func renderSampleCoverPNG() -> Data {
        let size = CGSize(width: 600, height: 900)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            let colors = [
                UIColor(red: 0.11, green: 0.18, blue: 0.24, alpha: 1.0).cgColor,
                UIColor(red: 0.20, green: 0.30, blue: 0.34, alpha: 1.0).cgColor,
                UIColor(red: 0.10, green: 0.14, blue: 0.18, alpha: 1.0).cgColor
            ]
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: [0.0, 0.55, 1.0]
            ) {
                ctx.cgContext.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }

            // Subtle gold border
            let border = rect.insetBy(dx: 36, dy: 36)
            ctx.cgContext.setStrokeColor(UIColor(red: 0.87, green: 0.76, blue: 0.55, alpha: 0.55).cgColor)
            ctx.cgContext.setLineWidth(2)
            ctx.cgContext.stroke(border)

            let titleStyle = NSMutableParagraphStyle()
            titleStyle.alignment = .center
            titleStyle.lineSpacing = 8

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont(name: "Georgia-Bold", size: 48) ?? UIFont.boldSystemFont(ofSize: 48),
                .foregroundColor: UIColor(red: 0.96, green: 0.93, blue: 0.86, alpha: 1.0),
                .paragraphStyle: titleStyle
            ]
            NSString(string: "Notes from\nthe Quiet\nLibrary").draw(
                in: CGRect(x: 64, y: 210, width: size.width - 128, height: 280),
                withAttributes: titleAttrs
            )

            let authorAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont(name: "Georgia", size: 26) ?? UIFont.systemFont(ofSize: 26),
                .foregroundColor: UIColor(red: 0.87, green: 0.76, blue: 0.55, alpha: 0.92),
                .paragraphStyle: titleStyle
            ]
            NSString(string: "CLARA VANCE").draw(
                in: CGRect(x: 64, y: 690, width: size.width - 128, height: 60),
                withAttributes: authorAttrs
            )
        }
        return image.pngData() ?? Data()
    }
}

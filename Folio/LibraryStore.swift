import Foundation
import Observation
import UIKit

@MainActor
@Observable
final class LibraryStore {
    private(set) var books: [BookRecord] = []
    var settings: ReaderSettings = ReaderSettings()

    private let rootDirectory: URL
    private let booksDirectory: URL
    private let coversDirectory: URL
    private let libraryIndexURL: URL
    private let settingsURL: URL
    private var coverCache: [UUID: UIImage] = [:]

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.rootDirectory = docs.appendingPathComponent("FolioLibrary", isDirectory: true)
        self.booksDirectory = rootDirectory.appendingPathComponent("Books", isDirectory: true)
        self.coversDirectory = rootDirectory.appendingPathComponent("Covers", isDirectory: true)
        self.libraryIndexURL = rootDirectory.appendingPathComponent("library.json")
        self.settingsURL = rootDirectory.appendingPathComponent("settings.json")

        try? FileManager.default.createDirectory(at: booksDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: coversDirectory, withIntermediateDirectories: true)

        loadFromDisk()
    }

    var mostRecentBook: BookRecord? {
        books.sorted {
            ($0.lastOpenedAt ?? $0.addedAt) > ($1.lastOpenedAt ?? $1.addedAt)
        }.first
    }

    // MARK: - Import & Loading

    func importEPUB(from sourceURL: URL) async throws -> BookRecord {
        let needsScope = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if needsScope { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let bookID = UUID()
        let epubFileName = "\(bookID.uuidString).epub"
        let destinationURL = booksDirectory.appendingPathComponent(epubFileName)

        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)

        let parsed: EPUBBook
        do {
            parsed = try await Task.detached(priority: .userInitiated) {
                try EPUBParser.parse(fileURL: destinationURL)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }

        var coverFileName: String?
        if let coverData = parsed.coverImageData, let image = UIImage(data: coverData) {
            let fileName = "\(bookID.uuidString).jpg"
            let coverURL = coversDirectory.appendingPathComponent(fileName)
            if let jpeg = image.jpegData(compressionQuality: 0.85) {
                try? jpeg.write(to: coverURL, options: .atomic)
                coverFileName = fileName
                coverCache[bookID] = image
            }
        }

        let record = BookRecord(
            id: bookID,
            title: parsed.title,
            author: parsed.author,
            language: parsed.language,
            epubFileName: epubFileName,
            coverFileName: coverFileName,
            chapterCount: parsed.chapters.count,
            addedAt: Date(),
            lastOpenedAt: Date(),
            position: .start,
            progressFraction: 0
        )

        books.insert(record, at: 0)
        persistLibrary()
        return record
    }

    func importSampleBook() async throws -> BookRecord {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotesFromTheQuietLibrary-\(UUID().uuidString).epub")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try await Task.detached(priority: .userInitiated) {
            try SampleEPUBBuilder.writeSampleEPUB(to: tempURL)
        }.value

        return try await importEPUB(from: tempURL)
    }

    func loadParsedBook(for record: BookRecord) async throws -> EPUBBook {
        let url = epubURL(for: record)
        return try await Task.detached(priority: .userInitiated) {
            try EPUBParser.parse(fileURL: url)
        }.value
    }

    func epubURL(for record: BookRecord) -> URL {
        booksDirectory.appendingPathComponent(record.epubFileName)
    }

    func coverImage(for record: BookRecord) -> UIImage? {
        if let cached = coverCache[record.id] {
            return cached
        }
        guard let fileName = record.coverFileName else { return nil }
        let url = coversDirectory.appendingPathComponent(fileName)
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        coverCache[record.id] = image
        return image
    }

    func record(for id: UUID) -> BookRecord? {
        books.first(where: { $0.id == id })
    }

    // MARK: - Progress, Bookmarks, Settings & Deletion

    func markOpened(bookID: UUID) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[index].lastOpenedAt = Date()
        persistLibrary()
    }

    func updatePosition(
        bookID: UUID,
        position: ReadingPosition,
        progressFraction: Double
    ) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[index].position = position
        books[index].progressFraction = min(1.0, max(0.0, progressFraction))
        books[index].lastOpenedAt = Date()
        persistLibrary()
    }

    @discardableResult
    func toggleBookmark(
        bookID: UUID,
        chapterIndex: Int,
        characterOffset: Int,
        pageRange: TextRange,
        chapterTitle: String,
        excerpt: String
    ) -> Bool {
        guard let idx = books.firstIndex(where: { $0.id == bookID }) else { return false }

        if let existing = books[idx].bookmarks.firstIndex(where: {
            $0.chapterIndex == chapterIndex && pageRange.contains($0.characterOffset)
        }) {
            books[idx].bookmarks.remove(at: existing)
            persistLibrary()
            return false
        }

        let cleanExcerpt = excerpt
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = String(cleanExcerpt.prefix(110))

        let bookmark = BookBookmark(
            chapterIndex: chapterIndex,
            characterOffset: characterOffset,
            chapterTitle: chapterTitle,
            excerpt: preview
        )
        books[idx].bookmarks.insert(bookmark, at: 0)
        persistLibrary()
        return true
    }

    func hasBookmark(bookID: UUID, chapterIndex: Int, pageRange: TextRange) -> Bool {
        guard let book = books.first(where: { $0.id == bookID }) else { return false }
        return book.bookmarks.contains {
            $0.chapterIndex == chapterIndex && pageRange.contains($0.characterOffset)
        }
    }

    func removeBookmark(bookID: UUID, bookmarkID: UUID) {
        guard let idx = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[idx].bookmarks.removeAll { $0.id == bookmarkID }
        persistLibrary()
    }

    func deleteBook(_ record: BookRecord) {
        books.removeAll { $0.id == record.id }
        coverCache[record.id] = nil
        try? FileManager.default.removeItem(at: epubURL(for: record))
        if let cover = record.coverFileName {
            try? FileManager.default.removeItem(at: coversDirectory.appendingPathComponent(cover))
        }
        persistLibrary()
    }

    func updateSettings(_ update: (inout ReaderSettings) -> Void) {
        var copy = settings
        update(&copy)
        settings = copy
        persistSettings()
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        if let data = try? Data(contentsOf: libraryIndexURL),
           let decoded = try? JSONDecoder().decode([BookRecord].self, from: data) {
            books = decoded
        }
        if let data = try? Data(contentsOf: settingsURL),
           let decoded = try? JSONDecoder().decode(ReaderSettings.self, from: data) {
            settings = decoded
        }
    }

    private func persistLibrary() {
        guard let data = try? JSONEncoder().encode(books) else { return }
        try? data.write(to: libraryIndexURL, options: .atomic)
    }

    private func persistSettings() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        try? data.write(to: settingsURL, options: .atomic)
    }
}

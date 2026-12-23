import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let epubDocument = UTType(filenameExtension: "epub") ?? .data
}

struct LibraryView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(AudiobookEngine.self) private var engine
    @Environment(\.colorScheme) private var colorScheme

    @Binding var activeBook: BookRecord?
    @Binding var importErrorMessage: String?

    @State private var isShowingImporter = false
    @State private var isImporting = false
    @State private var searchText = ""
    @State private var showStats = false
    @State private var showRenderStorage = false

    private var palette: ThemePalette {
        library.settings.theme.palette(for: colorScheme)
    }

    private var filteredBooks: [BookRecord] {
        let sorted = library.books.sorted {
            ($0.lastOpenedAt ?? $0.addedAt) > ($1.lastOpenedAt ?? $1.addedAt)
        }
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return sorted
        }
        return sorted.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.author.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                libraryBackdrop

                if library.books.isEmpty {
                    emptyLibraryView
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 28) {
                            if searchText.isEmpty, let recent = library.mostRecentBook {
                                continueReadingCard(for: recent)
                            }

                            VStack(alignment: .leading, spacing: 14) {
                                Text(searchText.isEmpty ? "Library" : "Results")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(palette.swiftUIPrimaryText)

                                LazyVGrid(
                                    columns: [
                                        GridItem(.adaptive(minimum: 152, maximum: 200), spacing: 18)
                                    ],
                                    spacing: 22
                                ) {
                                    ForEach(filteredBooks) { book in
                                        BookGridCard(
                                            book: book,
                                            cover: library.coverImage(for: book),
                                            palette: palette,
                                            onOpen: { open(book) },
                                            onDelete: { delete(book) }
                                        )
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                        .padding(.bottom, 36)
                    }
                }

                if isImporting {
                    importingOverlay
                }
            }
            .navigationTitle("Folio")
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Search books or authors"
            )
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            isShowingImporter = true
                        } label: {
                            Label("Import EPUB File…", systemImage: "doc.badge.plus")
                        }

                        Button {
                            loadSampleBook()
                        } label: {
                            Label("Load Sample Book", systemImage: "sparkles")
                        }

                        Button {
                            showRenderStorage = true
                        } label: {
                            Label("Rendered Audio Storage…", systemImage: "waveform.badge.minus")
                        }

                        Divider()

                        Menu("Theme") {
                            ForEach(ReadingTheme.allCases) { theme in
                                Button {
                                    library.updateSettings { $0.theme = theme }
                                } label: {
                                    if library.settings.theme == theme {
                                        Label(theme.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(theme.displayName)
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }

                    Button {
                        showStats = true
                    } label: {
                        Image(systemName: "chart.bar")
                    }
                    .accessibilityLabel("Folio Stats")

                    Button {
                        isShowingImporter = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Import EPUB")
                }
            }
            .fileImporter(
                isPresented: $isShowingImporter,
                allowedContentTypes: [.epubDocument],
                allowsMultipleSelection: true
            ) { result in
                handleImportResult(result)
            }
            .sheet(isPresented: $showStats) {
                StatsView(palette: palette, books: library.books)
                    .environment(engine)
            }
            .sheet(isPresented: $showRenderStorage) {
                NavigationStack {
                    RenderStorageView(palette: palette, books: library.books)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showRenderStorage = false }
                            }
                        }
                }
                .environment(engine)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .fullScreenCover(item: $activeBook) { book in
                ReaderView(bookRecord: book)
                    .environment(library)
                    .environment(engine)
            }
        }
    }

    // MARK: - Subviews

    private var libraryBackdrop: some View {
        ZStack {
            palette.swiftUIBackground.ignoresSafeArea()
            RadialGradient(
                colors: [
                    palette.swiftUIAccent.opacity(colorScheme == .dark ? 0.14 : 0.08),
                    .clear
                ],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 420
            )
            .ignoresSafeArea()
        }
    }

    private var emptyLibraryView: some View {
        VStack(spacing: 24) {
            Spacer()

            ZStack {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(.clear)
                    .frame(width: 96, height: 96)
                    .glassEffect(.regular, in: .rect(cornerRadius: 28))

                Image(systemName: "book.and.wrench")
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(palette.swiftUIAccent)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "waveform")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.swiftUIPrimaryText)
                            .offset(x: 8, y: 6)
                    }
            }

            VStack(spacing: 8) {
                Text("Read and Listen in Sync")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(palette.swiftUIPrimaryText)

                Text("Import any EPUB to turn it into an offline audiobook with live sentence and word highlighting.")
                    .font(.subheadline)
                    .foregroundStyle(palette.swiftUISecondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }

            GlassEffectContainer(spacing: 12) {
                VStack(spacing: 12) {
                    Button {
                        isShowingImporter = true
                    } label: {
                        Label("Import EPUB", systemImage: "plus.circle.fill")
                            .font(.headline)
                            .frame(maxWidth: 240)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.glassProminent)

                    Button {
                        loadSampleBook()
                    } label: {
                        Label("Try Sample Book", systemImage: "sparkles")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: 240)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.glass)
                }
            }

            Spacer()
        }
        .padding(24)
    }

    private func continueReadingCard(for book: BookRecord) -> some View {
        Button {
            open(book)
        } label: {
            HStack(spacing: 16) {
                BookCoverArtwork(
                    title: book.title,
                    author: book.author,
                    image: library.coverImage(for: book)
                )
                .frame(width: 78, height: 114)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.16), radius: 8, y: 4)

                VStack(alignment: .leading, spacing: 6) {
                    Text("CONTINUE READING")
                        .font(.caption2.weight(.semibold))
                        .tracking(0.9)
                        .foregroundStyle(palette.swiftUIAccent)

                    Text(book.title)
                        .font(.headline)
                        .foregroundStyle(palette.swiftUIPrimaryText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    Text(book.author)
                        .font(.subheadline)
                        .foregroundStyle(palette.swiftUISecondaryText)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    HStack(spacing: 10) {
                        ProgressView(value: book.progressFraction)
                            .tint(palette.swiftUIAccent)

                        Text("\(Int((book.progressFraction * 100).rounded()))%")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(palette.swiftUISecondaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "play.circle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(palette.swiftUIAccent)
            }
            .padding(16)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
        }
        .buttonStyle(.plain)
    }

    private var importingOverlay: some View {
        ZStack {
            Color.black.opacity(0.22).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Importing Book…")
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
        }
    }

    // MARK: - Actions

    private func open(_ book: BookRecord) {
        library.markOpened(bookID: book.id)
        activeBook = library.record(for: book.id) ?? book
    }

    private func delete(_ book: BookRecord) {
        engine.clearAudioCache(forBookID: book.id)
        withAnimation(.snappy) {
            library.deleteBook(book)
        }
    }

    private func loadSampleBook() {
        isImporting = true
        Task {
            defer { isImporting = false }
            do {
                let record = try await library.importSampleBook()
                activeBook = record
            } catch {
                importErrorMessage = error.localizedDescription
            }
        }
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            importErrorMessage = error.localizedDescription
        case .success(let urls):
            guard !urls.isEmpty else { return }
            isImporting = true
            Task {
                defer { isImporting = false }
                var lastImported: BookRecord?
                for url in urls {
                    do {
                        lastImported = try await library.importEPUB(from: url)
                    } catch {
                        importErrorMessage = error.localizedDescription
                    }
                }
                if urls.count == 1, let record = lastImported {
                    activeBook = record
                }
            }
        }
    }
}

// MARK: - Grid Book Card & Fallback Cover

private struct BookGridCard: View {
    let book: BookRecord
    let cover: UIImage?
    let palette: ThemePalette
    let onOpen: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    BookCoverArtwork(title: book.title, author: book.author, image: cover)
                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .shadow(color: .black.opacity(0.15), radius: 10, y: 5)

                    if book.progressFraction > 0.005 {
                        Text("\(Int((book.progressFraction * 100).rounded()))%")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .glassEffect(.regular, in: .capsule)
                            .padding(8)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(book.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.swiftUIPrimaryText)
                        .lineLimit(2)

                    Text(book.author)
                        .font(.caption)
                        .foregroundStyle(palette.swiftUISecondaryText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(action: onOpen) {
                Label("Open Book", systemImage: "book.open")
            }
            Button(role: .destructive, action: onDelete) {
                Label("Delete from Library", systemImage: "trash")
            }
        }
    }
}

struct BookCoverArtwork: View {
    let title: String
    let author: String
    let image: UIImage?

    private var gradientColors: [Color] {
        let hash = abs(title.hashValue)
        let palettes: [[Color]] = [
            [Color(red: 0.14, green: 0.22, blue: 0.30), Color(red: 0.24, green: 0.36, blue: 0.42)],
            [Color(red: 0.27, green: 0.18, blue: 0.16), Color(red: 0.44, green: 0.28, blue: 0.22)],
            [Color(red: 0.16, green: 0.25, blue: 0.20), Color(red: 0.26, green: 0.39, blue: 0.31)],
            [Color(red: 0.22, green: 0.19, blue: 0.31), Color(red: 0.35, green: 0.29, blue: 0.46)]
        ]
        return palettes[hash % palettes.count]
    }

    var body: some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                LinearGradient(
                    colors: gradientColors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                    .padding(10)

                VStack(spacing: 8) {
                    Spacer()
                    Text(title)
                        .font(.system(.subheadline, design: .serif, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.94))
                        .multilineTextAlignment(.center)
                        .lineLimit(4)

                    Text(author)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(2)
                    Spacer()
                }
                .padding(16)
            }
        }
    }
}

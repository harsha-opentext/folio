import SwiftUI

struct ReaderView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(AudiobookEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let bookRecord: BookRecord

    @State private var parsedBook: EPUBBook?
    @State private var pages: [BookPage] = []
    @State private var currentPageIndex: Int = 0
    @State private var viewportSize: CGSize = .zero

    @State private var isLoading = true
    @State private var loadError: String?
    @State private var showChrome = true

    @State private var activeSheet: ActiveSheet?
    @State private var bookmarkToastText: String?

    enum ActiveSheet: Identifiable {
        case contents
        case appearance
        case sleepTimer
        case renderProgress
        case stats

        var id: Int { hashValue }
    }

    private var palette: ThemePalette {
        library.settings.theme.palette(for: colorScheme)
    }

    private var currentPage: BookPage? {
        pages.indices.contains(currentPageIndex) ? pages[currentPageIndex] : nil
    }

    private var isCurrentPageBookmarked: Bool {
        guard let page = currentPage else { return false }
        return library.hasBookmark(
            bookID: bookRecord.id,
            chapterIndex: page.chapterIndex,
            pageRange: page.chapterCharacterRange
        )
    }

    private var paginationSignature: String {
        let s = library.settings
        return "\(Int(viewportSize.width))x\(Int(viewportSize.height))_\(s.fontFamily.rawValue)_\(s.fontSize)_\(s.lineSpacing)_\(s.horizontalMargin)"
    }

    var body: some View {
        ZStack {
            palette.swiftUIBackground
                .ignoresSafeArea()

            if isLoading {
                loadingState
            } else if let loadError {
                errorState(loadError)
            } else {
                readerCanvas
            }

            // Floating Liquid Glass Top Chrome
            VStack(spacing: 0) {
                if showChrome {
                    topGlassToolbar
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
            }
            .animation(.spring(response: 0.32, dampingFraction: 0.86), value: showChrome)

            // Floating Liquid Glass Bottom Audio Dock
            if !isLoading, loadError == nil, !pages.isEmpty {
                VStack {
                    Spacer()

                    if let toast = bookmarkToastText {
                        Text(toast)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.swiftUIPrimaryText)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .glassEffect(.regular, in: .capsule)
                            .transition(.scale.combined(with: .opacity))
                            .padding(.bottom, 8)
                    }

                    PlaybackControlBar(
                        isExpanded: showChrome || engine.isPlaying || engine.isBuffering,
                        pages: pages,
                        currentPageIndex: currentPageIndex,
                        palette: palette,
                        onOpenSleepTimer: { activeSheet = .sleepTimer },
                        onOpenRenderProgress: { activeSheet = .renderProgress },
                        onSetPlaybackRate: { rate in
                            engine.playbackRate = rate
                            library.updateSettings { $0.playbackRate = rate }
                        }
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                }
                .animation(.spring(response: 0.34, dampingFraction: 0.84), value: showChrome)
                .animation(.spring(response: 0.34, dampingFraction: 0.84), value: engine.isPlaying)
            }
        }
        .statusBarHidden(!showChrome)
        .task {
            await loadBook()
        }
        .onChange(of: paginationSignature) { _, _ in
            repaginatePreservingPosition()
        }
        .onChange(of: currentPageIndex) { _, newValue in
            persistCurrentPagePosition(newValue)
            engine.pageChangedByUser(to: newValue)
        }
        .onChange(of: library.settings.autoTurnPages) { _, enabled in
            engine.autoTurnPages = enabled
        }
        .onChange(of: library.settings.lookaheadPageCount) { _, count in
            engine.lookaheadPageCount = count
            engine.scheduleLookahead(from: currentPageIndex)
        }
        .onDisappear {
            persistCurrentPagePosition(currentPageIndex)
            engine.stop()
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .contents:
                if let parsedBook {
                    ContentsSheet(
                        bookID: bookRecord.id,
                        toc: parsedBook.toc,
                        currentChapterIndex: currentPage?.chapterIndex ?? 0,
                        onSelectChapter: { chapterIdx in
                            jumpTo(position: ReadingPosition(chapterIndex: chapterIdx, characterOffset: 0))
                        },
                        onSelectBookmark: { bookmark in
                            jumpTo(position: ReadingPosition(
                                chapterIndex: bookmark.chapterIndex,
                                characterOffset: bookmark.characterOffset
                            ))
                        }
                    )
                    .environment(library)
                }
            case .appearance:
                AppearanceSheet(
                    bookID: bookRecord.id,
                    onClearCache: {
                        engine.clearAudioCache(forBookID: bookRecord.id)
                    }
                )
                .environment(library)
            case .renderProgress:
                BookRenderProgressSheet(pages: pages, bookTitle: bookRecord.title, palette: palette)
                    .environment(engine)
            case .stats:
                StatsView(palette: palette, books: library.books)
                    .environment(engine)
            case .sleepTimer:
                SleepTimerSheet(
                    currentOption: engine.sleepTimerOption,
                    remainingSeconds: engine.sleepTimerRemainingSeconds,
                    onSelect: { option in
                        engine.setSleepTimer(option)
                    }
                )
            }
        }
    }

    // MARK: - Reader Canvas

    private var readerCanvas: some View {
        VStack(spacing: 0) {
            // Reserve the floating toolbar's zone permanently so the chapter
            // title / first line never renders underneath the glass toolbar.
            // Constant (not chrome-dependent) so toggling chrome doesn't
            // change the measured page height and trigger repagination.
            Color.clear.frame(height: 56)

            // Subtle top running header
            HStack {
                Text(currentPage?.chapterTitle ?? bookRecord.title)
                    .font(.caption)
                    .foregroundStyle(palette.swiftUISecondaryText)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, CGFloat(library.settings.horizontalMargin))
            .padding(.top, 10)
            .padding(.bottom, 6)
            .opacity(showChrome ? 0 : 0.78)
            .animation(.easeInOut(duration: 0.2), value: showChrome)

            // Measured Paginated Reading Area
            GeometryReader { geo in
                let horizontalPad = CGFloat(library.settings.horizontalMargin)
                let contentWidth = max(120, geo.size.width - (horizontalPad * 2))
                let contentHeight = max(160, geo.size.height - 8)
                let measuredSize = CGSize(width: contentWidth, height: contentHeight)

                Group {
                    if pages.isEmpty {
                        Color.clear
                    } else {
                        TabView(selection: $currentPageIndex) {
                            ForEach(pages) { page in
                                HighlightedPageView(
                                    page: page,
                                    settings: library.settings,
                                    palette: palette,
                                    activeSentenceRange: engine.activePageKey == page.id ? engine.activeSentenceRange : nil,
                                    activeWordRange: engine.activePageKey == page.id ? engine.activeWordRange : nil,
                                    onTapPreviousPage: { turnPage(by: -1) },
                                    onTapNextPage: { turnPage(by: 1) },
                                    onTapToggleChrome: {
                                        withAnimation { showChrome.toggle() }
                                    },
                                    onSelectSentence: { sentenceIndex in
                                        engine.jumpToSentence(sentenceIndex, onPageIndex: page.globalPageIndex)
                                    }
                                )
                                // Pin to the exact paginated size; otherwise the
                                // UITextView's intrinsic (unwrapped) width wins
                                // and text clips off both screen edges.
                                .frame(width: contentWidth, height: contentHeight)
                                .padding(.horizontal, horizontalPad)
                                .padding(.vertical, 4)
                                .tag(page.globalPageIndex)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                    }
                }
                .onAppear {
                    if viewportSize != measuredSize {
                        viewportSize = measuredSize
                    }
                }
                .onChange(of: measuredSize) { _, newSize in
                    if abs(newSize.width - viewportSize.width) > 2 || abs(newSize.height - viewportSize.height) > 2 {
                        viewportSize = newSize
                    }
                }
            }

            // Quiet Footer Progress Line
            HStack {
                if !pages.isEmpty {
                    let pct = Int((Double(currentPageIndex + 1) / Double(max(1, pages.count)) * 100).rounded())
                    Text("Page \(currentPageIndex + 1) of \(pages.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.swiftUISecondaryText)
                    Spacer()
                    Text("\(pct)%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.swiftUISecondaryText)
                }
            }
            .padding(.horizontal, CGFloat(library.settings.horizontalMargin))
            .padding(.top, 4)
            .padding(.bottom, (showChrome || engine.isPlaying || engine.isBuffering) ? 132 : 76)
            .animation(.easeInOut(duration: 0.25), value: showChrome)
            .animation(.easeInOut(duration: 0.25), value: engine.isPlaying)
        }
    }

    // MARK: - Liquid Glass Top Toolbar

    private var topGlassToolbar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.body.weight(.semibold))
                        .frame(width: 38, height: 38)
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Back to Library")

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    Button {
                        activeSheet = .contents
                    } label: {
                        Image(systemName: "list.bullet")
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("Table of Contents")

                    Button {
                        toggleCurrentBookmark()
                    } label: {
                        Image(systemName: isCurrentPageBookmarked ? "bookmark.fill" : "bookmark")
                            .foregroundStyle(isCurrentPageBookmarked ? palette.swiftUIAccent : .primary)
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("Toggle Bookmark")

                    Button {
                        activeSheet = .renderProgress
                    } label: {
                        Image(systemName: engine.bookRenderState == .running ? "waveform.circle.fill" : "waveform.circle")
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("Book Audio Rendering")

                    Button {
                        activeSheet = .stats
                    } label: {
                        Image(systemName: "chart.bar")
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("Folio Stats")

                    Button {
                        activeSheet = .appearance
                    } label: {
                        Text("Aa")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("Reading Appearance")

                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .glassEffect(.regular, in: .capsule)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
    }

    private var loadingState: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
            Text("Preparing Pages…")
                .font(.subheadline)
                .foregroundStyle(palette.swiftUISecondaryText)
        }
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(message)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(palette.swiftUISecondaryText)
                .padding(.horizontal, 32)
            Button("Return to Library") {
                dismiss()
            }
            .buttonStyle(.glassProminent)
        }
    }

    // MARK: - Book Loading & Pagination Logic

    private func loadBook() async {
        isLoading = true
        loadError = nil
        do {
            let loaded = try await library.loadParsedBook(for: bookRecord)
            parsedBook = loaded
            isLoading = false
            repaginatePreservingPosition(initialRecord: library.record(for: bookRecord.id) ?? bookRecord)

            engine.onRequestPageChange = { [self] nextIndex in
                withAnimation(.easeInOut(duration: 0.28)) {
                    currentPageIndex = nextIndex
                }
            }
        } catch {
            loadError = error.localizedDescription
            isLoading = false
        }
    }

    private func repaginatePreservingPosition(initialRecord: BookRecord? = nil) {
        guard let parsedBook, viewportSize.width > 80, viewportSize.height > 100 else { return }

        let anchorPosition: ReadingPosition
        if let initialRecord {
            anchorPosition = initialRecord.position
        } else if let page = currentPage {
            anchorPosition = ReadingPosition(
                chapterIndex: page.chapterIndex,
                characterOffset: page.chapterCharacterRange.location
            )
        } else {
            anchorPosition = bookRecord.position
        }

        let newPages = BookPaginator.paginate(
            bookID: bookRecord.id,
            book: parsedBook,
            pageSize: viewportSize,
            settings: library.settings
        )
        guard !newPages.isEmpty else { return }

        let targetIndex = BookPaginator.globalPageIndex(for: anchorPosition, in: newPages)
        let isFirstLoad = pages.isEmpty
        pages = newPages
        currentPageIndex = targetIndex

        if isFirstLoad {
            engine.configureBook(
                title: parsedBook.title,
                author: parsedBook.author,
                language: parsedBook.language,
                coverImage: library.coverImage(for: bookRecord),
                pages: newPages,
                currentPageIndex: targetIndex,
                settings: library.settings
            )
        } else {
            engine.updatePages(newPages, currentPageIndex: targetIndex)
        }

        persistCurrentPagePosition(targetIndex)
    }

    private func turnPage(by delta: Int) {
        let target = currentPageIndex + delta
        guard pages.indices.contains(target) else { return }
        withAnimation(.easeInOut(duration: 0.24)) {
            currentPageIndex = target
        }
    }

    private func jumpTo(position: ReadingPosition) {
        guard !pages.isEmpty else { return }
        let target = BookPaginator.globalPageIndex(for: position, in: pages)
        withAnimation(.easeInOut(duration: 0.24)) {
            currentPageIndex = target
        }
    }

    private func persistCurrentPagePosition(_ pageIndex: Int) {
        guard pages.indices.contains(pageIndex) else { return }
        let page = pages[pageIndex]
        let fraction = pages.count > 1
            ? Double(pageIndex) / Double(pages.count - 1)
            : 1.0
        library.updatePosition(
            bookID: bookRecord.id,
            position: ReadingPosition(
                chapterIndex: page.chapterIndex,
                characterOffset: page.chapterCharacterRange.location
            ),
            progressFraction: fraction
        )
    }

    private func toggleCurrentBookmark() {
        guard let page = currentPage else { return }
        let added = library.toggleBookmark(
            bookID: bookRecord.id,
            chapterIndex: page.chapterIndex,
            characterOffset: page.chapterCharacterRange.location,
            pageRange: page.chapterCharacterRange,
            chapterTitle: page.chapterTitle,
            excerpt: page.text
        )
        withAnimation {
            bookmarkToastText = added ? "Bookmark Added" : "Bookmark Removed"
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation {
                bookmarkToastText = nil
            }
        }
    }
}

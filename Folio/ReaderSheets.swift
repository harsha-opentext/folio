import SwiftUI

// MARK: - 1. Table of Contents & Bookmarks Sheet

struct ContentsSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss

    let bookID: UUID
    let toc: [TOCEntry]
    let currentChapterIndex: Int
    let onSelectChapter: (Int) -> Void
    let onSelectBookmark: (BookBookmark) -> Void

    @State private var selectedTab = 0

    private var bookmarks: [BookBookmark] {
        library.record(for: bookID)?.bookmarks ?? []
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Section", selection: $selectedTab) {
                    Text("Chapters").tag(0)
                    Text("Bookmarks (\(bookmarks.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if selectedTab == 0 {
                    List(toc) { entry in
                        Button {
                            onSelectChapter(entry.chapterIndex)
                            dismiss()
                        } label: {
                            HStack {
                                Text(entry.title)
                                    .font(entry.chapterIndex == currentChapterIndex ? .body.weight(.semibold) : .body)
                                    .foregroundStyle(.primary)
                                    .padding(.leading, CGFloat(min(entry.depth, 3) * 14))
                                Spacer()
                                if entry.chapterIndex == currentChapterIndex {
                                    Image(systemName: "book.pages.fill")
                                        .font(.caption)
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                } else if bookmarks.isEmpty {
                    ContentUnavailableView(
                        "No Bookmarks Yet",
                        systemImage: "bookmark",
                        description: Text("Tap the bookmark icon in the reader toolbar to save any page.")
                    )
                } else {
                    List {
                        ForEach(bookmarks) { bookmark in
                            Button {
                                onSelectBookmark(bookmark)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(bookmark.chapterTitle)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(bookmark.excerpt)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                library.removeBookmark(bookID: bookID, bookmarkID: bookmarks[index].id)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - 2. Appearance, Typography & Audio Sync Preferences Sheet

struct AppearanceSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss

    let bookID: UUID
    let onClearCache: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Reading Theme") {
                    HStack(spacing: 10) {
                        ForEach(ReadingTheme.allCases) { theme in
                            ThemeSwatchButton(
                                theme: theme,
                                isSelected: library.settings.theme == theme
                            ) {
                                library.updateSettings { $0.theme = theme }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Typography") {
                    Picker("Typeface", selection: Binding(
                        get: { library.settings.fontFamily },
                        set: { value in library.updateSettings { $0.fontFamily = value } }
                    )) {
                        ForEach(ReadingFontFamily.allCases) { font in
                            Text(font.displayName).tag(font)
                        }
                    }

                    HStack {
                        Text("Font Size")
                        Spacer()
                        Text("\(Int(library.settings.fontSize)) pt")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Stepper(
                            "",
                            value: Binding(
                                get: { library.settings.fontSize },
                                set: { val in library.updateSettings { $0.fontSize = val } }
                            ),
                            in: 14...28,
                            step: 1
                        )
                        .labelsHidden()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Line Spacing")
                            Spacer()
                            Text(String(format: "%.1f", library.settings.lineSpacing))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: Binding(
                                get: { library.settings.lineSpacing },
                                set: { val in library.updateSettings { $0.lineSpacing = val } }
                            ),
                            in: 2...16,
                            step: 0.5
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Page Margins")
                            Spacer()
                            Text("\(Int(library.settings.horizontalMargin)) pt")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: Binding(
                                get: { library.settings.horizontalMargin },
                                set: { val in library.updateSettings { $0.horizontalMargin = val } }
                            ),
                            in: 14...42,
                            step: 2
                        )
                    }
                }

                Section("Audiobook Sync") {
                    Picker("Highlight", selection: Binding(
                        get: { library.settings.highlightGranularity },
                        set: { val in library.updateSettings { $0.highlightGranularity = val } }
                    )) {
                        ForEach(HighlightGranularity.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    Toggle("Auto-Turn Pages", isOn: Binding(
                        get: { library.settings.autoTurnPages },
                        set: { val in library.updateSettings { $0.autoTurnPages = val } }
                    ))

                    Stepper(
                        "Pre-Cache Ahead: \(library.settings.lookaheadPageCount) \(library.settings.lookaheadPageCount == 1 ? "page" : "pages")",
                        value: Binding(
                            get: { library.settings.lookaheadPageCount },
                            set: { val in library.updateSettings { $0.lookaheadPageCount = val } }
                        ),
                        in: 1...3
                    )

                    Button(role: .destructive) {
                        onClearCache()
                    } label: {
                        Label("Clear Cached Page Audio", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct ThemeSwatchButton: View {
    let theme: ReadingTheme
    let isSelected: Bool
    let action: () -> Void

    private var fillColor: Color {
        switch theme {
        case .auto: Color(.systemBackground)
        case .paper: ThemePalette.paper.swiftUIBackground
        case .sepia: ThemePalette.sepia.swiftUIBackground
        case .midnight: ThemePalette.midnight.swiftUIBackground
        }
    }

    private var textColor: Color {
        switch theme {
        case .auto: .primary
        case .paper: ThemePalette.paper.swiftUIPrimaryText
        case .sepia: ThemePalette.sepia.swiftUIPrimaryText
        case .midnight: ThemePalette.midnight.swiftUIPrimaryText
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(fillColor)
                    .frame(height: 44)
                    .overlay {
                        Text("Aa")
                            .font(.headline.weight(.medium))
                            .foregroundStyle(textColor)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.accentColor : Color.secondary.opacity(0.28),
                                lineWidth: isSelected ? 2.5 : 1
                            )
                    }

                Text(theme.displayName)
                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 3. Sleep Timer Sheet

struct SleepTimerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let currentOption: SleepTimerOption
    let remainingSeconds: Int?
    let onSelect: (SleepTimerOption) -> Void

    var body: some View {
        NavigationStack {
            List {
                if let remainingSeconds, currentOption != .off {
                    Section {
                        HStack {
                            Label("Time Remaining", systemImage: "moon.zzz.fill")
                            Spacer()
                            Text(formatTime(remainingSeconds))
                                .font(.headline.monospacedDigit())
                        }
                    }
                }

                Section("Stop Playback Automatically") {
                    ForEach(SleepTimerOption.presets) { option in
                        Button {
                            onSelect(option)
                            dismiss()
                        } label: {
                            HStack {
                                Text(option.label)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if option == currentOption {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                        .font(.subheadline.weight(.semibold))
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Sleep Timer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    private func formatTime(_ totalSeconds: Int) -> String {
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

// MARK: - Whole-Book Audio Rendering Progress

struct BookRenderProgressSheet: View {
    @Environment(AudiobookEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss

    let pages: [BookPage]
    let bookTitle: String
    let palette: ThemePalette

    @State private var renderBytes: UInt64 = 0
    @State private var confirmRemoveRenders = false
    @State private var freedMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("\(Int(engine.bookRenderFraction * 100))%")
                                .font(.largeTitle.weight(.bold).monospacedDigit())
                            Spacer()
                            Text("\(engine.renderedPageCount) of \(pages.count) pages")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(palette.swiftUISecondaryText)
                        }
                        ProgressView(value: engine.bookRenderFraction)
                            .tint(palette.swiftUIAccent)
                        Text(statusLine)
                            .font(.caption)
                            .foregroundStyle(palette.swiftUISecondaryText)
                        if let idx = engine.renderingPageIndex,
                           pages.indices.contains(idx),
                           let progress = engine.synthesisProgress[pages[idx].id] {
                            VStack(spacing: 4) {
                                ProgressView(value: progress.fraction)
                                    .tint(palette.swiftUIAccent)
                                HStack {
                                    Text("Page \(idx + 1) — sentence \(progress.done) of \(progress.total)")
                                    Spacer()
                                    Text("\(Int(progress.fraction * 100))%").monospacedDigit()
                                }
                                .font(.caption2)
                                .foregroundStyle(palette.swiftUISecondaryText)
                            }
                        }
                        controls
                    }
                    .padding(.vertical, 6)
                } header: {
                    Text(bookTitle)
                } footer: {
                    Text("Rendering continues while you read or listen, and resumes from where it left off if paused or the app is closed. iOS may pause it in the background and resume it later on its own schedule; keeping audio playing keeps it running. Rendered audio uses roughly 3–5 MB per page.")
                }

                Section {
                    Button(role: .destructive) {
                        confirmRemoveRenders = true
                    } label: {
                        Label("Remove Renders (\(ByteCountFormatter.string(fromByteCount: Int64(renderBytes), countStyle: .file)))",
                              systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .disabled(renderBytes == 0 && engine.renderedPageCount == 0)
                    if let freedMessage {
                        Text(freedMessage)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                } footer: {
                    Text("Deletes this book's rendered narration audio and frees the space above. The book and your reading position stay; pages re-render when you press play.")
                }

                Section("Chapters") {
                    ForEach(engine.chapterRenderProgress) { chapter in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(chapter.title)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(chapter.donePages)/\(chapter.totalPages)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(palette.swiftUISecondaryText)
                            }
                            ProgressView(value: chapter.fraction)
                                .tint(palette.swiftUIAccent)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("Book Audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                engine.refreshRenderProgress()
                await refreshRenderBytes()
            }
            .confirmationDialog(
                "Remove renders for “\(bookTitle)”?",
                isPresented: $confirmRemoveRenders,
                titleVisibility: .visible
            ) {
                Button("Remove Renders", role: .destructive) {
                    Task {
                        guard let bookID = pages.first?.id.bookID else { return }
                        let freed = await engine.removeRenders(forBookID: bookID)
                        freedMessage = "Freed \(ByteCountFormatter.string(fromByteCount: Int64(freed), countStyle: .file))."
                        await refreshRenderBytes()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Rendering will stop and rendered narration for this book will be deleted. The book and your reading position stay.")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func refreshRenderBytes() async {
        guard let bookID = pages.first?.id.bookID else { return }
        renderBytes = await engine.renderStorageByBook()[bookID]?.bytes ?? 0
    }

    private var statusLine: String {
        switch engine.bookRenderState {
        case .idle: "Not started. Render the whole book ahead of time, or just press play and pages render as you listen."
        case .running:
            if let idx = engine.renderingPageIndex {
                "Rendering page \(idx + 1) of \(pages.count)…"
            } else { "Rendering…" }
        case .paused: "Paused — progress is saved, resume any time."
        case .completed: "Whole book rendered. Every page plays instantly."
        case .cancelled: "Cancelled — already-rendered pages are kept."
        case .failed(let message): "Stopped: \(message)"
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 10) {
            switch engine.bookRenderState {
            case .running:
                Button {
                    engine.pauseWholeBookRender()
                } label: {
                    Label("Pause", systemImage: "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                Button(role: .destructive) {
                    engine.cancelWholeBookRender()
                } label: {
                    Label("Cancel", systemImage: "xmark")
                }
                .buttonStyle(.glass)
            case .paused, .cancelled, .failed:
                Button {
                    engine.startWholeBookRender()
                } label: {
                    Label("Resume Rendering", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            case .idle:
                Button {
                    engine.startWholeBookRender()
                } label: {
                    Label("Render Whole Book", systemImage: "waveform")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            case .completed:
                Label("Complete", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity)
            }
        }
        .tint(palette.swiftUIAccent)
    }
}

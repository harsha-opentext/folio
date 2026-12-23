import AVFoundation
import BackgroundTasks
import Foundation
import MediaPlayer
import Observation
import UIKit

@MainActor
@Observable
final class AudiobookEngine {
    static let shared = AudiobookEngine()
    static let backgroundRenderTaskIdentifier = "com.harsha.folio.render-book"

    enum BookRenderState: Equatable {
        case idle, running, paused, completed, cancelled
        case failed(String)
    }
    struct ChapterRenderProgress: Identifiable {
        let chapterIndex: Int
        let title: String
        let donePages: Int
        let totalPages: Int
        var id: Int { chapterIndex }
        var fraction: Double { totalPages == 0 ? 1 : Double(donePages) / Double(totalPages) }
    }
    // MARK: - Observable Playback & Sync State

    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var errorMessage: String?

    private(set) var activePageKey: PageKey?
    private(set) var activeSentenceRange: TextRange?
    private(set) var activeWordRange: TextRange?
    private(set) var activeSentenceIndex: Int?

    private(set) var pageProgress: Double = 0
    private(set) var currentFrame: Int64 = 0
    private(set) var totalFrames: Int64 = 0

    private(set) var cacheStatuses: [PageKey: PageCacheStatus] = [:]
    /// Per-page synthesis progress 0...1 with sentence counts, for pages
    /// currently rendering (lookahead, playback, or whole-book job).
    private(set) var synthesisProgress: [PageKey: (fraction: Double, done: Int, total: Int)] = [:]
    private(set) var bookRenderState: BookRenderState = .idle
    private(set) var renderingPageIndex: Int?
    private(set) var sleepTimerOption: SleepTimerOption = .off
    private(set) var sleepTimerRemainingSeconds: Int?

    var playbackRate: Float = 1.0 {
        didSet {
            let clamped = min(max(playbackRate, 0.5), 2.5)
            if clamped != playbackRate { playbackRate = clamped }
            timePitchNode.rate = clamped
            updateNowPlayingPlaybackInfo()
        }
    }

    var autoTurnPages: Bool = true
    var lookaheadPageCount: Int = 3
    /// Kokoro af_heart is the only narrator voice, on phone or Mac.
    let activeVoiceIdentifier = PageAudioCache.phoneVoiceIdentifier
    let macClient = MacRenderClient.shared
    /// Per-book render source choice, persisted across launches.
    private(set) var renderSource: RenderSource = .phone

    func setRenderSource(_ source: RenderSource) {
        renderSource = source
        if let bookID = pages.first?.id.bookID {
            UserDefaults.standard.set(source.rawValue, forKey: "folio.renderSource.\(bookID.uuidString)")
        }
        if source == .mac { macClient.startDiscovery() }
        refreshRenderProgress()
        scheduleLookahead(from: currentPageIndex)
    }

    private func loadRenderSource(forBookID bookID: UUID?) {
        guard let bookID,
              let raw = UserDefaults.standard.string(forKey: "folio.renderSource.\(bookID.uuidString)"),
              let source = RenderSource(rawValue: raw) else {
            renderSource = .phone
            return
        }
        renderSource = source
        if source == .mac { macClient.startDiscovery() }
    }

    /// Voice namespace new renders should go to for the chosen source.
    /// Mac chosen but unavailable falls back to phone for live playback
    /// continuity; whole-book rendering reports the error instead.
    private var effectiveRenderVoiceID: String {
        if renderSource == .mac, macClient.isAvailable {
            return PageAudioCache.macVoiceIdentifier
        }
        return PageAudioCache.phoneVoiceIdentifier
    }

    private func macRendererClosure() -> PageAudioCache.MacPageRenderer? {
        guard renderSource == .mac, macClient.isAvailable else { return nil }
        let client = macClient
        let title = bookTitle
        return { page, onProgress in
            try await client.renderPage(page: page, bookTitle: title, onProgress: onProgress)
        }
    }

    /// Playback prefers Mac-rendered audio when present, then phone.
    private func preferredArtifact(for page: BookPage) async -> PageAudioArtifact? {
        if let mac = await audioCache.cachedArtifactIfAvailable(
            for: page, voiceIdentifier: PageAudioCache.macVoiceIdentifier) {
            return mac
        }
        return await audioCache.cachedArtifactIfAvailable(
            for: page, voiceIdentifier: PageAudioCache.phoneVoiceIdentifier)
    }

    /// Called when the current page finishes playing and auto-turn advances to the next page.
    var onRequestPageChange: ((Int) -> Void)?

    // MARK: - Audio Graph & Cache

    let audioCache = PageAudioCache()

    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitchNode = AVAudioUnitTimePitch()
    private var connectedFormat: AVAudioFormat?

    // Active playback artifacts
    private var currentArtifact: PageAudioArtifact?
    private var currentAudioFile: AVAudioFile?
    private var scheduledStartFrame: Int64 = 0
    private var playbackToken = UUID()
    private var isEngineConfigured = false

    // Book & page context
    private var bookTitle = ""
    private var bookAuthor = ""
    private var bookLanguage = "en-US"
    private var bookCoverImage: UIImage?
    private var pages: [BookPage] = []
    private var currentPageIndex: Int = 0

    // Background loops
    private var syncTask: Task<Void, Never>?
    private var sleepTimerTask: Task<Void, Never>?
    private var loadAndPlayTask: Task<Void, Never>?
    private var bookRenderTask: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var renderBookID: UUID?

    init() {
        setupAudioGraph()
        setupRemoteCommandCenter()
        observeAudioSessionNotifications()
    }

    // MARK: - Context Configuration

    func configureBook(
        title: String,
        author: String,
        language: String,
        coverImage: UIImage?,
        pages: [BookPage],
        currentPageIndex: Int,
        settings: ReaderSettings
    ) {
        self.bookTitle = title
        self.bookAuthor = author
        self.bookLanguage = language
        self.bookCoverImage = coverImage
        self.pages = pages
        self.currentPageIndex = max(0, min(currentPageIndex, max(0, pages.count - 1)))
        self.playbackRate = settings.playbackRate
        self.autoTurnPages = settings.autoTurnPages
        self.lookaheadPageCount = settings.lookaheadPageCount
        let newBookID = pages.first?.id.bookID
        if newBookID != renderBookID {
            bookRenderTask?.cancel()
            bookRenderTask = nil
            bookRenderState = .idle
            renderingPageIndex = nil
            synthesisProgress.removeAll()
            cacheStatuses.removeAll()
            renderBookID = newBookID
            loadRenderSource(forBookID: newBookID)
        }
        macClient.startDiscovery()
        scheduleLookahead(from: self.currentPageIndex)
        refreshRenderProgress()
    }

    func updatePages(_ newPages: [BookPage], currentPageIndex: Int) {
        let wasPlaying = isPlaying
        if wasPlaying {
            stopCurrentAudio(clearHighlights: true)
        }
        self.pages = newPages
        self.currentPageIndex = max(0, min(currentPageIndex, max(0, newPages.count - 1)))
        scheduleLookahead(from: self.currentPageIndex)
    }

    func pageChangedByUser(to newPageIndex: Int) {
        guard !pages.isEmpty else { return }
        let clamped = max(0, min(newPageIndex, pages.count - 1))
        let changed = clamped != currentPageIndex
        currentPageIndex = clamped

        scheduleLookahead(from: clamped)

        guard changed else { return }
        if isPlaying || isBuffering {
            play(pageIndex: clamped, fromSentenceIndex: 0)
        } else {
            resetPagePlaybackState()
        }
    }

    // MARK: - Playback Controls

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else if isBuffering {
            pause()
        } else {
            resumeOrStart()
        }
    }

    func resumeOrStart() {
        guard pages.indices.contains(currentPageIndex) else { return }
        let page = pages[currentPageIndex]

        // Resume paused node seamlessly if still on the exact same page & artifact
        if let artifact = currentArtifact,
           artifact.pageKey == page.id,
           currentAudioFile != nil,
           currentFrame < totalFrames {
            do {
                try activateAudioSession()
                if !audioEngine.isRunning {
                    audioEngine.prepare()
                    try audioEngine.start()
                }
                audioEngine.mainMixerNode.outputVolume = 1.0
                playerNode.play()
                isPlaying = true
                errorMessage = nil
                startSyncLoop()
                updateNowPlayingInfo(for: page)
                return
            } catch {
                // Fall through to full re-schedule
            }
        }

        play(pageIndex: currentPageIndex, fromSentenceIndex: activeSentenceIndex ?? 0)
    }

    func pause() {
        loadAndPlayTask?.cancel()
        loadAndPlayTask = nil
        isBuffering = false

        if isPlaying {
            playerNode.pause()
            isPlaying = false
        }
        stopSyncLoop()
        updateNowPlayingPlaybackInfo()
    }

    func stop() {
        loadAndPlayTask?.cancel()
        loadAndPlayTask = nil
        stopCurrentAudio(clearHighlights: true)
        cancelSleepTimer()
        Task { await audioCache.cancelLookahead() }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func play(pageIndex: Int, fromSentenceIndex sentenceIndex: Int = 0) {
        guard pages.indices.contains(pageIndex) else { return }
        currentPageIndex = pageIndex
        let page = pages[pageIndex]
        let voiceID = effectiveRenderVoiceID
        let renderer = macRendererClosure()
        let language = bookLanguage

        loadAndPlayTask?.cancel()
        stopCurrentAudio(clearHighlights: false)
        isBuffering = true
        errorMessage = nil
        activePageKey = page.id
        scheduleLookahead(from: pageIndex)

        loadAndPlayTask = Task { [weak self] in
            guard let self else { return }
            do {
                self.cacheStatuses[page.id] = .synthesizing
                let artifact: PageAudioArtifact
                if let preferred = await self.preferredArtifact(for: page) {
                    artifact = preferred
                } else {
                    artifact = try await self.audioCache.artifact(
                        for: page,
                        voiceIdentifier: voiceID,
                        language: language,
                        priority: .userInitiated,
                        macRenderer: renderer,
                        onProgress: self.progressHandler()
                    )
                }
                try Task.checkCancellation()

                self.cacheStatuses[page.id] = .ready
                let fileURL = await self.audioCache.audioFileURL(for: artifact)
                try self.startPlaying(
                    page: page,
                    artifact: artifact,
                    audioURL: fileURL,
                    sentenceIndex: sentenceIndex
                )
            } catch is CancellationError {
                self.isBuffering = false
            } catch {
                self.isBuffering = false
                self.isPlaying = false
                self.cacheStatuses[page.id] = .failed(Self.friendlyErrorMessage(error))
                self.errorMessage = Self.friendlyErrorMessage(error)
            }
        }
    }

    func jumpToSentence(_ sentenceIndex: Int, onPageIndex pageIndex: Int) {
        guard pages.indices.contains(pageIndex) else { return }
        let page = pages[pageIndex]

        if pageIndex == currentPageIndex,
           let artifact = currentArtifact,
           artifact.pageKey == page.id,
           let file = currentAudioFile,
           artifact.sentences.indices.contains(sentenceIndex) {
            let startFrame = artifact.sentences[sentenceIndex].startFrame
            do {
                try scheduleAndPlay(
                    file: file,
                    artifact: artifact,
                    page: page,
                    fromFrame: startFrame
                )
                return
            } catch {
                // Fall back to full play
            }
        }

        play(pageIndex: pageIndex, fromSentenceIndex: sentenceIndex)
    }

    func skipToNextSentence() {
        guard pages.indices.contains(currentPageIndex) else { return }
        let page = pages[currentPageIndex]
        let currentIdx = activeSentenceIndex ?? -1
        let nextIdx = currentIdx + 1

        if page.sentences.indices.contains(nextIdx) {
            jumpToSentence(nextIdx, onPageIndex: currentPageIndex)
        } else if currentPageIndex + 1 < pages.count {
            let nextPage = currentPageIndex + 1
            onRequestPageChange?(nextPage)
            play(pageIndex: nextPage, fromSentenceIndex: 0)
        }
    }

    func skipToPreviousSentence() {
        guard pages.indices.contains(currentPageIndex) else { return }
        let currentIdx = activeSentenceIndex ?? 0

        if currentIdx > 0 {
            jumpToSentence(currentIdx - 1, onPageIndex: currentPageIndex)
        } else if currentPageIndex > 0 {
            let prevPage = currentPageIndex - 1
            let lastSentence = max(0, pages[prevPage].sentences.count - 1)
            onRequestPageChange?(prevPage)
            play(pageIndex: prevPage, fromSentenceIndex: lastSentence)
        } else {
            jumpToSentence(0, onPageIndex: currentPageIndex)
        }
    }

    func seekToProgress(_ fraction: Double) {
        guard pages.indices.contains(currentPageIndex),
              let artifact = currentArtifact,
              let file = currentAudioFile,
              artifact.totalFrames > 0 else { return }

        let clamped = max(0, min(0.995, fraction))
        let targetFrame = Int64(Double(artifact.totalFrames) * clamped)
        let page = pages[currentPageIndex]

        let wasPlaying = isPlaying
        do {
            try scheduleAndPlay(
                file: file,
                artifact: artifact,
                page: page,
                fromFrame: targetFrame,
                autoResume: wasPlaying
            )
        } catch {
            errorMessage = Self.friendlyErrorMessage(error)
        }
    }

    // MARK: - Sleep Timer

    func setSleepTimer(_ option: SleepTimerOption) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerOption = option

        switch option {
        case .off, .endOfPage, .endOfChapter:
            sleepTimerRemainingSeconds = nil
        case .minutes(let minutes):
            sleepTimerRemainingSeconds = minutes * 60
            sleepTimerTask = Task { [weak self] in
                while let self, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    guard let remaining = self.sleepTimerRemainingSeconds else { return }
                    if remaining <= 1 {
                        self.sleepTimerRemainingSeconds = 0
                        await self.fadeOutAndPauseForSleepTimer()
                        return
                    } else {
                        self.sleepTimerRemainingSeconds = remaining - 1
                    }
                }
            }
        }
    }

    func cancelSleepTimer() {
        setSleepTimer(.off)
    }

    // MARK: - Lookahead Cache Status & Control

    func scheduleLookahead(from pageIndex: Int) {
        guard !pages.isEmpty else { return }
        let snapshot = pages
        let voiceID = effectiveRenderVoiceID
        let renderer = macRendererClosure()
        let language = bookLanguage
        let lookahead = lookaheadPageCount

        Task {
            await audioCache.scheduleLookahead(
                pages: snapshot,
                from: pageIndex,
                lookaheadCount: lookahead,
                voiceIdentifier: voiceID,
                language: language,
                macRenderer: renderer
            ) { [weak self] key, status in
                Task { @MainActor [weak self] in
                    self?.cacheStatuses[key] = status
                }
            } onProgress: { [weak self] key, fraction, done, total in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if fraction >= 1.0 {
                        self.synthesisProgress[key] = nil
                    } else {
                        self.synthesisProgress[key] = (fraction, done, total)
                    }
                }
            }
        }
    }

    func clearAudioCache(forBookID bookID: UUID? = nil) {
        stopCurrentAudio(clearHighlights: true)
        cacheStatuses.removeAll()
        Task {
            await audioCache.clearCache(forBookID: bookID)
            scheduleLookahead(from: currentPageIndex)
        }
    }

    // MARK: - Remove Renders / Storage Management

    /// Per-book rendered pages + cache bytes, for the storage page.
    func renderStorageByBook() async -> [UUID: PageAudioCache.RenderStorage] {
        await audioCache.renderStorageByBook()
    }

    /// Remove one book's rendered audio. Stops whole-book rendering and
    /// lookahead first if they target this book, resets its progress to
    /// 0%, and does NOT re-schedule lookahead (that would immediately
    /// re-render). Book, EPUB, and reading position are untouched.
    /// Returns bytes freed.
    @discardableResult
    func removeRenders(forBookID bookID: UUID, source: RenderSource? = nil) async -> UInt64 {
        let isCurrentBook = renderBookID == bookID || pages.first?.id.bookID == bookID
        if isCurrentBook {
            bookRenderTask?.cancel()
            bookRenderTask = nil
            bookRenderState = .idle
            renderingPageIndex = nil
            endBackgroundGrace()
            await audioCache.cancelLookahead()
            if activePageKey?.bookID == bookID || isPlaying || isBuffering {
                stopCurrentAudio(clearHighlights: true)
            }
            cacheStatuses = cacheStatuses.filter { $0.key.bookID != bookID }
            synthesisProgress = synthesisProgress.filter { $0.key.bookID != bookID }
        }
        let freed = await audioCache.removeRenders(forBookID: bookID, source: source)
        if isCurrentBook { refreshRenderProgress() }
        return freed
    }

    /// Remove every book's rendered audio. Returns bytes freed.
    @discardableResult
    func removeAllRenders() async -> UInt64 {
        bookRenderTask?.cancel()
        bookRenderTask = nil
        bookRenderState = .idle
        renderingPageIndex = nil
        endBackgroundGrace()
        await audioCache.cancelLookahead()
        stopCurrentAudio(clearHighlights: true)
        cacheStatuses.removeAll()
        synthesisProgress.removeAll()
        return await audioCache.removeAllRenders()
    }

    private func progressHandler() -> PageAudioCache.ProgressHandler {
        { [weak self] key, fraction, done, total in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if fraction >= 1.0 {
                    self.synthesisProgress[key] = nil
                    self.cacheStatuses[key] = .ready
                } else {
                    self.synthesisProgress[key] = (fraction, done, total)
                    self.cacheStatuses[key] = .synthesizing
                }
            }
        }
    }

    private(set) var macRenderedPageCount = 0
    private(set) var phoneRenderedPageCount = 0
    var renderedPageCount: Int {
        pages.filter { cacheStatuses[$0.id] == .ready }.count
    }
    var bookRenderFraction: Double {
        pages.isEmpty ? 0 : Double(renderedPageCount) / Double(pages.count)
    }
    var chapterRenderProgress: [ChapterRenderProgress] {
        var order: [Int] = []
        var grouped: [Int: (title: String, done: Int, total: Int)] = [:]
        for page in pages {
            if grouped[page.chapterIndex] == nil {
                order.append(page.chapterIndex)
                grouped[page.chapterIndex] = (page.chapterTitle, 0, 0)
            }
            grouped[page.chapterIndex]!.total += 1
            if cacheStatuses[page.id] == .ready {
                grouped[page.chapterIndex]!.done += 1
            }
        }
        return order.map {
            ChapterRenderProgress(chapterIndex: $0, title: grouped[$0]!.title,
                                  donePages: grouped[$0]!.done, totalPages: grouped[$0]!.total)
        }
    }

    /// Re-scan disk cache so whole-book progress is accurate on open.
    func refreshRenderProgress() {
        let snapshot = pages
        Task {
            let macCached = await audioCache.cachedPageKeys(
                pages: snapshot, voiceIdentifier: PageAudioCache.macVoiceIdentifier)
            let phoneCached = await audioCache.cachedPageKeys(
                pages: snapshot, voiceIdentifier: PageAudioCache.phoneVoiceIdentifier)
            let cached = macCached.union(phoneCached)
            macRenderedPageCount = macCached.count
            phoneRenderedPageCount = phoneCached.count
            for page in snapshot where cached.contains(page.id) {
                cacheStatuses[page.id] = .ready
            }
            if !snapshot.isEmpty, renderedPageCount == snapshot.count, bookRenderState != .running {
                bookRenderState = .completed
            }
        }
    }

    /// Render the entire book page by page, starting at the current page
    /// and wrapping around, skipping pages already cached. Resumable:
    /// pause/cancel/app-kill all resume from the disk cache.
    func startWholeBookRender() {
        guard !pages.isEmpty, bookRenderState != .running else { return }
        bookRenderState = .running
        submitBackgroundRenderRequest()
        beginBackgroundGrace()
        let snapshot = pages
        let start = currentPageIndex
        let ordered = Array(snapshot[start...]) + Array(snapshot[..<start])
        if renderSource == .mac, !macClient.isAvailable {
            bookRenderState = .failed(MacRenderError.notDiscovered.localizedDescription)
            return
        }
        let voiceID = PageAudioCache.voiceIdentifier(for: renderSource)
        let renderer = macRendererClosure()
        let language = bookLanguage
        let handler = progressHandler()
        bookRenderTask = Task { [weak self] in
            guard let self else { return }
            for page in ordered {
                if Task.isCancelled { return }
                if await self.audioCache.cachedArtifactIfAvailable(for: page, voiceIdentifier: voiceID) != nil {
                    self.cacheStatuses[page.id] = .ready
                    continue
                }
                self.renderingPageIndex = page.globalPageIndex
                self.cacheStatuses[page.id] = .synthesizing
                do {
                    _ = try await self.audioCache.artifact(
                        for: page, voiceIdentifier: voiceID, language: language,
                        priority: .utility, gentle: true, macRenderer: renderer,
                        onProgress: handler)
                    self.refreshRenderProgress()
                    self.cacheStatuses[page.id] = .ready
                } catch is CancellationError {
                    return
                } catch {
                    self.cacheStatuses[page.id] = .failed(Self.friendlyErrorMessage(error))
                    self.bookRenderState = .failed(Self.friendlyErrorMessage(error))
                    self.renderingPageIndex = nil
                    self.endBackgroundGrace()
                    return
                }
            }
            if Task.isCancelled { return }
            self.renderingPageIndex = nil
            self.bookRenderState = .completed
            self.endBackgroundGrace()
        }
    }

    func pauseWholeBookRender() {
        guard bookRenderState == .running else { return }
        bookRenderTask?.cancel()
        bookRenderTask = nil
        bookRenderState = .paused
        renderingPageIndex = nil
        endBackgroundGrace()
        submitBackgroundRenderRequest()
    }

    func cancelWholeBookRender() {
        bookRenderTask?.cancel()
        bookRenderTask = nil
        bookRenderState = .cancelled
        renderingPageIndex = nil
        endBackgroundGrace()
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundRenderTaskIdentifier)
    }

    /// Short background grace (~30s) so leaving the app doesn't instantly
    /// kill an in-flight page; BGProcessingTask handles longer stretches
    /// when iOS schedules it, and background audio keeps rendering alive
    /// while playback continues.
    private func beginBackgroundGrace() {
        endBackgroundGrace()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "FolioBookRender") { [weak self] in
            self?.endBackgroundGrace()
        }
    }
    private func endBackgroundGrace() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    func submitBackgroundRenderRequest() {
        let request = BGProcessingTaskRequest(identifier: Self.backgroundRenderTaskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Called by the BGProcessingTask handler registered at launch.
    func handleBackgroundRenderTask(_ task: BGProcessingTask) {
        submitBackgroundRenderRequest()
        task.expirationHandler = { [weak self] in
            Task { @MainActor [weak self] in
                if self?.bookRenderState == .running {
                    self?.pauseWholeBookRender()
                }
                task.setTaskCompleted(success: false)
            }
        }
        if bookRenderState == .paused || bookRenderState == .idle {
            startWholeBookRender()
        }
        Task {
            while bookRenderState == .running {
                try? await Task.sleep(for: .seconds(2))
            }
            task.setTaskCompleted(success: bookRenderState == .completed)
        }
    }

    func cacheStatus(forPageIndex index: Int) -> PageCacheStatus {
        guard pages.indices.contains(index) else { return .idle }
        return cacheStatuses[pages[index].id] ?? .idle
    }

    // MARK: - Private Audio Engine Internals

    /// Never surface raw OSStatus codes (e.g. -50 paramErr) in the dock.
    static func friendlyErrorMessage(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSOSStatusErrorDomain {
            return "Audio playback hit a format problem (code \(nsError.code)). Try play again."
        }
        return error.localizedDescription
    }

    private func setupAudioGraph() {
        guard !isEngineConfigured else { return }
        audioEngine.attach(playerNode)
        audioEngine.attach(timePitchNode)
        timePitchNode.rate = playbackRate
        timePitchNode.pitch = 0
        isEngineConfigured = true
    }

    private func connectAudioGraph(for format: AVAudioFormat) {
        if let connectedFormat,
           abs(connectedFormat.sampleRate - format.sampleRate) < 1.0,
           connectedFormat.channelCount == format.channelCount,
           connectedFormat.commonFormat == format.commonFormat,
           audioEngine.isRunning {
            return
        }
        let wasRunning = audioEngine.isRunning
        if wasRunning {
            audioEngine.stop()
        }
        audioEngine.disconnectNodeOutput(playerNode)
        audioEngine.disconnectNodeOutput(timePitchNode)
        audioEngine.connect(playerNode, to: timePitchNode, format: format)
        audioEngine.connect(timePitchNode, to: audioEngine.mainMixerNode, format: format)
        connectedFormat = format
    }

    private func activateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [])
        try session.setActive(true)
    }

    private func startPlaying(
        page: BookPage,
        artifact: PageAudioArtifact,
        audioURL: URL,
        sentenceIndex: Int
    ) throws {
        let audioFile = try AVAudioFile(forReading: audioURL)
        let clampedSentence = max(0, min(sentenceIndex, max(0, artifact.sentences.count - 1)))
        let startFrame: Int64 = artifact.sentences.indices.contains(clampedSentence)
            ? artifact.sentences[clampedSentence].startFrame
            : 0

        try scheduleAndPlay(
            file: audioFile,
            artifact: artifact,
            page: page,
            fromFrame: startFrame
        )
    }

    private func scheduleAndPlay(
        file: AVAudioFile,
        artifact: PageAudioArtifact,
        page: BookPage,
        fromFrame startFrame: Int64,
        autoResume: Bool = true
    ) throws {
        try activateAudioSession()

        let clampedStart = max(0, min(startFrame, max(0, file.length - 1)))
        let remaining = AVAudioFrameCount(max(1, file.length - clampedStart))

        // Read the segment and convert to canonical Float32 mono before
        // scheduling. Connecting player -> TimePitch -> mixer in the
        // file's native format (Int16 speech) and scheduleSegment in that
        // format threw OSStatus -50 on device; AVAudioUnitTimePitch and
        // the mixer expect Float32. Graph is connected in exactly the
        // scheduled buffer's format.
        let segment = try Self.readSegment(file: file, startFrame: clampedStart, frameCount: remaining)
        FolioAudioLog.log("playback file format sr=\(file.processingFormat.sampleRate) ch=\(file.processingFormat.channelCount) common=\(file.processingFormat.commonFormat.rawValue) interleaved=\(file.processingFormat.isInterleaved) length=\(file.length) -> buffer sr=\(segment.format.sampleRate) frames=\(segment.frameLength)")

        connectAudioGraph(for: segment.format)

        if !audioEngine.isRunning {
            audioEngine.prepare()
            try audioEngine.start()
        }
        audioEngine.mainMixerNode.outputVolume = 1.0

        playerNode.stop()

        let token = UUID()
        playbackToken = token
        currentArtifact = artifact
        currentAudioFile = file
        totalFrames = artifact.totalFrames
        activePageKey = page.id

        scheduledStartFrame = clampedStart
        currentFrame = clampedStart

        playerNode.scheduleBuffer(
            segment,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSegmentFinished(token: token, finishedPage: page)
            }
        }

        updateHighlights(forFrame: clampedStart, artifact: artifact)
        isBuffering = false

        if autoResume {
            playerNode.play()
            isPlaying = true
            startSyncLoop()
        } else {
            isPlaying = false
            stopSyncLoop()
        }

        updateNowPlayingInfo(for: page)
    }

    /// Reads a file segment and converts it to canonical Float32 mono
    /// (same sample rate) for scheduling on the player node.
    private static func readSegment(
        file: AVAudioFile,
        startFrame: Int64,
        frameCount: AVAudioFrameCount
    ) throws -> AVAudioPCMBuffer {
        guard let raw = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: -50)
        }
        file.framePosition = startFrame
        try file.read(into: raw, frameCount: frameCount)
        guard raw.frameLength > 0 else {
            throw NSError(domain: NSOSStatusErrorDomain, code: -50)
        }
        if raw.format.commonFormat == .pcmFormatFloat32, raw.format.channelCount == 1 {
            return raw
        }
        guard let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: raw.format.sampleRate,
                channels: 1,
                interleaved: true),
              let converter = AVAudioConverter(from: raw.format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: raw.frameLength + 16) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: -50)
        }
        var error: NSError?
        var consumed = false
        converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return raw
        }
        if let error { throw error }
        return output
    }

    private func handleSegmentFinished(token: UUID, finishedPage: BookPage) {
        guard token == playbackToken else { return }

        stopSyncLoop()
        isPlaying = false
        currentFrame = totalFrames
        pageProgress = 1.0

        // Check page/chapter sleep timer boundaries
        switch sleepTimerOption {
        case .endOfPage:
            sleepTimerOption = .off
            updateNowPlayingPlaybackInfo()
            return
        case .endOfChapter:
            let nextIndex = currentPageIndex + 1
            let chapterEnded = !pages.indices.contains(nextIndex)
                || pages[nextIndex].chapterIndex != finishedPage.chapterIndex
            if chapterEnded {
                sleepTimerOption = .off
                updateNowPlayingPlaybackInfo()
                return
            }
        default:
            break
        }

        // Auto-turn to next page seamlessly
        let nextIndex = currentPageIndex + 1
        if autoTurnPages, pages.indices.contains(nextIndex) {
            currentPageIndex = nextIndex
            onRequestPageChange?(nextIndex)
            play(pageIndex: nextIndex, fromSentenceIndex: 0)
        } else {
            activeSentenceRange = nil
            activeWordRange = nil
            activeSentenceIndex = nil
            updateNowPlayingPlaybackInfo()
        }
    }

    private func stopCurrentAudio(clearHighlights: Bool) {
        playbackToken = UUID()
        stopSyncLoop()
        playerNode.stop()
        isPlaying = false
        isBuffering = false
        if clearHighlights {
            resetPagePlaybackState()
        }
    }

    private func resetPagePlaybackState() {
        currentArtifact = nil
        currentAudioFile = nil
        currentFrame = 0
        totalFrames = 0
        pageProgress = 0
        activeSentenceRange = nil
        activeWordRange = nil
        activeSentenceIndex = nil
    }

    // MARK: - 30 Hz Sync Highlight Loop

    private func startSyncLoop() {
        stopSyncLoop()
        syncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self, !Task.isCancelled else { return }
                self.pollPlaybackPosition()
            }
        }
    }

    private func stopSyncLoop() {
        syncTask?.cancel()
        syncTask = nil
    }

    private func pollPlaybackPosition() {
        guard isPlaying,
              let artifact = currentArtifact,
              let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime) else {
            return
        }

        let effectiveFrame = min(artifact.totalFrames, max(0, scheduledStartFrame + playerTime.sampleTime))
        currentFrame = effectiveFrame
        if artifact.totalFrames > 0 {
            pageProgress = min(1.0, max(0.0, Double(effectiveFrame) / Double(artifact.totalFrames)))
        }
        updateHighlights(forFrame: effectiveFrame, artifact: artifact)
    }

    private func updateHighlights(forFrame frame: Int64, artifact: PageAudioArtifact) {
        guard !artifact.sentences.isEmpty else { return }

        // Locate active sentence
        var matchedIndex: Int?
        for (idx, sentence) in artifact.sentences.enumerated() {
            if frame >= sentence.startFrame && frame <= sentence.endFrame {
                matchedIndex = idx
                break
            }
            if frame < sentence.startFrame {
                matchedIndex = max(0, idx - 1)
                break
            }
        }

        let idx = matchedIndex ?? (artifact.sentences.count - 1)
        let sentence = artifact.sentences[idx]

        if activeSentenceIndex != idx {
            activeSentenceIndex = idx
        }
        if activeSentenceRange != sentence.range {
            activeSentenceRange = sentence.range
        }

        // Locate active word within the sentence
        var matchedWord: WordTiming?
        for word in sentence.words {
            if frame >= word.startFrame && frame <= word.endFrame {
                matchedWord = word
                break
            }
            if frame < word.startFrame {
                break
            }
            matchedWord = word
        }

        let targetWordRange = matchedWord?.range
        if activeWordRange != targetWordRange {
            activeWordRange = targetWordRange
        }
    }

    private func fadeOutAndPauseForSleepTimer() async {
        let steps = 15
        for step in 1...steps {
            guard isPlaying else { break }
            let remainingFraction = Float(steps - step) / Float(steps)
            audioEngine.mainMixerNode.outputVolume = remainingFraction
            try? await Task.sleep(for: .milliseconds(160))
        }
        pause()
        audioEngine.mainMixerNode.outputVolume = 1.0
        sleepTimerOption = .off
        sleepTimerRemainingSeconds = nil
    }

    // MARK: - Lock Screen & Control Center Integration

    private func setupRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resumeOrStart() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipToNextSentence() }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipToPreviousSentence() }
            return .success
        }
    }

    private func updateNowPlayingInfo(for page: BookPage) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: page.chapterTitle,
            MPMediaItemPropertyAlbumTitle: bookTitle,
            MPMediaItemPropertyArtist: bookAuthor,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0.0
        ]

        if let artifact = currentArtifact, artifact.sampleRate > 0 {
            let duration = Double(artifact.totalFrames) / artifact.sampleRate
            let elapsed = Double(currentFrame) / artifact.sampleRate
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        }

        if let cover = bookCoverImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: cover.size) { _ in cover }
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func updateNowPlayingPlaybackInfo() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(playbackRate) : 0.0
        if let artifact = currentArtifact, artifact.sampleRate > 0 {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = Double(currentFrame) / artifact.sampleRate
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func observeAudioSessionNotifications() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let userInfo = notification.userInfo,
                  let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch type {
                case .began:
                    self.pause()
                case .ended:
                    if let optValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt {
                        let options = AVAudioSession.InterruptionOptions(rawValue: optValue)
                        if options.contains(.shouldResume) {
                            self.resumeOrStart()
                        }
                    }
                @unknown default:
                    break
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let userInfo = notification.userInfo,
                  let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
                return
            }
            if reason == .oldDeviceUnavailable {
                Task { @MainActor [weak self] in
                    self?.pause()
                }
            }
        }
    }
}

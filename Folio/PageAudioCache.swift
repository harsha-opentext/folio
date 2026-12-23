import AVFoundation
import CryptoKit
import Foundation
import os
#if canImport(SherpaOnnx)
import SherpaOnnx
#endif

/// Format diagnostics for the audio path; visible in Console / Xcode log
/// filtered by subsystem com.harsha.folio, category audio.
enum FolioAudioLog {
    private static let logger = Logger(subsystem: "com.harsha.folio", category: "audio")
    static func log(_ message: String) {
        logger.log("\(message, privacy: .public)")
        print("[FolioAudio] \(message)")
    }
}

/// Actor-isolated background lookahead audio synthesis & disk cache.
/// Renders each page sentence-by-sentence via Kokoro v1.0 (sherpa-onnx, af_heart) into a single Int16 .caf
/// file + JSON timing map, keeping current + next N pages pre-rendered and pruning old files via LRU.
actor PageAudioCache {
    /// Cache namespaces: phone-rendered and Mac-rendered audio for the
    /// same page coexist because the voice identifier is part of the
    /// cache file stem. Playback prefers the Mac namespace when present.
    static let phoneVoiceIdentifier = "kokoro-v1.0-af_heart"
    static let macVoiceIdentifier = "mac-kokoro-v1.0-af_heart"
    static func voiceIdentifier(for source: RenderSource) -> String {
        source == .mac ? macVoiceIdentifier : phoneVoiceIdentifier
    }
    /// Fetches a whole page of Mac-rendered sentences (progress: done,total).
    typealias MacPageRenderer = @Sendable (BookPage, @escaping @Sendable (Int, Int) -> Void) async throws -> [MacRenderedSentence]

    private struct CacheLookupKey: Hashable {
        let pageKey: PageKey
        let voiceIdentifier: String
        let textHash: String
    }

    private let cacheDirectory: URL
    private let maxCachedPages = 2000
    private var inFlightTasks: [CacheLookupKey: Task<PageAudioArtifact, Error>] = [:]
    private var memoryIndex: [CacheLookupKey: PageAudioArtifact] = [:]
    private var lookaheadGeneration: UInt64 = 0
    private var activeLookaheadTask: Task<Void, Never>?
    typealias ProgressHandler = @Sendable (PageKey, Double, Int, Int) -> Void
    private var progressHandlers: [CacheLookupKey: [UUID: ProgressHandler]] = [:]
    private var lastProgress: [CacheLookupKey: (Double, Int, Int)] = [:]

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        // v3: Kokoro v1.0 af_heart voice (v2 cache was rendered with the
        // wrong speaker from the v1.1 model) + Int16 storage. Old caches
        // must never be reused.
        self.cacheDirectory = caches.appendingPathComponent("FolioAudioCacheV3", isDirectory: true)
        for old in ["FolioAudioCache", "FolioAudioCacheV2"] {
            try? FileManager.default.removeItem(
                at: caches.appendingPathComponent(old, isDirectory: true))
        }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Public API

    func audioFileURL(for artifact: PageAudioArtifact) -> URL {
        cacheDirectory.appendingPathComponent(artifact.audioFileName)
    }

    func cachedArtifactIfAvailable(
        for page: BookPage,
        voiceIdentifier: String
    ) -> PageAudioArtifact? {
        let hash = Self.hashText(page.text)
        let key = CacheLookupKey(pageKey: page.id, voiceIdentifier: voiceIdentifier, textHash: hash)

        if let cached = memoryIndex[key],
           FileManager.default.fileExists(atPath: audioFileURL(for: cached).path) {
            touchFile(audioFileURL(for: cached))
            return cached
        }

        let baseName = Self.fileStem(for: key)
        let metaURL = cacheDirectory.appendingPathComponent("\(baseName).json")
        let audioURL = cacheDirectory.appendingPathComponent("\(baseName).caf")

        guard FileManager.default.fileExists(atPath: metaURL.path),
              FileManager.default.fileExists(atPath: audioURL.path),
              let data = try? Data(contentsOf: metaURL),
              let artifact = try? JSONDecoder().decode(PageAudioArtifact.self, from: data) else {
            return nil
        }

        memoryIndex[key] = artifact
        touchFile(audioURL)
        return artifact
    }

    /// Which of these pages already have rendered audio on disk.
    func cachedPageKeys(pages: [BookPage], voiceIdentifier: String) -> Set<PageKey> {
        var result: Set<PageKey> = []
        for page in pages where cachedArtifactIfAvailable(for: page, voiceIdentifier: voiceIdentifier) != nil {
            result.insert(page.id)
        }
        return result
    }

    func status(for page: BookPage, voiceIdentifier: String) -> PageCacheStatus {
        let hash = Self.hashText(page.text)
        let key = CacheLookupKey(pageKey: page.id, voiceIdentifier: voiceIdentifier, textHash: hash)

        if cachedArtifactIfAvailable(for: page, voiceIdentifier: voiceIdentifier) != nil {
            return .ready
        }
        if inFlightTasks[key] != nil {
            return .synthesizing
        }
        return .idle
    }

    /// Ensures the requested page is synthesized and returns its audio + timing artifact.
    /// Joins an existing in-flight task if the page is already being rendered in the background.
    func artifact(
        for page: BookPage,
        voiceIdentifier: String,
        language: String,
        priority: TaskPriority = .userInitiated,
        gentle: Bool = false,
        macRenderer: MacPageRenderer? = nil,
        onProgress: ProgressHandler? = nil
    ) async throws -> PageAudioArtifact {
        let hash = Self.hashText(page.text)
        let key = CacheLookupKey(pageKey: page.id, voiceIdentifier: voiceIdentifier, textHash: hash)

        if let existing = cachedArtifactIfAvailable(for: page, voiceIdentifier: voiceIdentifier) {
            onProgress?(page.id, 1.0, page.sentences.count, page.sentences.count)
            return existing
        }

        var handlerID: UUID?
        if let onProgress {
            let id = UUID()
            handlerID = id
            progressHandlers[key, default: [:]][id] = onProgress
            if let last = lastProgress[key] {
                onProgress(page.id, last.0, last.1, last.2)
            } else {
                onProgress(page.id, 0, 0, page.sentences.count)
            }
        }
        defer {
            if let handlerID {
                progressHandlers[key]?[handlerID] = nil
                if progressHandlers[key]?.isEmpty == true { progressHandlers[key] = nil }
            }
        }

        if let running = inFlightTasks[key] {
            return try await running.value
        }

        let baseName = Self.fileStem(for: key)
        let dir = cacheDirectory

        let task = Task(priority: priority) { () throws -> PageAudioArtifact in
            try await PageSynthesizer.renderPage(
                page: page,
                voiceIdentifier: voiceIdentifier,
                language: language,
                textHash: hash,
                fileStem: baseName,
                directory: dir,
                gentle: gentle,
                macRenderer: macRenderer,
                onProgress: { [weak self] fraction, done, total in
                    Task { await self?.reportProgress(key: key, fraction: fraction, done: done, total: total) }
                }
            )
        }

        inFlightTasks[key] = task
        do {
            let result = try await task.value
            inFlightTasks[key] = nil
            memoryIndex[key] = result
            pruneIfNeeded()
            return result
        } catch {
            inFlightTasks[key] = nil
            throw error
        }
    }

    /// Queues lookahead synthesis for `currentIndex` through `currentIndex + lookaheadCount`.
    /// Cancels any previous lookahead sweep so rapid page flips don't waste CPU.
    func scheduleLookahead(
        pages: [BookPage],
        from currentIndex: Int,
        lookaheadCount: Int,
        voiceIdentifier: String,
        language: String,
        macRenderer: MacPageRenderer? = nil,
        onStatusChanged: @escaping @Sendable (PageKey, PageCacheStatus) -> Void,
        onProgress: ProgressHandler? = nil
    ) {
        lookaheadGeneration &+= 1
        let gen = lookaheadGeneration
        activeLookaheadTask?.cancel()

        let upper = min(pages.count - 1, currentIndex + max(0, lookaheadCount))
        guard currentIndex >= 0, currentIndex <= upper else { return }
        let slice = Array(pages[currentIndex...upper])

        activeLookaheadTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            for (offset, page) in slice.enumerated() {
                if Task.isCancelled { return }
                let stillCurrent = await self.isGenerationCurrent(gen)
                if !stillCurrent { return }

                if await self.cachedArtifactIfAvailable(for: page, voiceIdentifier: voiceIdentifier) != nil {
                    onStatusChanged(page.id, .ready)
                    continue
                }

                onStatusChanged(page.id, .synthesizing)
                do {
                    _ = try await self.artifact(
                        for: page,
                        voiceIdentifier: voiceIdentifier,
                        language: language,
                        priority: offset == 0 ? .userInitiated : .utility,
                        macRenderer: macRenderer,
                        onProgress: onProgress
                    )
                    onStatusChanged(page.id, .ready)
                } catch is CancellationError {
                    onStatusChanged(page.id, .idle)
                    return
                } catch {
                    onStatusChanged(page.id, .failed(error.localizedDescription))
                }
            }
        }
    }

    func cancelLookahead() {
        lookaheadGeneration &+= 1
        activeLookaheadTask?.cancel()
        activeLookaheadTask = nil
    }

    /// Rendered-audio storage for one book (pages = finished .caf files).
    struct RenderStorage: Sendable {
        var pages = 0
        var bytes: UInt64 = 0
        var phonePages = 0
        var phoneBytes: UInt64 = 0
        var macPages = 0
        var macBytes: UInt64 = 0
    }

    private static func voiceHash(for voiceIdentifier: String) -> String {
        String(hashText(voiceIdentifier).prefix(8))
    }

    /// Per-book rendered page counts + cache bytes, scanned from disk.
    /// Cache file names are prefixed with the book UUID (see fileStem).
    func renderStorageByBook() -> [UUID: RenderStorage] {
        var result: [UUID: RenderStorage] = [:]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) else { return result }
        for url in files {
            let name = url.lastPathComponent
            guard name.count > 36, let bookID = UUID(uuidString: String(name.prefix(36))) else { continue }
            let size = UInt64(max(0, (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
            result[bookID, default: RenderStorage()].bytes += size
            let isMac = name.contains("_\(Self.voiceHash(for: Self.macVoiceIdentifier))_")
            if isMac {
                result[bookID, default: RenderStorage()].macBytes += size
            } else {
                result[bookID, default: RenderStorage()].phoneBytes += size
            }
            if url.pathExtension == "caf", !name.contains(".tmp.") {
                result[bookID, default: RenderStorage()].pages += 1
                if isMac {
                    result[bookID, default: RenderStorage()].macPages += 1
                } else {
                    result[bookID, default: RenderStorage()].phonePages += 1
                }
            }
        }
        return result
    }

    /// Delete one book's rendered audio + timings. Cancels any in-flight
    /// synthesis for that book first. Returns bytes freed. The book/EPUB
    /// and reading position are untouched — only the render cache.
    @discardableResult
    /// source == nil removes both phone- and Mac-rendered audio.
    func removeRenders(forBookID bookID: UUID, source: RenderSource? = nil) -> UInt64 {
        let voiceID = source.map { Self.voiceIdentifier(for: $0) }
        for (key, task) in inFlightTasks
        where key.pageKey.bookID == bookID && (voiceID == nil || key.voiceIdentifier == voiceID) {
            task.cancel()
            inFlightTasks[key] = nil
        }
        memoryIndex = memoryIndex.filter {
            $0.key.pageKey.bookID != bookID || (voiceID != nil && $0.key.voiceIdentifier != voiceID)
        }
        progressHandlers = progressHandlers.filter {
            $0.key.pageKey.bookID != bookID || (voiceID != nil && $0.key.voiceIdentifier != voiceID)
        }
        lastProgress = lastProgress.filter {
            $0.key.pageKey.bookID != bookID || (voiceID != nil && $0.key.voiceIdentifier != voiceID)
        }
        let marker = voiceID.map { "_\(Self.voiceHash(for: $0))_" }
        return deleteCacheFiles(prefix: bookID.uuidString, containing: marker)
    }

    /// Delete every book's rendered audio + timings. Returns bytes freed.
    @discardableResult
    func removeAllRenders() -> UInt64 {
        for task in inFlightTasks.values { task.cancel() }
        inFlightTasks.removeAll()
        memoryIndex.removeAll()
        progressHandlers.removeAll()
        lastProgress.removeAll()
        return deleteCacheFiles(prefix: nil)
    }

    private func deleteCacheFiles(prefix: String?, containing marker: String? = nil) -> UInt64 {
        var freed: UInt64 = 0
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        for url in files where (prefix == nil || url.lastPathComponent.hasPrefix(prefix!))
            && (marker == nil || url.lastPathComponent.contains(marker!)) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if (try? FileManager.default.removeItem(at: url)) != nil {
                freed += UInt64(max(0, size))
            }
        }
        return freed
    }

    func clearCache(forBookID bookID: UUID? = nil) {
        if let bookID {
            removeRenders(forBookID: bookID)
        } else {
            removeAllRenders()
        }
    }

    // MARK: - Private Helpers

    private func reportProgress(key: CacheLookupKey, fraction: Double, done: Int, total: Int) {
        lastProgress[key] = (fraction, done, total)
        if let handlers = progressHandlers[key] {
            for handler in handlers.values {
                handler(key.pageKey, fraction, done, total)
            }
        }
        if fraction >= 1.0 { lastProgress[key] = nil }
    }

    private func isGenerationCurrent(_ gen: UInt64) -> Bool {
        gen == lookaheadGeneration
    }

    private func touchFile(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private func pruneIfNeeded() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }

        let cafFiles = urls.filter { $0.pathExtension == "caf" }
        guard cafFiles.count > maxCachedPages else { return }

        let sorted = cafFiles.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }

        let excess = sorted.count - maxCachedPages
        for cafURL in sorted.prefix(excess) {
            let jsonURL = cafURL.deletingPathExtension().appendingPathExtension("json")
            try? FileManager.default.removeItem(at: cafURL)
            try? FileManager.default.removeItem(at: jsonURL)
        }
    }

    private static func fileStem(for key: CacheLookupKey) -> String {
        let voiceHash = hashText(key.voiceIdentifier).prefix(8)
        return "\(key.pageKey.bookID.uuidString)_c\(key.pageKey.chapterIndex)_p\(key.pageKey.pageIndex)_\(voiceHash)_\(key.textHash.prefix(10))"
    }

    private static func hashText(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Offline Page Audio Synthesizer

private enum PageSynthesizer {
    enum SynthesisError: LocalizedError {
        case emptyPage
        case unableToCreateAudioFormat
        case bufferConversionFailed

        var errorDescription: String? {
            switch self {
            case .emptyPage: "This page contains no speakable text."
            case .unableToCreateAudioFormat: "Could not initialize audio format for speech synthesis."
            case .bufferConversionFailed: "Failed to convert synthesized speech buffer."
            }
        }
    }

    static func renderPage(
        page: BookPage,
        voiceIdentifier: String,
        language: String,
        textHash: String,
        fileStem: String,
        directory: URL,
        gentle: Bool = false,
        macRenderer: PageAudioCache.MacPageRenderer? = nil,
        onProgress: @escaping @Sendable (Double, Int, Int) -> Void = { _, _, _ in }
    ) async throws -> PageAudioArtifact {
        guard !page.sentences.isEmpty else {
            throw SynthesisError.emptyPage
        }

        let audioFileName = "\(fileStem).caf"
        let tempAudioURL = directory.appendingPathComponent("\(fileStem).tmp.caf")
        let finalAudioURL = directory.appendingPathComponent(audioFileName)
        let metaURL = directory.appendingPathComponent("\(fileStem).json")

        try? FileManager.default.removeItem(at: tempAudioURL)

        var outputFile: AVAudioFile?
        var canonicalFormat: AVAudioFormat?
        var currentFrame: Int64 = 0
        var sentenceTimings: [SentenceTiming] = []

        // Mac-rendered path: one job for the whole page, sentences come
        // back as Int16 PCM. Timings/highlighting are computed here from
        // exact durations, identical to the phone path.
        var macSentences: [Int: MacRenderedSentence] = [:]
        if let macRenderer {
            let fetched = try await macRenderer(page) { done, total in
                onProgress(total == 0 ? 0 : Double(done) / Double(total), done, total)
            }
            for (offset, sentence) in fetched.enumerated() {
                macSentences[offset] = sentence
            }
            FolioAudioLog.log("mac-render fetched \(fetched.count) sentences")
        }

        for (index, sentence) in page.sentences.enumerated() {
            try Task.checkCancellation()

            let rendered: KokoroSynthesizer.Output
            if macRenderer != nil {
                guard let mac = macSentences[index], !mac.pcmInt16.isEmpty else { continue }
                rendered = KokoroSynthesizer.Output(
                    samples: mac.pcmInt16.withUnsafeBytes { raw in
                        raw.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32767.0 }
                    },
                    sampleRate: Int32(mac.sampleRate))
            } else {
                rendered = try await KokoroSynthesizer.shared.synthesize(text: sentence.text)
            }
            guard !rendered.samples.isEmpty else { continue }

            if canonicalFormat == nil {
                guard rendered.sampleRate > 0,
                      let fmt = AVAudioFormat(
                        commonFormat: .pcmFormatInt16,
                        sampleRate: Double(rendered.sampleRate),
                        channels: 1,
                        interleaved: true) else {
                    throw SynthesisError.unableToCreateAudioFormat
                }
                FolioAudioLog.log("kokoro synth sr=\(rendered.sampleRate) samples=\(rendered.samples.count)")
                canonicalFormat = fmt
                outputFile = try AVAudioFile(
                    forWriting: tempAudioURL,
                    settings: [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: fmt.sampleRate,
                        AVNumberOfChannelsKey: 1,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false
                    ],
                    commonFormat: .pcmFormatInt16,
                    interleaved: true
                )
            }

            guard let targetFormat = canonicalFormat, let audioFile = outputFile else {
                throw SynthesisError.unableToCreateAudioFormat
            }

            let sentenceStartFrame = currentFrame
            var sentenceFramesWritten: Int64 = 0

            let frameCount = AVAudioFrameCount(rendered.samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCount),
                  let channel = buffer.int16ChannelData?[0] else {
                throw SynthesisError.bufferConversionFailed
            }
            buffer.frameLength = frameCount
            for (i, sample) in rendered.samples.enumerated() {
                channel[i] = Int16(max(-1.0, min(1.0, sample)) * 32767.0)
            }
            try audioFile.write(from: buffer)
            sentenceFramesWritten = Int64(frameCount)

            let sentenceEndFrame = sentenceStartFrame + sentenceFramesWritten
            currentFrame = sentenceEndFrame

            let wordTimings = buildWordTimings(
                for: sentence,
                startFrame: sentenceStartFrame,
                endFrame: sentenceEndFrame
            )

            sentenceTimings.append(
                SentenceTiming(
                    sentenceID: sentence.id,
                    range: sentence.range,
                    startFrame: sentenceStartFrame,
                    endFrame: sentenceEndFrame,
                    words: wordTimings
                )
            )

            onProgress(
                Double(index + 1) / Double(page.sentences.count),
                index + 1,
                page.sentences.count
            )

            // Permanent CPU cap, whole-book rendering only: yield briefly
            // between sentences so sustained rendering doesn't pin the
            // capped threads at 100% duty cycle. Live playback/lookahead
            // (gentle == false) never waits.
            if gentle, macRenderer == nil, index < page.sentences.count - 1 {
                try await Task.sleep(for: .milliseconds(150))
            }

            // Add a subtle, natural pause between sentences and slightly longer at paragraph breaks
            let isLast = index == page.sentences.count - 1
            if !isLast {
                let pauseSeconds: Double = sentence.endsParagraph ? 0.34 : 0.16
                let pauseFrames = AVAudioFrameCount(targetFormat.sampleRate * pauseSeconds)
                if pauseFrames > 0, let silence = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: pauseFrames) {
                    silence.frameLength = pauseFrames
                    // Zero-fill generically: native speech format may be
                    // Int16, where floatChannelData is nil and the pause
                    // buffer would otherwise contain uninitialized audio.
                    let bufferList = UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList)
                    for buffer in bufferList {
                        if let data = buffer.mData {
                            memset(data, 0, Int(buffer.mDataByteSize))
                        }
                    }
                    try audioFile.write(from: silence)
                    currentFrame += Int64(pauseFrames)
                }
            }
        }

        // Flush and close audio file before moving into place
        outputFile = nil

        guard let sampleRate = canonicalFormat?.sampleRate, currentFrame > 0 else {
            try? FileManager.default.removeItem(at: tempAudioURL)
            throw SynthesisError.emptyPage
        }

        try? FileManager.default.removeItem(at: finalAudioURL)
        try FileManager.default.moveItem(at: tempAudioURL, to: finalAudioURL)

        let artifact = PageAudioArtifact(
            pageKey: page.id,
            voiceIdentifier: voiceIdentifier,
            textHash: textHash,
            audioFileName: audioFileName,
            sampleRate: sampleRate,
            totalFrames: currentFrame,
            sentences: sentenceTimings
        )

        let encoded = try JSONEncoder().encode(artifact)
        try encoded.write(to: metaURL, options: .atomic)
        return artifact
    }

    /// Syllable/length-weighted word interpolation across the exact sentence duration.
    private static func buildWordTimings(
        for sentence: TextSentence,
        startFrame: Int64,
        endFrame: Int64
    ) -> [WordTiming] {
        let duration = max(1, endFrame - startFrame)
        guard !sentence.words.isEmpty else {
            return [WordTiming(range: sentence.range, startFrame: startFrame, endFrame: endFrame)]
        }

        // Weighted proportional interpolation within the exact measured sentence audio span
        let weights = sentence.words.map { word -> Double in
            let charWeight = Double(max(2, word.text.count))
            let vowelGroups = max(1, countVowelGroups(in: word.text))
            return (charWeight * 0.6) + (Double(vowelGroups) * 2.2)
        }
        let totalWeight = max(1.0, weights.reduce(0, +))

        var result: [WordTiming] = []
        result.reserveCapacity(sentence.words.count)
        var cursor = Double(startFrame)

        for (idx, word) in sentence.words.enumerated() {
            let share = (weights[idx] / totalWeight) * Double(duration)
            let wStart = Int64(cursor.rounded())
            cursor += share
            let wEnd = idx == sentence.words.count - 1 ? endFrame : min(endFrame, Int64(cursor.rounded()))
            result.append(
                WordTiming(
                    range: word.range,
                    startFrame: wStart,
                    endFrame: max(wStart + 1, wEnd)
                )
            )
        }
        return result
    }

    private static func countVowelGroups(in word: String) -> Int {
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        var count = 0
        var prevWasVowel = false
        for ch in word.lowercased() {
            let isVowel = vowels.contains(ch)
            if isVowel && !prevWasVowel {
                count += 1
            }
            prevWasVowel = isVowel
        }
        return max(1, count)
    }
}

// MARK: - Kokoro (sherpa-onnx) Bridge

/// On-device Kokoro-82M v1.0 (FP32) via sherpa-onnx, af_heart voice.
/// Speaker ID 3 is af_heart ONLY in kokoro-multi-lang-v1_0; in the
/// v1.1-zh model sid 3 is zf_001 (a Chinese voice) — that mismatch was
/// the "totally different voice" bug. Model files bundled in the app:
/// model.onnx, voices.bin, tokens.txt, lexicon-us-en.txt, espeak-ng-data/.
actor KokoroSynthesizer {
    static let shared = KokoroSynthesizer()

    struct Output {
        let samples: [Float]
        let sampleRate: Int32
    }

    struct Stats: Sendable {
        var sentences = 0
        var audioSeconds: Double = 0
        var synthSeconds: Double = 0
        var lastAudioSeconds: Double = 0
        var lastSynthSeconds: Double = 0
    }
    private var statsStorage = Stats()
    func stats() -> Stats { statsStorage }

    enum KokoroError: LocalizedError {
        case modelFilesMissing(String)
        case synthesisFailed
        var errorDescription: String? {
            switch self {
            case .modelFilesMissing(let name): "Kokoro model file missing from app bundle: \(name)"
            case .synthesisFailed: "Kokoro synthesis produced no audio."
            }
        }
    }

    #if canImport(SherpaOnnx)
    private var tts: SherpaOnnxOfflineTtsWrapper?
    #endif

    func synthesize(text: String) throws -> Output {
        #if canImport(SherpaOnnx)
        let engine = try loadEngine()
        let started = Date()
        let audio = engine.generate(text: text, sid: 3, speed: 1.0)
        let elapsed = Date().timeIntervalSince(started)
        guard audio.n > 0, audio.sampleRate > 0 else {
            throw KokoroError.synthesisFailed
        }
        let audioSeconds = Double(audio.n) / Double(audio.sampleRate)
        statsStorage.sentences += 1
        statsStorage.audioSeconds += audioSeconds
        statsStorage.synthSeconds += elapsed
        statsStorage.lastAudioSeconds = audioSeconds
        statsStorage.lastSynthSeconds = elapsed
        return Output(samples: audio.samples, sampleRate: audio.sampleRate)
        #else
        throw KokoroError.modelFilesMissing("SherpaOnnx module")
        #endif
    }

    #if canImport(SherpaOnnx)
    private func loadEngine() throws -> SherpaOnnxOfflineTtsWrapper {
        if let tts { return tts }
        func resource(_ name: String, _ ext: String) throws -> String {
            guard let path = Bundle.main.path(forResource: name, ofType: ext) else {
                throw KokoroError.modelFilesMissing("\(name).\(ext)")
            }
            return path
        }
        let model = try resource("model", "onnx")
        let voices = try resource("voices", "bin")
        let tokens = try resource("tokens", "txt")
        let lexicon = try resource("lexicon-us-en", "txt")
        guard let resourceURL = Bundle.main.resourceURL else {
            throw KokoroError.modelFilesMissing("espeak-ng-data")
        }
        let dataDir = resourceURL.appendingPathComponent("espeak-ng-data").path
        FolioAudioLog.log("kokoro load model=\(model) dataDir=\(dataDir)")
        let kokoro = sherpaOnnxOfflineTtsKokoroModelConfig(
            model: model, voices: voices, tokens: tokens,
            dataDir: dataDir, lexicon: lexicon)
        // Permanent CPU cap (Harsha, 2026-12-23): ONNX Runtime synthesis
        // is pinned to 2 threads for ALL synthesis — live lookahead and
        // whole-book rendering alike. No toggle. (The sherpa-onnx Swift
        // default was 1; 2 keeps rendering comfortably faster than real
        // time while bounding CPU to roughly two cores on a 6-core phone.
        // Whole-book rendering additionally yields between sentences —
        // see PageSynthesizer.renderPage(gentle:).)
        let modelConfig = sherpaOnnxOfflineTtsModelConfig(kokoro: kokoro, numThreads: 2)
        var config = sherpaOnnxOfflineTtsConfig(model: modelConfig)
        let wrapper = SherpaOnnxOfflineTtsWrapper(config: &config)
        FolioAudioLog.log("kokoro loaded sr=\(wrapper.sampleRate) speakers=\(wrapper.numSpeakers) numThreads=2 (permanent CPU cap)")
        tts = wrapper
        return wrapper
    }
    #endif
}

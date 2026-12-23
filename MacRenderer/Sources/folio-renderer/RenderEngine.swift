import Foundation
import SherpaOnnx

struct RenderedAudio: Sendable {
    /// Mono samples in [-1, 1].
    let samples: [Float]
    let sampleRate: Int
}

/// A text-to-speech engine that renders one sentence at a time.
///
/// Synthesis is always called from the server's single serial render
/// queue, so implementations do not need to support concurrent calls
/// (KokoroEngine still locks internally, cheaply, for safety).
///
/// Plugging in another engine (Chatterbox, F5-TTS, …) later means:
///   1. Add a new conformer here (e.g. `ChatterboxEngine`) that returns
///      mono Float samples + sample rate, converting/resampling as needed.
///   2. Select it in main.swift (e.g. behind a `--engine` flag).
///   3. Give it a distinct `engineIdentifier` — it is sent in `helloOK`,
///      so the iOS app can tell which voice rendered a page and key its
///      cache accordingly.
/// The wire protocol and server need no changes as long as the engine
/// renders sentence-by-sentence. An engine that needs extra inputs
/// (reference audio, emotion tags) would need new optional fields on
/// the `renderPage` request header; keep them optional so v1 clients
/// keep working.
protocol RenderEngine: AnyObject, Sendable {
    /// Stable identifier sent to the client in `helloOK`.
    var engineIdentifier: String { get }
    /// Load/warm the model so startup fails fast on a bad model dir
    /// instead of failing the first render. Returns the sample rate.
    @discardableResult
    func prepare() throws -> Int
    func synthesize(text: String) throws -> RenderedAudio
}

enum EngineError: LocalizedError {
    case modelFilesMissing(dir: String, missing: [String])
    case synthesisFailed

    var errorDescription: String? {
        switch self {
        case .modelFilesMissing(let dir, let missing):
            return "Kokoro model files missing in \(dir): \(missing.joined(separator: ", ")). "
                + "Expected the kokoro-multi-lang-v1_0 files (see MacRenderer/README.md)."
        case .synthesisFailed:
            return "Kokoro synthesis produced no audio."
        }
    }
}

/// Kokoro-82M v1.0 (FP32) via sherpa-onnx, af_heart voice.
///
/// Speaker ID 3 is af_heart ONLY in kokoro-multi-lang-v1_0; in the
/// v1.1-zh model sid 3 is a Chinese voice. Never point this at v1.1
/// model files — same rule as the iOS app.
final class KokoroEngine: RenderEngine, @unchecked Sendable {
    let engineIdentifier = "kokoro-v1.0-fp32-af_heart"

    /// af_heart in kokoro-multi-lang-v1_0.
    private static let speakerID = 3
    /// The Mac is not CPU-capped like the phone (iOS pins synthesis to
    /// 2 threads permanently); 6 threads on the M2 Air renders fast
    /// without pinning every core.
    private static let numThreads = 6
    /// Kokoro's native rate; used for silence fallback before/without audio.
    private static let fallbackSampleRate = 24000

    private let modelDir: URL
    private let lock = NSLock()
    private var tts: SherpaOnnxOfflineTtsWrapper?
    private var loadedSampleRate: Int?

    init(modelDir: URL) throws {
        self.modelDir = modelDir
        let fm = FileManager.default
        var missing: [String] = []
        for name in ["model.onnx", "voices.bin", "tokens.txt", "lexicon-us-en.txt"] {
            if !fm.fileExists(atPath: modelDir.appendingPathComponent(name).path) {
                missing.append(name)
            }
        }
        var isDirectory: ObjCBool = false
        let dataDir = modelDir.appendingPathComponent("espeak-ng-data")
        if !fm.fileExists(atPath: dataDir.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
            missing.append("espeak-ng-data/")
        }
        guard missing.isEmpty else {
            throw EngineError.modelFilesMissing(dir: modelDir.path, missing: missing)
        }
    }

    @discardableResult
    func prepare() throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        return try loadLocked().sampleRate
    }

    func synthesize(text: String) throws -> RenderedAudio {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        defer { lock.unlock() }
        let engine = try loadLocked()
        // Empty / punctuation-only sentences still get a sentence frame
        // back (a short silence) so the client's per-sentence bookkeeping
        // stays aligned instead of failing the whole page.
        guard !trimmed.isEmpty else {
            return silence(sampleRate: engine.sampleRate)
        }
        let audio = engine.wrapper.generate(text: trimmed, sid: Self.speakerID, speed: 1.0)
        guard audio.n > 0, audio.sampleRate > 0, !audio.samples.isEmpty else {
            Log.info("kokoro produced no audio for a \(trimmed.count)-char sentence; sending silence")
            return silence(sampleRate: engine.sampleRate)
        }
        return RenderedAudio(samples: audio.samples, sampleRate: Int(audio.sampleRate))
    }

    private func silence(sampleRate: Int) -> RenderedAudio {
        RenderedAudio(
            samples: [Float](repeating: 0, count: sampleRate / 10),
            sampleRate: sampleRate
        )
    }

    /// Caller must hold `lock`.
    private func loadLocked() throws -> (wrapper: SherpaOnnxOfflineTtsWrapper, sampleRate: Int) {
        if let tts, let loadedSampleRate {
            return (tts, loadedSampleRate)
        }
        func path(_ name: String) -> String {
            modelDir.appendingPathComponent(name).path
        }
        let kokoro = sherpaOnnxOfflineTtsKokoroModelConfig(
            model: path("model.onnx"),
            voices: path("voices.bin"),
            tokens: path("tokens.txt"),
            dataDir: path("espeak-ng-data"),
            lexicon: path("lexicon-us-en.txt")
        )
        let modelConfig = sherpaOnnxOfflineTtsModelConfig(
            kokoro: kokoro,
            numThreads: Self.numThreads
        )
        var config = sherpaOnnxOfflineTtsConfig(model: modelConfig)
        let wrapper = SherpaOnnxOfflineTtsWrapper(config: &config)
        let sampleRate = Int(wrapper.sampleRate)
        let resolvedRate = sampleRate > 0 ? sampleRate : Self.fallbackSampleRate
        Log.info(
            "kokoro loaded dir=\(modelDir.path) sampleRate=\(resolvedRate) "
                + "speakers=\(wrapper.numSpeakers) numThreads=\(Self.numThreads) sid=\(Self.speakerID) (af_heart, v1.0)"
        )
        tts = wrapper
        loadedSampleRate = resolvedRate
        return (wrapper, resolvedRate)
    }
}

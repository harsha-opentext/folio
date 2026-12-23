import BackgroundTasks
import SwiftUI
import UniformTypeIdentifiers

@main
struct FolioApp: App {
    @State private var library = LibraryStore()
    @State private var engine = AudiobookEngine.shared
    @State private var activeBook: BookRecord?
    @State private var importErrorMessage: String?

    init() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: AudiobookEngine.backgroundRenderTaskIdentifier,
            using: nil
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                AudiobookEngine.shared.handleBackgroundRenderTask(processingTask)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            LibraryView(
                activeBook: $activeBook,
                importErrorMessage: $importErrorMessage
            )
            .environment(library)
            .environment(engine)
            .task {
                // Diagnostics: launch with -FolioKokoroSelfTest to exercise
                // on-device Kokoro synthesis and log the result.
                if ProcessInfo.processInfo.arguments.contains("-FolioKokoroSelfTest") {
                    do {
                        let started = Date()
                        let out = try await KokoroSynthesizer.shared.synthesize(
                            text: "The library did not close at dusk; it merely softened.")
                        let elapsed = Date().timeIntervalSince(started)
                        let audioSeconds = Double(out.samples.count) / Double(max(1, out.sampleRate))
                        let rms = (out.samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, out.samples.count))).squareRoot()
                        let peak = out.samples.map { abs($0) }.max() ?? 0
                        FolioAudioLog.log("SELFTEST OK samples=\(out.samples.count) sr=\(out.sampleRate) seconds=\(audioSeconds) synthSeconds=\(elapsed) xRealTime=\(audioSeconds / max(0.001, elapsed)) rms=\(rms) peak=\(peak)")
                    } catch {
                        FolioAudioLog.log("SELFTEST FAILED \(error.localizedDescription)")
                    }
                }
            }
            .preferredColorScheme(library.settings.theme.preferredColorScheme)
            .onOpenURL { url in
                Task {
                    await handleIncomingURL(url)
                }
            }
            .alert(
                "Could Not Import Book",
                isPresented: Binding(
                    get: { importErrorMessage != nil },
                    set: { if !$0 { importErrorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {
                    importErrorMessage = nil
                }
            } message: {
                Text(importErrorMessage ?? "")
            }
        }
    }

    @MainActor
    private func handleIncomingURL(_ url: URL) async {
        do {
            let record = try await library.importEPUB(from: url)
            activeBook = record
        } catch {
            importErrorMessage = error.localizedDescription
        }
    }
}

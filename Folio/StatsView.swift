import SwiftUI
import UIKit

/// Live Folio stats. Honest scope: these are Folio's own process metrics —
/// iOS does not expose other apps' or whole-system CPU/memory totals.
struct StatsView: View {
    @Environment(AudiobookEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss
    let palette: ThemePalette
    var books: [BookRecord] = []

    @State private var snapshot = FolioStatsSnapshot()
    @State private var synth = KokoroSynthesizer.Stats()
    @State private var storage = FolioStorageStats()

    var body: some View {
        NavigationStack {
            List {
                Section("Folio — Live") {
                    row("CPU (Folio)", String(format: "%.1f%%", snapshot.cpuPercent))
                    row("Memory footprint", formatBytes(snapshot.physFootprint))
                    row("Resident memory", formatBytes(snapshot.residentSize))
                    row("Thermal state", snapshot.thermalState)
                    row("Battery", snapshot.battery)
                }
                Section("Narration") {
                    row("Model", "Kokoro-82M v1.0 (FP32, on-device)")
                    row("Voice", "af_heart")
                    row("Synthesis CPU cap", "2 threads (permanent)")
                    row("Model files", formatBytes(storage.modelBytes))
                    row("Sentences rendered (this session)", "\(synth.sentences)")
                    row("Audio generated", String(format: "%.1f min", synth.audioSeconds / 60))
                    row("Synthesis speed", synth.audioSeconds > 0
                        ? String(format: "%.1f× real time", synth.audioSeconds / max(0.001, synth.synthSeconds))
                        : "—")
                    row("Last sentence", synth.lastAudioSeconds > 0
                        ? String(format: "%.1fs audio in %.2fs (%.1f×)", synth.lastAudioSeconds, synth.lastSynthSeconds, synth.lastAudioSeconds / max(0.001, synth.lastSynthSeconds))
                        : "—")
                }
                Section("Mac Renderer") {
                    row("Status", engine.macClient.statusLine)
                    row("This book renders on", engine.renderSource.displayName)
                }
                Section("Storage") {
                    NavigationLink {
                        RenderStorageView(palette: palette, books: books)
                    } label: {
                        Label("Rendered Audio Storage", systemImage: "waveform.badge.minus")
                    }
                    row("Rendered audio cache", formatBytes(storage.cacheBytes))
                    row("Books & covers", formatBytes(storage.libraryBytes))
                    row("Free disk", formatBytes(storage.freeDiskBytes))
                }
                Section("Device") {
                    row("Model", snapshot.deviceModel)
                    row("iOS", snapshot.systemVersion)
                    row("Total RAM", formatBytes(snapshot.totalRAM))
                }
            }
            .navigationTitle("Folio Stats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                UIDevice.current.isBatteryMonitoringEnabled = true
                storage = FolioStorageStats.measure()
                while !Task.isCancelled {
                    snapshot = FolioStatsSnapshot.measure()
                    synth = await KokoroSynthesizer.shared.stats()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .monospacedDigit()
                .foregroundStyle(palette.swiftUISecondaryText)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

struct FolioStatsSnapshot {
    var cpuPercent: Double = 0
    var physFootprint: UInt64 = 0
    var residentSize: UInt64 = 0
    var thermalState: String = "—"
    var battery: String = "—"
    var deviceModel: String = "—"
    var systemVersion: String = "—"
    var totalRAM: UInt64 = 0

    static func measure() -> FolioStatsSnapshot {
        var snap = FolioStatsSnapshot()
        snap.cpuPercent = processCPUPercent()
        var vmInfo = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            snap.physFootprint = vmInfo.phys_footprint
            snap.residentSize = vmInfo.resident_size
        }
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: snap.thermalState = "Nominal"
        case .fair: snap.thermalState = "Fair"
        case .serious: snap.thermalState = "Serious (throttling)"
        case .critical: snap.thermalState = "Critical"
        @unknown default: snap.thermalState = "Unknown"
        }
        let level = UIDevice.current.batteryLevel
        let state: String
        switch UIDevice.current.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "on battery"
        default: state = "unknown"
        }
        snap.battery = level >= 0 ? "\(Int(level * 100))% (\(state))" : "—"
        var systemInfo = utsname()
        uname(&systemInfo)
        snap.deviceModel = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        snap.systemVersion = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        snap.totalRAM = ProcessInfo.processInfo.physicalMemory
        return snap
    }

    /// Sum of per-thread CPU usage for this process (100% = one full core).
    private static func processCPUPercent() -> Double {
        var threads: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &threadCount) == KERN_SUCCESS,
              let threads else { return 0 }
        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(bitPattern: threads),
                          vm_size_t(threadCount) * vm_size_t(MemoryLayout<thread_t>.size))
        }
        var total: Double = 0
        for i in 0..<Int(threadCount) {
            var info = thread_basic_info_data_t()
            var infoCount = mach_msg_type_number_t(
                MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                    thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &infoCount)
                }
            }
            if result == KERN_SUCCESS, info.flags & TH_FLAGS_IDLE == 0 {
                total += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100.0
            }
        }
        return total
    }
}

struct FolioStorageStats {
    var cacheBytes: UInt64 = 0
    var libraryBytes: UInt64 = 0
    var modelBytes: UInt64 = 0
    var freeDiskBytes: UInt64 = 0

    static func measure() -> FolioStorageStats {
        var stats = FolioStorageStats()
        let fm = FileManager.default
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            stats.cacheBytes = directorySize(caches.appendingPathComponent("FolioAudioCacheV3"))
        }
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            stats.libraryBytes = directorySize(docs.appendingPathComponent("FolioLibrary"))
            if let values = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
               let free = values.volumeAvailableCapacityForImportantUsage {
                stats.freeDiskBytes = UInt64(max(0, free))
            }
        }
        if let resourceURL = Bundle.main.resourceURL {
            for name in ["model.onnx", "voices.bin", "tokens.txt", "lexicon-us-en.txt"] {
                let url = resourceURL.appendingPathComponent(name)
                if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber {
                    stats.modelBytes += size.uint64Value
                }
            }
            stats.modelBytes += directorySize(resourceURL.appendingPathComponent("espeak-ng-data"))
        }
        return stats
    }

    private static func directorySize(_ url: URL) -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += UInt64(size)
            }
        }
        return total
    }
}

// MARK: - Rendered Audio Storage Management

/// Consolidated view of rendered-audio cache: every book's rendered page
/// count + size, total, per-book remove, and remove-all. Removing renders
/// never deletes the book/EPUB or reading position.
struct RenderStorageView: View {
    @Environment(AudiobookEngine.self) private var engine
    let palette: ThemePalette
    let books: [BookRecord]

    @State private var storageByBook: [UUID: PageAudioCache.RenderStorage] = [:]
    @State private var loaded = false
    @State private var pendingRemoval: BookRecord?
    @State private var confirmRemoveAll = false
    @State private var lastFreedMessage: String?

    private var totalBytes: UInt64 {
        storageByBook.values.reduce(0) { $0 + $1.bytes }
    }
    private var totalPages: Int {
        storageByBook.values.reduce(0) { $0 + $1.pages }
    }
    /// Renders whose book is no longer in the library.
    private var orphanBytes: UInt64 {
        let known = Set(books.map(\.id))
        return storageByBook.filter { !known.contains($0.key) }.values.reduce(0) { $0 + $1.bytes }
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Text("Total rendered audio")
                    Spacer()
                    Text("\(totalPages) pages · \(formatBytes(totalBytes))")
                        .monospacedDigit()
                        .foregroundStyle(palette.swiftUISecondaryText)
                }
                .font(.subheadline)
                if let lastFreedMessage {
                    Text(lastFreedMessage)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            } footer: {
                Text("Removing renders deletes only the pre-rendered narration audio. Books, EPUB files, and reading positions stay. Pages re-render on demand when you press play.")
            }

            Section("Books") {
                if books.isEmpty {
                    Text("No books in library.")
                        .foregroundStyle(palette.swiftUISecondaryText)
                }
                ForEach(books) { book in
                    let entry = storageByBook[book.id]
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(book.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text("\(entry?.pages ?? 0) pages · \(formatBytes(entry?.bytes ?? 0)) (iPhone \(entry?.phonePages ?? 0) · Mac \(entry?.macPages ?? 0))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(palette.swiftUISecondaryText)
                        }
                        Spacer()
                        Menu {
                            Button(role: .destructive) { pendingRemoval = book } label: {
                                Label("Remove All Renders", systemImage: "trash")
                            }
                            Button(role: .destructive) {
                                Task {
                                    let freed = await engine.removeRenders(forBookID: book.id, source: .phone)
                                    lastFreedMessage = "Freed \(formatBytes(freed)) of iPhone renders from “\(book.title)”."
                                    await refresh()
                                }
                            } label: {
                                Label("Remove iPhone Renders", systemImage: "iphone")
                            }
                            .disabled((entry?.phoneBytes ?? 0) == 0)
                            Button(role: .destructive) {
                                Task {
                                    let freed = await engine.removeRenders(forBookID: book.id, source: .mac)
                                    lastFreedMessage = "Freed \(formatBytes(freed)) of Mac renders from “\(book.title)”."
                                    await refresh()
                                }
                            } label: {
                                Label("Remove Mac Renders", systemImage: "laptopcomputer")
                            }
                            .disabled((entry?.macBytes ?? 0) == 0)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.glass)
                        .disabled((entry?.bytes ?? 0) == 0)
                        .accessibilityLabel("Remove renders for \(book.title)")
                    }
                }
                if orphanBytes > 0 {
                    HStack {
                        Text("Renders from removed books")
                            .font(.subheadline)
                        Spacer()
                        Text(formatBytes(orphanBytes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.swiftUISecondaryText)
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    confirmRemoveAll = true
                } label: {
                    Label("Remove All Renders", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(totalBytes == 0)
            }
        }
        .navigationTitle("Rendered Audio")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .confirmationDialog(
            "Remove renders for “\(pendingRemoval?.title ?? "")”?",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove Renders (\(formatBytes(storageByBook[pendingRemoval?.id ?? UUID()]?.bytes ?? 0)))",
                   role: .destructive) {
                if let book = pendingRemoval {
                    Task {
                        let freed = await engine.removeRenders(forBookID: book.id)
                        lastFreedMessage = "Freed \(formatBytes(freed)) from “\(book.title)”."
                        await refresh()
                    }
                }
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: {
            Text("Rendered narration for this book will be deleted. The book and your reading position stay.")
        }
        .confirmationDialog(
            "Remove all renders?",
            isPresented: $confirmRemoveAll,
            titleVisibility: .visible
        ) {
            Button("Remove All (\(formatBytes(totalBytes)))", role: .destructive) {
                Task {
                    let freed = await engine.removeAllRenders()
                    lastFreedMessage = "Freed \(formatBytes(freed))."
                    await refresh()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All rendered narration audio will be deleted. Books and reading positions stay.")
        }
    }

    private func refresh() async {
        storageByBook = await engine.renderStorageByBook()
        loaded = true
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

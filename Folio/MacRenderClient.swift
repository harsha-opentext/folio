import Foundation
import Network
import Observation

/// Where a book's narration is rendered. Phone = on-device Kokoro
/// (2-thread permanent CPU cap). Mac = the Folio Renderer helper running
/// on Harsha's Mac, discovered over Bonjour — same Wi-Fi, or direct peer-to-peer
/// (AWDL) when the devices are nearby with no shared network.
enum RenderSource: String, CaseIterable, Identifiable, Sendable {
    case phone
    case mac
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .phone: "This iPhone"
        case .mac: "Mac"
        }
    }
}

/// One sentence of Mac-rendered audio, Int16 mono PCM.
struct MacRenderedSentence: Sendable {
    let sentenceID: Int
    let sampleRate: Int
    let pcmInt16: Data
}

enum MacRenderError: LocalizedError {
    case notDiscovered
    case pairingRejected
    case connectionFailed(String)
    case helperError(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .notDiscovered:
            "No Mac renderer found nearby. Start Folio Renderer on your Mac and make sure both devices are on the same Wi-Fi or near each other."
        case .pairingRejected:
            "The Mac rejected the pairing code. Check the code shown by Folio Renderer."
        case .connectionFailed(let detail):
            "Could not connect to the Mac renderer (\(detail))."
        case .helperError(let message):
            "Mac renderer: \(message)"
        case .timedOut:
            "The Mac renderer did not respond in time."
        }
    }
}

/// Discovers the Mac helper via Bonjour (_folio-render._tcp) and sends it
/// page render jobs over a framed TCP protocol. No Muse, no cloud: phone
/// and Mac talk directly: infrastructure Wi-Fi when both share a
/// network, direct peer-to-peer (AWDL) otherwise. Network framework is the
/// right Apple framework here — iCloud/CloudKit would add account sync,
/// latency, and storage quotas for what is a same-room job.
///
/// Wire protocol (both directions):
///   UInt32 BE headerLength, header JSON, UInt32 BE payloadLength, payload.
/// Requests: hello {pairingCode?}, renderPage {requestID, sentences}.
/// Pairing code is optional (helper LAN-trust default); only a helper
/// started with --require-pairing rejects a codeless hello.
/// Responses: helloOK, progress, sentence (payload = Int16 LE mono PCM),
/// pageDone, error.
@MainActor
@Observable
final class MacRenderClient {
    static let shared = MacRenderClient()
    static let serviceType = "_folio-render._tcp"

    enum Status: Equatable {
        case searching
        case notFound
        case found(name: String)
        case paired(name: String, engine: String)
        case pairingRejected(name: String)
        case unreachable(name: String)
    }

    private(set) var status: Status = .searching
    private(set) var discoveredName: String?

    private var browser: NWBrowser?
    private var endpoint: NWEndpoint?
    private let queue = DispatchQueue(label: "com.harsha.folio.mac-render")

    private var pairingCode: String? {
        get { UserDefaults.standard.string(forKey: "folio.macRenderer.pairingCode") }
        set { UserDefaults.standard.set(newValue, forKey: "folio.macRenderer.pairingCode") }
    }
    var hasPairingCode: Bool { pairingCode?.isEmpty == false }

    var isAvailable: Bool {
        if case .paired = status { return true }
        return false
    }

    var statusLine: String {
        switch status {
        case .searching: "Searching for your Mac…"
        case .notFound: "No Mac renderer found nearby."
        case .found(let name): "Found \(name) — connecting…"
        case .paired(let name, let engine): "\(name) connected · \(engine)"
        case .pairingRejected(let name): "\(name) rejected the pairing code."
        case .unreachable(let name): "\(name) found but unreachable."
        }
    }

    /// TCP parameters with peer-to-peer enabled: connections use the
    /// shared Wi-Fi when available and fall back to a direct AWDL
    /// link when phone and Mac are merely nearby. Browser, hello, and
    /// render connections must all use this — discovery over AWDL
    /// with a plain .tcp connection cannot reach the peer endpoint.
    private static func peerToPeerParameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        return parameters
    }

    func startDiscovery() {
        guard browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjour(type: Self.serviceType, domain: nil),
            using: Self.peerToPeerParameters())
        self.browser = browser
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .failed = state, self.endpoint == nil {
                    self.status = .notFound
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let first = results.first {
                    self.endpoint = first.endpoint
                    if case .service(let name, _, _, _) = first.endpoint {
                        self.discoveredName = name
                    }
                    if !self.isAvailable {
                        self.status = .found(name: self.discoveredName ?? "Mac")
                    }
                    await self.verifyPairing()
                } else {
                    self.endpoint = nil
                    self.discoveredName = nil
                    self.status = .notFound
                }
            }
        }
        browser.start(queue: queue)
    }

    func setPairingCode(_ code: String) async {
        pairingCode = code.trimmingCharacters(in: .whitespaces)
        await verifyPairing()
    }

    /// Hello handshake: confirms reachability. No pairing code is
    /// needed in the normal flow (helper defaults to LAN trust); a
    /// stored code is still sent so a --require-pairing helper that
    /// was paired before keeps working.
    func verifyPairing() async {
        guard let endpoint else { return }
        let code = pairingCode ?? ""
        do {
            let hello = try await performHello(endpoint: endpoint, code: code)
            status = .paired(name: hello.name, engine: hello.engine)
            discoveredName = hello.name
        } catch MacRenderError.pairingRejected {
            status = .pairingRejected(name: discoveredName ?? "Mac")
        } catch {
            status = .unreachable(name: discoveredName ?? "Mac")
        }
    }

    /// Render one page on the Mac. Progress fires per finished sentence.
    func renderPage(
        page: BookPage,
        bookTitle: String,
        onProgress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> [MacRenderedSentence] {
        guard let endpoint else { throw MacRenderError.notDiscovered }
        let code = pairingCode ?? ""
        let requestID = UUID().uuidString
        let sentences: [[String: Any]] = page.sentences.map {
            ["id": $0.id, "text": $0.text, "endsParagraph": $0.endsParagraph]
        }
        return try await withCheckedThrowingContinuation { continuation in
            let connection = NWConnection(to: endpoint, using: Self.peerToPeerParameters())
            let session = RenderSession(
                connection: connection,
                queue: queue,
                pairingCode: code,
                requestID: requestID,
                bookTitle: bookTitle,
                sentences: sentences,
                onProgress: onProgress,
                continuation: continuation)
            session.start()
        }
    }

    struct HelloResult { let name: String; let engine: String }

    private func performHello(endpoint: NWEndpoint, code: String) async throws -> HelloResult {
        try await withCheckedThrowingContinuation { continuation in
            let connection = NWConnection(to: endpoint, using: Self.peerToPeerParameters())
            let session = HelloSession(
                connection: connection, queue: queue, pairingCode: code,
                continuation: continuation)
            session.start()
        }
    }
}

// MARK: - Framing

private enum FrameCodec {
    static func encode(header: [String: Any], payload: Data = Data()) -> Data {
        let headerData = (try? JSONSerialization.data(withJSONObject: header)) ?? Data()
        var frame = Data()
        frame.appendBigEndian(UInt32(headerData.count))
        frame.append(headerData)
        frame.appendBigEndian(UInt32(payload.count))
        frame.append(payload)
        return frame
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
    func bigEndianUInt32(at offset: Int) -> UInt32? {
        guard count >= offset + 4 else { return nil }
        return self[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
}

/// Incremental frame reader over NWConnection.
private final class FrameReader: @unchecked Sendable {
    private var buffer = Data()
    private let connection: NWConnection
    private let queue: DispatchQueue
    var onFrame: (([String: Any], Data) -> Void)?
    var onError: ((Error) -> Void)?

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() { receiveMore() }

    private func receiveMore() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.drainFrames()
            }
            if let error {
                self.onError?(error)
                return
            }
            if isComplete {
                self.onError?(MacRenderError.connectionFailed("connection closed"))
                return
            }
            self.receiveMore()
        }
    }

    private func drainFrames() {
        while true {
            guard let headerLength = buffer.bigEndianUInt32(at: 0) else { return }
            let headerStart = 4
            let payloadLengthOffset = headerStart + Int(headerLength)
            guard let payloadLength = buffer.bigEndianUInt32(at: payloadLengthOffset) else { return }
            let payloadStart = payloadLengthOffset + 4
            let frameEnd = payloadStart + Int(payloadLength)
            guard buffer.count >= frameEnd else { return }
            let headerData = buffer[headerStart..<payloadLengthOffset]
            let payload = Data(buffer[payloadStart..<frameEnd])
            buffer.removeSubrange(0..<frameEnd)
            let header = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any] ?? [:]
            onFrame?(header, payload)
        }
    }
}

// MARK: - Sessions (one connection per job: simple and robust)

private final class HelloSession: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let pairingCode: String
    private var continuation: CheckedContinuation<MacRenderClient.HelloResult, Error>?
    private var reader: FrameReader?
    private var finished = false

    init(connection: NWConnection, queue: DispatchQueue, pairingCode: String,
         continuation: CheckedContinuation<MacRenderClient.HelloResult, Error>) {
        self.connection = connection
        self.queue = queue
        self.pairingCode = pairingCode
        self.continuation = continuation
    }

    func start() {
        let reader = FrameReader(connection: connection, queue: queue)
        self.reader = reader
        reader.onFrame = { [weak self] header, _ in
            guard let self, !self.finished else { return }
            switch header["type"] as? String {
            case "helloOK":
                self.finish(.success(.init(
                    name: header["name"] as? String ?? "Mac",
                    engine: header["engine"] as? String ?? "kokoro")))
            case "error":
                let message = header["message"] as? String ?? ""
                if message.lowercased().contains("pair") {
                    self.finish(.failure(MacRenderError.pairingRejected))
                } else {
                    self.finish(.failure(MacRenderError.helperError(message)))
                }
            default:
                break
            }
        }
        reader.onError = { [weak self] error in
            self?.finish(.failure(error))
        }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.reader?.start()
                let frame = FrameCodec.encode(header: [
                    "type": "hello",
                    "pairingCode": self.pairingCode,
                    "clientName": "Folio iPhone"
                ])
                self.connection.send(content: frame, completion: .contentProcessed { _ in })
            case .failed(let error):
                self.finish(.failure(MacRenderError.connectionFailed(error.localizedDescription)))
            case .waiting(let error):
                self.finish(.failure(MacRenderError.connectionFailed(error.localizedDescription)))
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.finish(.failure(MacRenderError.timedOut))
        }
    }

    private func finish(_ result: Result<MacRenderClient.HelloResult, Error>) {
        guard !finished else { return }
        finished = true
        connection.cancel()
        continuation?.resume(with: result)
        continuation = nil
    }
}

private final class RenderSession: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let pairingCode: String
    private let requestID: String
    private let bookTitle: String
    private let sentences: [[String: Any]]
    private let onProgress: @Sendable (Int, Int) -> Void
    private var continuation: CheckedContinuation<[MacRenderedSentence], Error>?
    private var reader: FrameReader?
    private var rendered: [Int: MacRenderedSentence] = [:]
    private var finished = false

    init(connection: NWConnection, queue: DispatchQueue, pairingCode: String,
         requestID: String, bookTitle: String, sentences: [[String: Any]],
         onProgress: @escaping @Sendable (Int, Int) -> Void,
         continuation: CheckedContinuation<[MacRenderedSentence], Error>) {
        self.connection = connection
        self.queue = queue
        self.pairingCode = pairingCode
        self.requestID = requestID
        self.bookTitle = bookTitle
        self.sentences = sentences
        self.onProgress = onProgress
        self.continuation = continuation
    }

    func start() {
        let reader = FrameReader(connection: connection, queue: queue)
        self.reader = reader
        reader.onFrame = { [weak self] header, payload in
            guard let self, !self.finished else { return }
            switch header["type"] as? String {
            case "helloOK":
                let frame = FrameCodec.encode(header: [
                    "type": "renderPage",
                    "requestID": self.requestID,
                    "bookTitle": self.bookTitle,
                    "sentences": self.sentences
                ])
                self.connection.send(content: frame, completion: .contentProcessed { _ in })
            case "progress":
                let done = header["done"] as? Int ?? 0
                let total = header["total"] as? Int ?? self.sentences.count
                self.onProgress(done, total)
            case "sentence":
                let index = header["index"] as? Int ?? self.rendered.count
                let sentenceID = header["sentenceID"] as? Int ?? index
                let sampleRate = header["sampleRate"] as? Int ?? 24000
                self.rendered[index] = MacRenderedSentence(
                    sentenceID: sentenceID, sampleRate: sampleRate, pcmInt16: payload)
            case "pageDone":
                let ordered = self.rendered.keys.sorted().compactMap { self.rendered[$0] }
                if ordered.count == self.sentences.count {
                    self.finish(.success(ordered))
                } else {
                    self.finish(.failure(MacRenderError.helperError(
                        "Mac returned \(ordered.count) of \(self.sentences.count) sentences.")))
                }
            case "error":
                let message = header["message"] as? String ?? "unknown error"
                if message.lowercased().contains("pair") {
                    self.finish(.failure(MacRenderError.pairingRejected))
                } else {
                    self.finish(.failure(MacRenderError.helperError(message)))
                }
            default:
                break
            }
        }
        reader.onError = { [weak self] error in
            self?.finish(.failure(error))
        }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.reader?.start()
                let frame = FrameCodec.encode(header: [
                    "type": "hello",
                    "pairingCode": self.pairingCode,
                    "clientName": "Folio iPhone"
                ])
                self.connection.send(content: frame, completion: .contentProcessed { _ in })
            case .failed(let error):
                self.finish(.failure(MacRenderError.connectionFailed(error.localizedDescription)))
            case .waiting(let error):
                self.finish(.failure(MacRenderError.connectionFailed(error.localizedDescription)))
            default:
                break
            }
        }
        connection.start(queue: queue)
        // A page is ~10 sentences; Mac Kokoro is many times real time.
        // Generous ceiling so a queued whole-book job doesn't false-timeout.
        queue.asyncAfter(deadline: .now() + 600) { [weak self] in
            self?.finish(.failure(MacRenderError.timedOut))
        }
    }

    private func finish(_ result: Result<[MacRenderedSentence], Error>) {
        guard !finished else { return }
        finished = true
        connection.cancel()
        continuation?.resume(with: result)
        continuation = nil
    }
}

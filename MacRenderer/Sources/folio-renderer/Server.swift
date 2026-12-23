import Foundation
import Network

/// Bonjour-advertised TCP server: `_folio-render._tcp`, reachable on
/// the local network and over direct peer-to-peer (AWDL) when the
/// iPhone is nearby with no shared Wi-Fi. One page renders at a time — `renderPage` jobs from every
/// connection funnel onto a single serial queue, in arrival order.
final class RendererServer: @unchecked Sendable {
    static let serviceType = "_folio-render._tcp"
    static let protocolVersion = 1

    private let name: String
    private let requestedPort: UInt16?
    /// nil = pairing off (LAN trust): any hello is accepted.
    private let pairingCode: String?
    private let engine: RenderEngine
    private let onListenerFailure: (String) -> Void

    private let renderQueue = DispatchQueue(label: "folio.renderer.render", qos: .userInitiated)
    private let sessionsLock = NSLock()
    private var sessions: [UUID: ClientSession] = [:]
    private var listener: NWListener?

    init(
        name: String,
        port: UInt16?,
        pairingCode: String?,
        engine: RenderEngine,
        onListenerFailure: @escaping (String) -> Void
    ) {
        self.name = name
        self.requestedPort = port
        self.pairingCode = pairingCode
        self.engine = engine
        self.onListenerFailure = onListenerFailure
    }

    func start() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Peer-to-peer on the listener parameters is what makes the
        // Bonjour service advertise (and accept) over AWDL as well as
        // infrastructure Wi-Fi; the phone mirrors this on its browser
        // and connections.
        parameters.includePeerToPeer = true

        let listener: NWListener
        if let requestedPort, requestedPort != 0 {
            guard let port = NWEndpoint.Port(rawValue: requestedPort) else {
                throw ServerError.invalidPort(requestedPort)
            }
            listener = try NWListener(using: parameters, on: port)
        } else {
            // Ephemeral port; Bonjour carries the real one to the phone.
            listener = try NWListener(using: parameters)
        }
        listener.service = NWListener.Service(name: name, type: Self.serviceType)

        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let port = listener.port?.rawValue ?? 0
                Log.info("listening name=\"\(self.name)\" service=\(Self.serviceType) port=\(port)")
                if let code = self.pairingCode {
                    Log.info("pairing code: \(code)  (enter this in Folio on the iPhone)")
                } else {
                    Log.info("pairing: off (LAN trust — any device on this network can render; use --require-pairing to demand a code)")
                }
                Log.info("waiting for connections… (Ctrl-C to stop)")
            case .failed(let error):
                self.onListenerFailure("listener failed: \(error)")
            case .cancelled:
                Log.info("listener cancelled")
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            let session = ClientSession(
                connection: connection,
                serverName: self.name,
                pairingCode: self.pairingCode,
                engine: self.engine,
                renderQueue: self.renderQueue
            ) { [weak self] id in
                guard let self else { return }
                self.sessionsLock.lock()
                self.sessions[id] = nil
                self.sessionsLock.unlock()
            }
            self.sessionsLock.lock()
            self.sessions[session.id] = session
            self.sessionsLock.unlock()
            session.start()
        }

        self.listener = listener
        listener.start(queue: DispatchQueue(label: "folio.renderer.listener"))
    }

    func stop() {
        listener?.cancel()
        sessionsLock.lock()
        let current = Array(sessions.values)
        sessions.removeAll()
        sessionsLock.unlock()
        for session in current { session.close(reason: "server stopping") }
    }
}

enum ServerError: LocalizedError {
    case invalidPort(UInt16)
    var errorDescription: String? {
        switch self {
        case .invalidPort(let port): return "invalid port \(port)"
        }
    }
}

/// One connected client. Frames are parsed on the connection's own
/// queue; rendering happens on the shared serial render queue, which
/// checks `isClosed` between sentences so a disconnect (or the phone
/// cancelling by dropping the connection) stops work promptly.
final class ClientSession: @unchecked Sendable {
    let id = UUID()

    private let connection: NWConnection
    private let serverName: String
    private let pairingCode: String?
    private let engine: RenderEngine
    private let renderQueue: DispatchQueue
    private let onClose: (UUID) -> Void
    private let queue: DispatchQueue

    private let stateLock = NSLock()
    private var closed = false
    private var authenticated = false
    private var clientName = "unknown client"

    // Only touched on `queue`.
    private var buffer = Data()

    init(
        connection: NWConnection,
        serverName: String,
        pairingCode: String?,
        engine: RenderEngine,
        renderQueue: DispatchQueue,
        onClose: @escaping (UUID) -> Void
    ) {
        self.connection = connection
        self.serverName = serverName
        self.pairingCode = pairingCode
        self.engine = engine
        self.renderQueue = renderQueue
        self.onClose = onClose
        self.queue = DispatchQueue(label: "folio.renderer.client.\(id.uuidString.prefix(8))")
    }

    var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closed
    }

    func start() {
        Log.info("connection from \(connection.endpoint)")
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error):
                self?.close(reason: "connection failed: \(error)")
            case .cancelled:
                self?.close(reason: "connection cancelled")
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveLoop()
    }

    func close(reason: String) {
        stateLock.lock()
        if closed {
            stateLock.unlock()
            return
        }
        closed = true
        let who = clientName
        stateLock.unlock()
        Log.info("closing connection (\(who)): \(reason)")
        connection.cancel()
        onClose(id)
    }

    // MARK: - Receiving

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                if !self.processBuffer() { return }
            }
            if let error {
                self.close(reason: "receive error: \(error)")
                return
            }
            if isComplete {
                self.close(reason: "client disconnected")
                return
            }
            if !self.isClosed {
                self.receiveLoop()
            }
        }
    }

    /// Returns false when the session is finished and receiving should stop.
    private func processBuffer() -> Bool {
        while true {
            let frame: Frame?
            do {
                frame = try FrameCodec.extractFrame(from: &buffer)
            } catch {
                sendError(requestID: nil, message: "bad frame: \(error)", thenClose: true)
                return false
            }
            guard let frame else { return true }
            if !handle(frame) { return false }
        }
    }

    /// Returns false when the session is finished.
    private func handle(_ frame: Frame) -> Bool {
        let header: RequestHeader
        do {
            header = try JSONDecoder().decode(RequestHeader.self, from: frame.header)
        } catch {
            sendError(requestID: nil, message: "unparseable request header", thenClose: !isAuthenticated)
            return isAuthenticated
        }

        if !isAuthenticated {
            guard header.type == "hello" else {
                sendError(requestID: header.requestID, message: "hello required first", thenClose: true)
                return false
            }
            if let pairingCode {
                guard PairingCode.matches(header.pairingCode, expected: pairingCode) else {
                    Log.info("rejected hello with wrong pairing code from \(connection.endpoint)")
                    sendError(requestID: nil, message: "wrong pairing code", thenClose: true)
                    return false
                }
            }
            stateLock.lock()
            authenticated = true
            if let name = header.clientName, !name.isEmpty {
                clientName = Log.snippet(name)
            }
            let who = clientName
            stateLock.unlock()
            Log.info("connected client \"\(who)\" from \(connection.endpoint)")
            sendHelloOK()
            return true
        }

        switch header.type {
        case "hello":
            // Idempotent: a re-hello on a paired connection just re-acks.
            sendHelloOK()
            return true
        case "renderPage":
            guard let requestID = header.requestID, !requestID.isEmpty else {
                sendError(requestID: nil, message: "renderPage missing requestID", thenClose: false)
                return true
            }
            guard let sentences = header.sentences else {
                sendError(requestID: requestID, message: "renderPage missing sentences", thenClose: false)
                return true
            }
            let bookTitle = header.bookTitle ?? ""
            // Queue, don't reject: pages render one at a time, in order.
            renderQueue.async { [weak self] in
                self?.render(requestID: requestID, bookTitle: bookTitle, sentences: sentences)
            }
            return true
        default:
            sendError(
                requestID: header.requestID,
                message: "unknown request type \"\(Log.snippet(header.type))\"",
                thenClose: false
            )
            return true
        }
    }

    private var isAuthenticated: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return authenticated
    }

    // MARK: - Rendering (serial render queue)

    private func render(requestID: String, bookTitle: String, sentences: [SentenceInput]) {
        let started = Date()
        let firstText = sentences.first?.text ?? ""
        Log.info(
            "renderPage \(shortID(requestID)) book=\"\(Log.snippet(bookTitle))\" "
                + "sentences=\(sentences.count) first=\"\(Log.snippet(firstText))\""
        )
        var totalSamples = 0
        var sampleRate = 0

        for (index, sentence) in sentences.enumerated() {
            if isClosed {
                Log.info("renderPage \(shortID(requestID)) cancelled (client gone) at sentence \(index)/\(sentences.count)")
                return
            }
            let audio: RenderedAudio
            do {
                audio = try engine.synthesize(text: sentence.text)
            } catch {
                Log.error("renderPage \(shortID(requestID)) failed at sentence \(index): \(error.localizedDescription)")
                sendError(requestID: requestID, message: error.localizedDescription, thenClose: false)
                return
            }
            totalSamples += audio.samples.count
            sampleRate = audio.sampleRate

            let sent = sendFrameSync(
                ResponseHeader(
                    type: "sentence",
                    requestID: requestID,
                    index: index,
                    sentenceID: sentence.id,
                    sampleRate: audio.sampleRate
                ),
                payload: pcm16LittleEndianData(from: audio.samples)
            )
            guard sent else {
                Log.info("renderPage \(shortID(requestID)) aborted sending sentence \(index) (client gone?)")
                return
            }
            // Progress counts sentences actually delivered.
            guard sendFrameSync(
                ResponseHeader(type: "progress", requestID: requestID, done: index + 1, total: sentences.count)
            ) else {
                Log.info("renderPage \(shortID(requestID)) aborted sending progress \(index + 1) (client gone?)")
                return
            }
        }

        guard sendFrameSync(ResponseHeader(type: "pageDone", requestID: requestID)) else {
            Log.info("renderPage \(shortID(requestID)) aborted sending pageDone (client gone?)")
            return
        }
        let elapsed = Date().timeIntervalSince(started)
        let audioSeconds = sampleRate > 0 ? Double(totalSamples) / Double(sampleRate) : 0
        Log.info(
            "renderPage \(shortID(requestID)) done sentences=\(sentences.count) "
                + "audio=\(String(format: "%.1f", audioSeconds))s sampleRate=\(sampleRate) "
                + "took=\(String(format: "%.2f", elapsed))s"
        )
    }

    private func shortID(_ requestID: String) -> String {
        String(requestID.prefix(8))
    }

    // MARK: - Sending

    private func sendHelloOK() {
        sendFrameAsync(
            ResponseHeader(
                type: "helloOK",
                name: serverName,
                engine: engine.engineIdentifier,
                version: RendererServer.protocolVersion
            )
        )
    }

    private func sendError(requestID: String?, message: String, thenClose: Bool) {
        guard let data = try? FrameCodec.encode(
            header: ResponseHeader(type: "error", requestID: requestID, message: message)
        ) else {
            if thenClose { close(reason: "could not encode error") }
            return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.close(reason: "send error: \(error)")
            } else if thenClose {
                self?.close(reason: "closed after error: \(message)")
            }
        })
    }

    private func sendFrameAsync(_ header: ResponseHeader, payload: Data = Data()) {
        guard let data = try? FrameCodec.encode(header: header, payload: payload) else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.close(reason: "send error: \(error)")
            }
        })
    }

    /// Send and wait for the bytes to be handed to the network. Bounds
    /// in-flight PCM memory to one sentence and surfaces disconnects
    /// promptly instead of queueing a whole page into a dead socket.
    /// Only called from the render queue.
    private func sendFrameSync(_ header: ResponseHeader, payload: Data = Data()) -> Bool {
        if isClosed { return false }
        guard let data = try? FrameCodec.encode(header: header, payload: payload) else {
            return false
        }
        let semaphore = DispatchSemaphore(value: 0)
        var sendFailed = false
        let failureLock = NSLock()
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error {
                failureLock.lock()
                sendFailed = true
                failureLock.unlock()
                self?.close(reason: "send error: \(error)")
            }
            semaphore.signal()
        })
        // A sentence is at most a few hundred KB; two minutes on a LAN
        // means the client has stopped reading — give up on the job.
        if semaphore.wait(timeout: .now() + 120) == .timedOut {
            close(reason: "send timed out (client not reading)")
            return false
        }
        failureLock.lock()
        defer { failureLock.unlock() }
        return !sendFailed && !isClosed
    }
}

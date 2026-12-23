import Foundation

// folio-renderer — Mac helper that renders Folio narration pages for
// the iPhone over the local network (Bonjour `_folio-render._tcp`).
// No cloud, no Muse in the loop: run it on the Mac and Folio
// offloads page rendering here. Pairing code is off by default
// (LAN trust); pass --require-pairing to demand the 6-digit code.

struct Options {
    var modelDir: String?
    var port: UInt16?
    var name: String?
    var requirePairing = false
}

let usage = """
usage: folio-renderer [--model-dir PATH] [--port N] [--name NAME]
                      [--require-pairing]

  --model-dir PATH  Directory holding the Kokoro v1.0 model files
                    (model.onnx, voices.bin, tokens.txt,
                    lexicon-us-en.txt, espeak-ng-data/).
                    Default: ../Folio/Kokoro, else ./Folio/Kokoro,
                    relative to the current directory.
  --port N          TCP port to listen on. Default: ephemeral;
                    Bonjour advertises the actual port either way.
  --name NAME       Bonjour service name shown on the iPhone.
                    Default: this Mac's name.
  --require-pairing Demand the 6-digit pairing code in the hello
                    frame. Default off: any device on the local
                    network may connect (LAN trust).
  -h, --help        Show this help.
"""

func parseArguments(_ args: [String]) -> Options? {
    var options = Options()
    var i = 0
    while i < args.count {
        let arg = args[i]
        func value() -> String? {
            // Supports both "--flag value" and "--flag=value".
            if let eq = arg.firstIndex(of: "=") {
                return String(arg[arg.index(after: eq)...])
            }
            guard i + 1 < args.count else { return nil }
            i += 1
            return args[i]
        }
        let flag = arg.split(separator: "=", maxSplits: 1).first.map(String.init) ?? arg
        switch flag {
        case "-h", "--help":
            print(usage)
            exit(0)
        case "--model-dir":
            guard let v = value(), !v.isEmpty else { return nil }
            options.modelDir = v // last one wins (run.sh passes a default)
        case "--port":
            guard let v = value(), let port = UInt16(v) else { return nil }
            options.port = port
        case "--name":
            guard let v = value(), !v.isEmpty else { return nil }
            options.name = v
        case "--require-pairing":
            options.requirePairing = true
        default:
            FileHandle.standardError.write(Data("unknown argument: \(arg)\n".utf8))
            return nil
        }
        i += 1
    }
    return options
}

func resolveModelDir(explicit: String?) -> URL? {
    let fm = FileManager.default
    let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
    if let explicit {
        let expanded = (explicit as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true, relativeTo: cwd)
            .standardizedFileURL
        return url
    }
    // Run from MacRenderer/ -> ../Folio/Kokoro; from the repo root ->
    // ./Folio/Kokoro. First candidate that actually holds the model wins.
    let candidates = [
        cwd.appendingPathComponent("../Folio/Kokoro", isDirectory: true),
        cwd.appendingPathComponent("Folio/Kokoro", isDirectory: true),
    ].map { $0.standardizedFileURL }
    for candidate in candidates {
        if fm.fileExists(atPath: candidate.appendingPathComponent("model.onnx").path) {
            return candidate
        }
    }
    Log.error(
        "no Kokoro model found. Looked in:\n"
            + candidates.map { "  \($0.path)" }.joined(separator: "\n")
            + "\nPass --model-dir PATH (see MacRenderer/README.md for the model files)."
    )
    return nil
}

// Unbuffered stdout so log lines appear immediately in Terminal / pipes.
setbuf(stdout, nil)

guard let options = parseArguments(Array(CommandLine.arguments.dropFirst())) else {
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(2)
}

guard let modelDir = resolveModelDir(explicit: options.modelDir) else {
    exit(1)
}

let serverName = options.name ?? Host.current().localizedName ?? "Mac"

let pairingCode: String?
let engine: KokoroEngine
do {
    pairingCode = options.requirePairing ? try PairingCode.loadOrCreate() : nil
    engine = try KokoroEngine(modelDir: modelDir)
    Log.info("folio-renderer starting name=\"\(serverName)\" engine=\(engine.engineIdentifier)")
    Log.info("loading Kokoro model from \(modelDir.path) …")
    let started = Date()
    let sampleRate = try engine.prepare()
    Log.info(
        "model ready sampleRate=\(sampleRate) "
            + "loaded in \(String(format: "%.1f", Date().timeIntervalSince(started)))s"
    )
} catch {
    Log.error(error.localizedDescription)
    exit(1)
}

let server = RendererServer(
    name: serverName,
    port: options.port,
    pairingCode: pairingCode,
    engine: engine
) { message in
    Log.error(message)
    exit(1)
}

do {
    try server.start()
} catch {
    Log.error("could not start listener: \(error.localizedDescription)")
    exit(1)
}

// Clean shutdown on Ctrl-C / SIGTERM.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        Log.info("shutting down")
        server.stop()
        exit(0)
    }
    source.resume()
    signalSources.append(source)
}

dispatchMain()

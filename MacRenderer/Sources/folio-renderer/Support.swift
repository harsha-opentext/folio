import Foundation

/// Timestamped stdout logging. Callers must never pass more than the
/// first ~40 characters of book text (see `snippet`).
enum Log {
    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func info(_ message: String) {
        lock.lock()
        print("[\(formatter.string(from: Date()))] \(message)")
        fflush(stdout)
        lock.unlock()
    }

    static func error(_ message: String) {
        lock.lock()
        FileHandle.standardError.write(Data("[\(formatter.string(from: Date()))] ERROR: \(message)\n".utf8))
        lock.unlock()
    }

    /// First ~40 characters, single line — the most book text that may
    /// ever appear in a log line.
    static func snippet(_ text: String, limit: Int = 40) -> String {
        let oneLine = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        if oneLine.count <= limit { return oneLine }
        return String(oneLine.prefix(limit)) + "…"
    }
}

/// The 6-digit pairing code: a shared secret the iPhone must present in
/// its `hello` frame. Persisted at ~/.folio-renderer/pairing-code with
/// mode 0600 so it survives restarts and the phone only pairs once.
enum PairingCode {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".folio-renderer", isDirectory: true)
    }

    static var fileURL: URL {
        directory.appendingPathComponent("pairing-code")
    }

    static func loadOrCreate() throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Tighten even if the directory already existed with looser modes.
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        if let existing = try? String(contentsOf: fileURL, encoding: .utf8) {
            let code = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValid(code) {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                return code
            }
            Log.info("pairing code file was invalid; generating a new code (phone will need to re-pair)")
        }

        var rng = SystemRandomNumberGenerator()
        let code = String(format: "%06d", Int.random(in: 0 ... 999_999, using: &rng))
        // Create with 0600 from the start rather than writing then chmod-ing.
        let created = fm.createFile(
            atPath: fileURL.path,
            contents: Data((code + "\n").utf8),
            attributes: [.posixPermissions: 0o600]
        )
        if !created {
            // File may exist with invalid contents; overwrite and tighten.
            try Data((code + "\n").utf8).write(to: fileURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
        return code
    }

    static func isValid(_ code: String) -> Bool {
        code.count == 6 && code.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Length-checked constant-time comparison; the code is short, but
    /// there is no reason to leak match position through timing.
    static func matches(_ presented: String?, expected: String) -> Bool {
        guard let presented else { return false }
        let a = Array(presented.utf8)
        let b = Array(expected.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

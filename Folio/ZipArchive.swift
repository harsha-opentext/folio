import Compression
import Foundation

enum ZipArchiveError: LocalizedError {
    case invalidArchive(String)
    case entryNotFound(String)
    case unsupportedCompression(UInt16)
    case decompressionFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive(let detail): "Invalid EPUB archive: \(detail)"
        case .entryNotFound(let path): "Missing archive file: \(path)"
        case .unsupportedCompression(let method): "Unsupported ZIP compression method: \(method)"
        case .decompressionFailed(let path): "Failed to decompress \(path)"
        }
    }
}

/// Pure-Swift ZIP archive reader using Apple's Compression framework (raw DEFLATE + Stored).
/// Reads Central Directory metadata so files using Data Descriptors (flag bit 3) parse reliably.
struct ZipArchive: Sendable {
    struct Entry: Sendable {
        let path: String
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let data: Data
    private let entriesByNormalizedPath: [String: Entry]
    let allPaths: [String]

    init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        try self.init(data: data)
    }

    init(data: Data) throws {
        self.data = data
        let parsed = try Self.parseCentralDirectory(from: data)
        var map: [String: Entry] = [:]
        map.reserveCapacity(parsed.count)
        for entry in parsed {
            let key = Self.normalizePath(entry.path)
            map[key] = entry
        }
        self.entriesByNormalizedPath = map
        self.allPaths = parsed.map(\.path)
    }

    func extractData(at path: String) throws -> Data {
        let key = Self.normalizePath(path)
        guard let entry = entriesByNormalizedPath[key] else {
            throw ZipArchiveError.entryNotFound(path)
        }
        return try extract(entry: entry)
    }

    func contains(_ path: String) -> Bool {
        entriesByNormalizedPath[Self.normalizePath(path)] != nil
    }

    private func extract(entry: Entry) throws -> Data {
        let offset = entry.localHeaderOffset
        guard offset >= 0, offset + 30 <= data.count else {
            throw ZipArchiveError.invalidArchive("Local header out of bounds for \(entry.path)")
        }

        let signature = data.readUInt32LE(at: offset)
        guard signature == 0x04034B50 else {
            throw ZipArchiveError.invalidArchive("Bad local header signature for \(entry.path)")
        }

        let fileNameLength = Int(data.readUInt16LE(at: offset + 26))
        let extraFieldLength = Int(data.readUInt16LE(at: offset + 28))
        let payloadStart = offset + 30 + fileNameLength + extraFieldLength
        let payloadEnd = payloadStart + entry.compressedSize

        guard payloadStart >= 0, payloadEnd <= data.count else {
            throw ZipArchiveError.invalidArchive("Compressed payload out of bounds for \(entry.path)")
        }

        let compressedSlice = data[payloadStart..<payloadEnd]

        switch entry.compressionMethod {
        case 0: // Stored (uncompressed)
            return Data(compressedSlice)
        case 8: // Raw DEFLATE
            if entry.uncompressedSize == 0 && compressedSlice.isEmpty {
                return Data()
            }
            return try Self.inflateRawDeflate(Data(compressedSlice), path: entry.path)
        default:
            throw ZipArchiveError.unsupportedCompression(entry.compressionMethod)
        }
    }

    private static func parseCentralDirectory(from data: Data) throws -> [Entry] {
        guard data.count >= 22 else {
            throw ZipArchiveError.invalidArchive("File too small to be a ZIP archive")
        }

        // Locate End of Central Directory (EOCD) signature 0x06054B50 scanning backward
        let maxCommentLength = 65_535
        let searchFloor = max(0, data.count - 22 - maxCommentLength)
        var eocdOffset: Int?

        var cursor = data.count - 22
        while cursor >= searchFloor {
            if data[cursor] == 0x50,
               data[cursor + 1] == 0x4B,
               data[cursor + 2] == 0x05,
               data[cursor + 3] == 0x06 {
                let commentLength = Int(data.readUInt16LE(at: cursor + 20))
                if cursor + 22 + commentLength == data.count {
                    eocdOffset = cursor
                    break
                }
            }
            cursor -= 1
        }

        guard let eocd = eocdOffset else {
            throw ZipArchiveError.invalidArchive("Missing End of Central Directory record")
        }

        let totalEntries = Int(data.readUInt16LE(at: eocd + 10))
        let cdSize = Int(data.readUInt32LE(at: eocd + 12))
        let cdOffset = Int(data.readUInt32LE(at: eocd + 16))

        guard cdOffset >= 0, cdOffset + cdSize <= data.count else {
            throw ZipArchiveError.invalidArchive("Central Directory exceeds file bounds")
        }

        var entries: [Entry] = []
        entries.reserveCapacity(totalEntries)

        var pos = cdOffset
        let cdEnd = cdOffset + cdSize
        while pos + 46 <= cdEnd {
            let sig = data.readUInt32LE(at: pos)
            guard sig == 0x02014B50 else {
                throw ZipArchiveError.invalidArchive("Corrupt Central Directory entry at \(pos)")
            }

            let method = data.readUInt16LE(at: pos + 10)
            let compressedSize = Int(data.readUInt32LE(at: pos + 20))
            let uncompressedSize = Int(data.readUInt32LE(at: pos + 24))
            let nameLen = Int(data.readUInt16LE(at: pos + 28))
            let extraLen = Int(data.readUInt16LE(at: pos + 30))
            let commentLen = Int(data.readUInt16LE(at: pos + 32))
            let localOffset = Int(data.readUInt32LE(at: pos + 42))

            let nameStart = pos + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= cdEnd else {
                throw ZipArchiveError.invalidArchive("Entry name out of bounds")
            }

            let nameData = data[nameStart..<nameEnd]
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? ""

            if !name.hasSuffix("/") {
                entries.append(
                    Entry(
                        path: name,
                        compressionMethod: method,
                        compressedSize: compressedSize,
                        uncompressedSize: uncompressedSize,
                        localHeaderOffset: localOffset
                    )
                )
            }

            pos = nameEnd + extraLen + commentLen
        }

        return entries
    }

    private static func inflateRawDeflate(_ compressed: Data, path: String) throws -> Data {
        let dummyPointer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPointer.deallocate() }

        var stream = compression_stream(
            dst_ptr: dummyPointer,
            dst_size: 0,
            src_ptr: UnsafePointer(dummyPointer),
            src_size: 0,
            state: nil
        )

        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initStatus != COMPRESSION_STATUS_ERROR else {
            throw ZipArchiveError.decompressionFailed(path)
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var output = Data()

        try compressed.withUnsafeBytes { rawBuffer in
            guard let srcBase = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = srcBase
            stream.src_size = compressed.count

            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize

                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    output.append(dstBuffer, count: produced)
                }

                switch status {
                case COMPRESSION_STATUS_OK:
                    continue
                case COMPRESSION_STATUS_END:
                    return
                default:
                    throw ZipArchiveError.decompressionFailed(path)
                }
            }
        }

        return output
    }

    static func normalizePath(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        let components = decoded
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)

        var stack: [Substring] = []
        for part in components {
            if part == "." { continue }
            if part == ".." {
                if !stack.isEmpty { stack.removeLast() }
            } else {
                stack.append(part)
            }
        }
        return stack.joined(separator: "/").lowercased()
    }
}

// MARK: - Minimal Uncompressed ZIP Builder (for built-in sample EPUB)

enum SimpleZipWriter {
    struct FileItem {
        let path: String
        let data: Data
    }

    static func buildArchive(files: [FileItem]) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        for file in files {
            let nameData = Data(file.path.utf8)
            let crc = crc32(file.data)
            let size = UInt32(file.data.count)
            let localOffset = UInt32(archive.count)

            // Local File Header
            archive.appendUInt32LE(0x04034B50)
            archive.appendUInt16LE(20)
            archive.appendUInt16LE(0x0800) // UTF-8
            archive.appendUInt16LE(0)      // Stored
            archive.appendUInt16LE(0)
            archive.appendUInt16LE(0)
            archive.appendUInt32LE(crc)
            archive.appendUInt32LE(size)
            archive.appendUInt32LE(size)
            archive.appendUInt16LE(UInt16(nameData.count))
            archive.appendUInt16LE(0)
            archive.append(nameData)
            archive.append(file.data)

            // Central Directory Header
            centralDirectory.appendUInt32LE(0x02014B50)
            centralDirectory.appendUInt16LE(20)
            centralDirectory.appendUInt16LE(20)
            centralDirectory.appendUInt16LE(0x0800)
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt32LE(crc)
            centralDirectory.appendUInt32LE(size)
            centralDirectory.appendUInt32LE(size)
            centralDirectory.appendUInt16LE(UInt16(nameData.count))
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt16LE(0)
            centralDirectory.appendUInt32LE(0)
            centralDirectory.appendUInt32LE(localOffset)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of Central Directory
        archive.appendUInt32LE(0x06054B50)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(0)
        archive.appendUInt16LE(UInt16(files.count))
        archive.appendUInt16LE(UInt16(files.count))
        archive.appendUInt32LE(cdSize)
        archive.appendUInt32LE(cdOffset)
        archive.appendUInt16LE(0)

        return archive
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crcTable[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }
}

// MARK: - Little-Endian Binary Helpers

private extension Data {
    func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }

    mutating func appendUInt16LE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}

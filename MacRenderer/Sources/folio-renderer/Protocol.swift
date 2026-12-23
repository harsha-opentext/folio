import Foundation

/// Wire protocol shared with the Folio iOS app (v1).
///
/// Every frame, in both directions, is:
///   UInt32 big-endian headerLength | header JSON (UTF-8)
///   UInt32 big-endian payloadLength | payload bytes
///
/// Requests carry an empty payload. `sentence` responses carry
/// Int16 little-endian mono PCM in the payload; all other responses
/// carry an empty payload.

struct SentenceInput: Decodable, Sendable {
    let id: Int
    let text: String
    let endsParagraph: Bool?

    enum CodingKeys: String, CodingKey {
        case id, text, endsParagraph
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        text = try container.decode(String.self, forKey: .text)
        endsParagraph = try container.decodeIfPresent(Bool.self, forKey: .endsParagraph)
    }
}

struct RequestHeader: Decodable {
    let type: String
    let pairingCode: String?
    let clientName: String?
    let requestID: String?
    let bookTitle: String?
    let sentences: [SentenceInput]?
}

struct ResponseHeader: Encodable {
    var type: String
    var name: String? = nil
    var engine: String? = nil
    var version: Int? = nil
    var requestID: String? = nil
    var done: Int? = nil
    var total: Int? = nil
    var index: Int? = nil
    var sentenceID: Int? = nil
    var sampleRate: Int? = nil
    var message: String? = nil
}

struct Frame {
    let header: Data
    let payload: Data
}

enum FrameError: Error, CustomStringConvertible {
    case headerTooLarge(Int)
    case payloadTooLarge(Int)

    var description: String {
        switch self {
        case .headerTooLarge(let n): return "frame header too large (\(n) bytes)"
        case .payloadTooLarge(let n): return "frame payload too large (\(n) bytes)"
        }
    }
}

enum FrameCodec {
    /// A page of sentences is a few KB of JSON; 1 MiB is generous headroom
    /// and stops a broken/hostile client from making us buffer unboundedly.
    static let maxHeaderBytes = 1 << 20
    /// Requests should have no payload at all; allow some slack, not a flood.
    static let maxRequestPayloadBytes = 16 << 20

    static func encode(header: ResponseHeader, payload: Data = Data()) throws -> Data {
        let headerData = try JSONEncoder().encode(header)
        var data = Data(capacity: 8 + headerData.count + payload.count)
        appendBigEndian(UInt32(headerData.count), to: &data)
        data.append(headerData)
        appendBigEndian(UInt32(payload.count), to: &data)
        data.append(payload)
        return data
    }

    /// Pulls one complete frame out of `buffer` if present.
    /// Returns nil when more bytes are needed; throws on impossible lengths.
    static func extractFrame(from buffer: inout Data) throws -> Frame? {
        guard buffer.count >= 4 else { return nil }
        let headerLength = Int(readBigEndian(buffer, at: 0))
        guard headerLength <= maxHeaderBytes else {
            throw FrameError.headerTooLarge(headerLength)
        }
        guard buffer.count >= 4 + headerLength + 4 else { return nil }
        let payloadLength = Int(readBigEndian(buffer, at: 4 + headerLength))
        guard payloadLength <= maxRequestPayloadBytes else {
            throw FrameError.payloadTooLarge(payloadLength)
        }
        let total = 4 + headerLength + 4 + payloadLength
        guard buffer.count >= total else { return nil }

        let headerStart = buffer.startIndex + 4
        let header = Data(buffer[headerStart ..< headerStart + headerLength])
        let payloadStart = headerStart + headerLength + 4
        let payload = Data(buffer[payloadStart ..< payloadStart + payloadLength])
        buffer.removeSubrange(buffer.startIndex ..< buffer.startIndex + total)
        return Frame(header: header, payload: payload)
    }

    private static func appendBigEndian(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readBigEndian(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }
}

/// Float samples in [-1, 1] -> Int16 little-endian mono PCM payload.
func pcm16LittleEndianData(from samples: [Float]) -> Data {
    var data = Data(capacity: samples.count * 2)
    for sample in samples {
        let clamped = max(-1.0, min(1.0, sample))
        let value = Int16(clamped * 32767.0)
        var le = UInt16(bitPattern: value).littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    return data
}

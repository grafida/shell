// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// Protocol v1 (`protocol/v1.md` in the Grafida shell repository), shell side: a third implementation next to
/// `src/protocol.rs` and `Grafida\Shell\Frame\*`.
enum FrameProtocol {
    static let version = 1
    static let magic: [UInt8] = Array("GSF1".utf8)
    static let maxHeaderBytes = 1 << 20
    static let defaultMaxBodyBytes: UInt64 = 128 << 20
    /// 2^53 - 1: the largest integer every JSON implementation reads exactly.
    static let maxInt: UInt64 = (1 << 53) - 1
}

/// A header map: lower-case names, every value of one name in one array, in order.
typealias HeaderMap = [String: [String]]

struct ReadyInfo: Equatable, Sendable {
    var protocolVersion: Int
    var pid: Int
    var app: String?
    var version: String?
}

struct ShellRequest: Equatable, Sendable {
    var method: String
    var url: String
    var headers: HeaderMap = [:]
    var body = Data()
}

struct ShellResponse: Equatable, Sendable {
    var status: Int
    var headers: HeaderMap = [:]
    var body = Data()
}

enum Frame: Equatable, Sendable {
    case ready(ReadyInfo)
    case request(id: Int, ShellRequest)
    case response(id: Int, ShellResponse)
    case shutdown
}

/// The error codes of §4, as the fixtures and the logs spell them.
enum ProtocolError: String, Error, Equatable, Sendable {
    case truncated
    case badMagic = "bad_magic"
    case headerTooLarge = "header_too_large"
    case bodyTooLarge = "body_too_large"
    case badJSON = "bad_json"
    case badHeader = "bad_header"
    case unknownType = "unknown_type"
}

// MARK: - Header validation (§3)

enum FrameHeader {
    /// What a validated header describes, before its body is attached.
    enum Kind {
        case ready(ReadyInfo)
        case request(id: Int, method: String, url: String, headers: HeaderMap)
        case response(id: Int, status: Int, headers: HeaderMap)
        case shutdown

        var allowsBody: Bool {
            switch self {
            case .request, .response: return true
            case .ready, .shutdown: return false
            }
        }

        func frame(body: Data) -> Frame {
            switch self {
            case let .ready(info): return .ready(info)
            case let .request(id, method, url, headers):
                return .request(id: id, ShellRequest(method: method, url: url, headers: headers, body: body))
            case let .response(id, status, headers):
                return .response(id: id, ShellResponse(status: status, headers: headers, body: body))
            case .shutdown: return .shutdown
            }
        }
    }

    /// Steps 4 and 5 of the order of checks: JSON, then shape.
    static func decode(_ bytes: [UInt8]) throws -> Kind {
        let value: JSONValue

        do {
            value = try FrameJSON.parse(bytes)
        } catch {
            throw ProtocolError.badJSON
        }

        guard case let .object(members) = value, case let .string(type)? = members["type"] else {
            throw ProtocolError.badHeader
        }

        switch type {
        case "ready":
            return .ready(ReadyInfo(
                protocolVersion: try int(members, "protocol", min: 1),
                pid: try int(members, "pid", min: 0),
                app: try optionalString(members, "app"),
                version: try optionalString(members, "version")
            ))
        case "request":
            let method = try string(members, "method")

            guard !method.isEmpty, method.unicodeScalars.allSatisfy({ isTokenChar($0, lowercaseOnly: false) }) else {
                throw ProtocolError.badHeader
            }

            let url = try string(members, "url")

            guard !url.isEmpty else { throw ProtocolError.badHeader }

            return .request(id: try int(members, "id", min: 0), method: method, url: url, headers: try headerMap(members))
        case "response":
            return .response(
                id: try int(members, "id", min: 0),
                status: try int(members, "status", min: 100, max: 599),
                headers: try headerMap(members)
            )
        case "shutdown":
            return .shutdown
        default:
            throw ProtocolError.unknownType
        }
    }

    private static func isTokenChar(_ s: Unicode.Scalar, lowercaseOnly: Bool) -> Bool {
        switch s.value {
        case 0x30...0x39, 0x61...0x7A: return true
        case 0x41...0x5A: return !lowercaseOnly
        default: return "!#$%&'*+-.^_`|~".unicodeScalars.contains(s)
        }
    }

    private static func headerMap(_ members: [String: JSONValue]) throws -> HeaderMap {
        guard case let .object(raw)? = members["headers"] else { throw ProtocolError.badHeader }

        var map: HeaderMap = [:]

        for (name, values) in raw {
            guard !name.isEmpty, name.unicodeScalars.allSatisfy({ isTokenChar($0, lowercaseOnly: true) }) else {
                throw ProtocolError.badHeader
            }

            guard case let .array(items) = values, !items.isEmpty else { throw ProtocolError.badHeader }

            var list: [String] = []

            for item in items {
                guard case let .string(text) = item,
                      !text.unicodeScalars.contains(where: { $0.value == 0x0D || $0.value == 0x0A || $0.value == 0 })
                else {
                    throw ProtocolError.badHeader
                }

                list.append(text)
            }

            map[name] = list
        }

        return map
    }

    /// A JSON integer without fraction or exponent, in `min ... max` (default 2^53 - 1).
    private static func int(_ members: [String: JSONValue], _ key: String, min: Int, max: Int = Int(FrameProtocol.maxInt)) throws -> Int {
        guard case let .number(raw)? = members[key] else { throw ProtocolError.badHeader }

        let utf8 = Array(raw.utf8)

        // "-0" is a float in PHP and every negative is out of range anyway; fractions and exponents are not integers.
        guard !utf8.isEmpty, utf8.count <= 16, utf8.allSatisfy({ (0x30...0x39).contains($0) }), let value = Int(raw),
              value >= min, value <= max
        else {
            throw ProtocolError.badHeader
        }

        return value
    }

    private static func string(_ members: [String: JSONValue], _ key: String) throws -> String {
        guard case let .string(text)? = members[key] else { throw ProtocolError.badHeader }

        return text
    }

    private static func optionalString(_ members: [String: JSONValue], _ key: String) throws -> String? {
        guard let value = members[key] else { return nil }
        guard case let .string(text) = value else { throw ProtocolError.badHeader }

        return text
    }
}

// MARK: - Encoder

enum FrameEncoder {
    /// A complete frame: magic, header length, header, body length, body. The header is validated by decoding it again,
    /// so this side can never emit a frame a conforming receiver would reject.
    static func encode(_ frame: Frame) throws -> Data {
        let header = normalForm(frame)
        let json = Array(serialize(header).utf8)

        guard json.count <= FrameProtocol.maxHeaderBytes else { throw ProtocolError.headerTooLarge }

        _ = try FrameHeader.decode(json)

        let body: Data

        switch frame {
        case let .request(_, request): body = request.body
        case let .response(_, response): body = response.body
        case .ready, .shutdown: body = Data()
        }

        var out = Data(capacity: 16 + json.count + body.count)
        out.append(contentsOf: FrameProtocol.magic)
        out.append(contentsOf: littleEndianBytes(UInt64(json.count), width: 4))
        out.append(contentsOf: json)
        out.append(contentsOf: littleEndianBytes(UInt64(body.count), width: 8))
        out.append(body)

        return out
    }

    /// The header in normal form (§8): only the members the spec defines, optional ones only when set.
    static func normalForm(_ frame: Frame) -> JSONValue {
        func headers(_ map: HeaderMap) -> JSONValue {
            .object(map.mapValues { .array($0.map { .string($0) }) })
        }

        switch frame {
        case let .ready(info):
            var members: [String: JSONValue] = [
                "type": .string("ready"),
                "protocol": .number(String(info.protocolVersion)),
                "pid": .number(String(info.pid)),
            ]

            if let app = info.app { members["app"] = .string(app) }
            if let version = info.version { members["version"] = .string(version) }

            return .object(members)
        case let .request(id, request):
            return .object([
                "type": .string("request"),
                "id": .number(String(id)),
                "method": .string(request.method),
                "url": .string(request.url),
                "headers": headers(request.headers),
            ])
        case let .response(id, response):
            return .object([
                "type": .string("response"),
                "id": .number(String(id)),
                "status": .number(String(response.status)),
                "headers": headers(response.headers),
            ])
        case .shutdown:
            return .object(["type": .string("shutdown")])
        }
    }

    private static func littleEndianBytes(_ value: UInt64, width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
    }

    /// Compact JSON with sorted member names, strings written as raw UTF-8 with only the required escapes.
    static func serialize(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case let .bool(flag): return flag ? "true" : "false"
        case let .number(raw): return raw
        case let .string(text): return quote(text)
        case let .array(items): return "[" + items.map(serialize).joined(separator: ",") + "]"
        case let .object(members):
            return "{" + members.keys.sorted().map { quote($0) + ":" + serialize(members[$0]!) }.joined(separator: ",") + "}"
        }
    }

    private static func quote(_ text: String) -> String {
        var out = "\""

        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0..<0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }

        return out + "\""
    }
}

// MARK: - Incremental decoder (§2, §4)

/// Decodes a byte stream that arrives in pieces. `feed` appends, `next` returns the next complete frame (or nil when it
/// needs more bytes), `finish` is called at EOF. The first protocol error is sticky: the stream is out of sync, so it is
/// never scanned for another magic.
struct FrameDecoder {
    let maxBodyBytes: UInt64

    private enum State {
        case magic
        case headerLength
        case header(length: Int)
        case bodyLength(FrameHeader.Kind)
        case body(FrameHeader.Kind, length: Int)
    }

    private var buffer: [UInt8] = []
    private var position = 0
    private var discarded = 0
    private var state = State.magic
    private var failure: ProtocolError?

    init(maxBodyBytes: UInt64 = FrameProtocol.defaultMaxBodyBytes) {
        self.maxBodyBytes = maxBodyBytes
    }

    mutating func feed(_ bytes: some Sequence<UInt8>) {
        buffer.append(contentsOf: bytes)
    }

    private var available: Int { buffer.count - position }

    /// How many bytes of the stream have been consumed so far; right after `next()` returned a frame, the offset where
    /// that frame ends.
    var offset: Int { discarded + position }

    private mutating func take(_ count: Int) -> ArraySlice<UInt8> {
        let slice = buffer[position..<position + count]
        position += count

        return slice
    }

    private mutating func compact() {
        if position > 0 && position >= buffer.count / 2 {
            buffer.removeFirst(position)
            discarded += position
            position = 0
        }
    }

    private static func littleEndian(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        bytes.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
    }

    private mutating func fail(_ error: ProtocolError) -> ProtocolError {
        failure = error

        return error
    }

    /// The next complete frame, or nil if more bytes are needed.
    mutating func next() throws -> Frame? {
        if let failure { throw failure }

        while true {
            switch state {
            case .magic:
                guard available >= 4 else { return nil }
                guard Array(take(4)) == FrameProtocol.magic else { throw fail(.badMagic) }
                state = .headerLength
            case .headerLength:
                guard available >= 4 else { return nil }
                let length = Self.littleEndian(take(4))

                guard length <= UInt64(FrameProtocol.maxHeaderBytes) else { throw fail(.headerTooLarge) }

                state = .header(length: Int(length))
            case let .header(length):
                guard available >= length else { return nil }

                do {
                    state = .bodyLength(try FrameHeader.decode(Array(take(length))))
                } catch {
                    throw fail(error as? ProtocolError ?? .badHeader)
                }
            case let .bodyLength(kind):
                guard available >= 8 else { return nil }
                let length = Self.littleEndian(take(8))

                if length != 0 && !kind.allowsBody { throw fail(.badHeader) }
                if length > maxBodyBytes { throw fail(.bodyTooLarge) }

                if length == 0 {
                    state = .magic
                    compact()

                    return kind.frame(body: Data())
                }

                state = .body(kind, length: Int(length))
            case let .body(kind, length):
                guard available >= length else { return nil }
                let body = Data(take(length))
                state = .magic
                compact()

                return kind.frame(body: body)
            }
        }
    }

    /// Called when the stream ends: fine at a frame boundary, `truncated` anywhere else.
    mutating func finish() throws {
        if let failure { throw failure }

        if case .magic = state, available == 0 { return }

        throw fail(.truncated)
    }
}

// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import XCTest
@testable import GrafidaShellIOS

/// What the fixtures do not pin down: the encoder's output, the incremental decoder's edges, the session layer.
final class FrameCodecTests: XCTestCase {
    private func frame(_ json: String, body: [UInt8] = [], bodyLength: UInt64? = nil) -> Data {
        var data = Data(FrameProtocol.magic)
        let header = Array(json.utf8)
        data.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: header.count >> (8 * $0)) })
        data.append(contentsOf: header)
        let length = bodyLength ?? UInt64(body.count)
        data.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: length >> (8 * UInt64($0))) })
        data.append(contentsOf: body)

        return data
    }

    func testRequestEncodingIsExactAndSorted() throws {
        let request = ShellRequest(method: "POST", url: "shell://app/api/x?y=%2F ü", headers: ["b": ["2"], "a": ["1", "3"]], body: Data([1, 2, 3]))
        let bytes = try FrameEncoder.encode(.request(id: 7, request))
        let json = #"{"headers":{"a":["1","3"],"b":["2"]},"id":7,"method":"POST","type":"request","url":"shell://app/api/x?y=%2F ü"}"#
        var expected = Data(FrameProtocol.magic)
        expected.append(contentsOf: [UInt8(json.utf8.count), 0, 0, 0])
        expected.append(contentsOf: Array(json.utf8))
        expected.append(contentsOf: [3, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3])

        XCTAssertEqual(bytes, expected)
        XCTAssertEqual(try FrameEncoder.encode(.shutdown).count, 4 + 4 + #"{"type":"shutdown"}"#.count + 8)
    }

    func testEncoderRefusesWhatAReceiverWouldRefuse() {
        XCTAssertThrowsError(try FrameEncoder.encode(.request(id: 1, ShellRequest(method: "GET", url: "shell://app/", headers: ["X-Upper": ["a"]])))) {
            XCTAssertEqual($0 as? ProtocolError, .badHeader)
        }
        XCTAssertThrowsError(try FrameEncoder.encode(.request(id: 1, ShellRequest(method: "GET", url: "shell://app/", headers: ["x": ["a\r\nb: c"]])))) {
            XCTAssertEqual($0 as? ProtocolError, .badHeader)
        }
        XCTAssertThrowsError(try FrameEncoder.encode(.request(id: 1, ShellRequest(method: "GET", url: "shell://app/", headers: ["x": []])))) {
            XCTAssertEqual($0 as? ProtocolError, .badHeader)
        }
        XCTAssertThrowsError(try FrameEncoder.encode(.request(id: 1, ShellRequest(method: "", url: "shell://app/")))) {
            XCTAssertEqual($0 as? ProtocolError, .badHeader)
        }
        XCTAssertThrowsError(try FrameEncoder.encode(.request(id: 1 << 53, ShellRequest(method: "GET", url: "shell://app/")))) {
            XCTAssertEqual($0 as? ProtocolError, .badHeader)
        }
        XCTAssertThrowsError(try FrameEncoder.encode(.response(id: 1, ShellResponse(status: 600)))) {
            XCTAssertEqual($0 as? ProtocolError, .badHeader)
        }
    }

    func testBooleansAndIntegersAreToldApart() {
        for id in ["17.0", "1.7e1", "1E1", "-1", "-0", "9007199254740992", "\"17\"", "null", "true", "[]"] {
            let (frames, end) = decodeAll(frame(#"{"type":"request","id":\#(id),"method":"GET","url":"u","headers":{}}"#))
            XCTAssertEqual(end, "bad_header", id)
            XCTAssertTrue(frames.isEmpty, id)
        }

        let (frames, end) = decodeAll(frame(#"{"type":"request","id":9007199254740991,"method":"GET","url":"u","headers":{}}"#))
        XCTAssertEqual(end, "eof")
        XCTAssertEqual(frames.count, 1)
    }

    func testJSONStrictness() {
        for header in ["", " ", "{", "{}x", "[1]", "\"x\"", "{\"type\":\"shutdown\",}", "{'type':'shutdown'}",
                       "{\"type\":\"shutdown\"} {}", "{\"type\":\"sh\\ud800utdown\"}", "{\"type\":\"sh\\udc00\"}",
                       "{\"a\":01}", "{\"a\":.5}", "{\"a\":1.}", "{\"a\":\"\t\"}", "{\"a\":\"\\x\"}"] {
            let (_, end) = decodeAll(frame(header))

            XCTAssertTrue(end == "bad_json" || end == "bad_header", "\(header) -> \(end)")
        }

        XCTAssertEqual(decodeAll(frame("{\"type\":\"shutdown\"}")).end, "eof")
        XCTAssertEqual(decodeAll(frame("{\"type\":\"shutdown\"")).end, "bad_json")
        XCTAssertEqual(decodeAll(frame("{\"type\":\"shutdown\"}\u{FEFF}")).end, "bad_json", "a BOM or anything non-JSON after the value")
        XCTAssertEqual(decodeAll(frame("")).end, "bad_json")
        XCTAssertEqual(decodeAll(frame("{\"type\":\"sh\\u0075tdown\"}")).end, "eof", "\\u escapes equal raw characters")
        XCTAssertEqual(decodeAll(frame("{\"type\":\"\\ud83c\\udf89\"}")).end, "unknown_type", "a surrogate pair is one scalar")
    }

    func testNestingUpTo32IsAccepted() {
        var nested = "0"
        for _ in 0..<31 { nested = "[" + nested + "]" }

        let (frames, end) = decodeAll(frame("{\"type\":\"shutdown\",\"deep\":" + nested + "}"))
        XCTAssertEqual(end, "eof")
        XCTAssertEqual(frames, [.shutdown])
    }

    func testLimitsAreCheckedBeforeBytesAreRead() {
        // Header length above 1 MiB: refused from the four length bytes alone.
        var decoder = FrameDecoder()
        decoder.feed(Array("GSF1".utf8) + [0x01, 0x00, 0x10, 0x00])
        XCTAssertThrowsError(try decoder.next()) { XCTAssertEqual($0 as? ProtocolError, .headerTooLarge) }
        XCTAssertThrowsError(try decoder.next(), "the error is sticky") { XCTAssertEqual($0 as? ProtocolError, .headerTooLarge) }

        // Body length of 2^64 - 1: body_too_large without waiting for the body.
        decoder = FrameDecoder()
        decoder.feed(frame(#"{"type":"response","id":1,"status":200,"headers":{}}"#, bodyLength: UInt64.max))
        XCTAssertThrowsError(try decoder.next()) { XCTAssertEqual($0 as? ProtocolError, .bodyTooLarge) }

        // The configured limit applies.
        decoder = FrameDecoder(maxBodyBytes: 4)
        decoder.feed(frame(#"{"type":"response","id":1,"status":200,"headers":{}}"#, body: [1, 2, 3, 4, 5]))
        XCTAssertThrowsError(try decoder.next()) { XCTAssertEqual($0 as? ProtocolError, .bodyTooLarge) }

        decoder = FrameDecoder(maxBodyBytes: 4)
        decoder.feed(frame(#"{"type":"response","id":1,"status":200,"headers":{}}"#, body: [1, 2, 3, 4]))
        XCTAssertNotNil(try decoder.next())
    }

    func testTruncationAndBoundaries() throws {
        let one = frame(#"{"type":"shutdown"}"#)

        // EOF at a frame boundary is clean; anywhere else is truncated.
        for cut in 0..<one.count {
            var decoder = FrameDecoder()
            decoder.feed(one.prefix(cut))
            XCTAssertNil(try decoder.next(), "cut \(cut)")

            if cut == 0 {
                XCTAssertNoThrow(try decoder.finish())
            } else {
                XCTAssertThrowsError(try decoder.finish()) { XCTAssertEqual($0 as? ProtocolError, .truncated, "cut \(cut)") }
            }
        }

        var decoder = FrameDecoder()
        decoder.feed(one + one)
        XCTAssertNotNil(try decoder.next())
        XCTAssertEqual(decoder.offset, one.count)
        XCTAssertNotNil(try decoder.next())
        XCTAssertEqual(decoder.offset, 2 * one.count)
        XCTAssertNil(try decoder.next())
        XCTAssertNoThrow(try decoder.finish())
    }

    func testBinaryBodyOfEveryByteValueSurvives() throws {
        let body = Data((0..<256).map { UInt8($0) } + (0..<256).reversed().map { UInt8($0) })
        let request = ShellRequest(method: "PUT", url: "shell://app/x", headers: ["content-type": ["application/octet-stream"]], body: body)
        let (frames, end) = decodeAll(try FrameEncoder.encode(.request(id: 1, request)), chunk: 7)

        XCTAssertEqual(end, "eof")
        XCTAssertEqual(frames, [.request(id: 1, request)])
    }

    func testSessionRules() throws {
        var session = ShellSession()
        let ready = ReadyInfo(protocolVersion: 1, pid: 1, app: nil, version: nil)

        // Not ready yet: no request, and the first frame must be ready.
        XCTAssertThrowsError(try session.beginRequest())
        XCTAssertThrowsError(try session.receive(.shutdown)) { XCTAssertEqual($0 as? SessionError, .firstFrameNotReady("shutdown")) }

        session = ShellSession()
        XCTAssertThrowsError(try session.receive(.ready(ReadyInfo(protocolVersion: 2, pid: 1, app: nil, version: nil)))) {
            XCTAssertEqual($0 as? SessionError, .protocolMismatch(2))
        }

        session = ShellSession()
        XCTAssertEqual(try session.receive(.ready(ready)), .ready(ready))
        XCTAssertThrowsError(try session.receive(.ready(ready)), "a second ready")
        XCTAssertThrowsError(try session.receive(.response(id: 1, ShellResponse(status: 200)))) {
            XCTAssertEqual($0 as? SessionError, .unsolicitedResponse(id: 1))
        }

        let id = try session.beginRequest()
        XCTAssertEqual(id, 1)
        XCTAssertThrowsError(try session.beginRequest(), "one request in flight at a time")
        XCTAssertThrowsError(try session.receive(.response(id: 9, ShellResponse(status: 200)))) {
            XCTAssertEqual($0 as? SessionError, .wrongResponseID(expected: 1, got: 9))
        }

        session = ShellSession()
        _ = try session.receive(.ready(ready))
        _ = try session.beginRequest()
        XCTAssertEqual(try session.receive(.response(id: 1, ShellResponse(status: 204))), .response(id: 1, ShellResponse(status: 204)))
        XCTAssertEqual(try session.beginRequest(), 2, "ids increase")
        XCTAssertThrowsError(try session.receive(.request(id: 5, ShellRequest(method: "GET", url: "u"))), "a shell never receives a request")
        XCTAssertEqual(try session.receive(.shutdown), .shutdown)
    }
}

// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import XCTest
@testable import GrafidaShellIOS

/// Every wire-protocol conformance fixture (`protocol/v1.md` §8) against the Swift codec: decode, decode in small
/// chunks, and encode-decode round trip. A failing fixture is a question about which side is wrong, never a file to
/// regenerate.
final class FrameConformanceTests: XCTestCase {
    func testFixtureCountIsSubstantial() throws {
        let names = try TestData.fixtureNames()

        XCTAssertGreaterThan(names.count, 20)
        XCTAssertEqual(names.count, 97, "the vendored fixture set changed: update the expectation after reading why")
    }

    func testEveryFixtureDecodesWholeChunkedAndRoundTrips() throws {
        var checked = 0
        var failures: [String] = []

        for name in try TestData.fixtureNames() {
            let bytes = try Data(contentsOf: TestData.fixtures.appendingPathComponent(name + ".bin"))
            let expected = try FixtureExpectation(name: name)

            // The whole stream at once, then in pieces (1 byte only while it is cheap).
            var chunkSizes = [0, 3, 4093]
            if bytes.count <= 8192 { chunkSizes.append(1) }

            for chunk in chunkSizes {
                let (frames, end) = decodeAll(bytes, chunk: chunk)
                let label = "\(name) (chunk \(chunk))"

                if end != expected.end {
                    failures.append("\(label): end \(end), expected \(expected.end)")
                    continue
                }

                if frames.count != expected.frames.count {
                    failures.append("\(label): \(frames.count) frames, expected \(expected.frames.count)")
                    continue
                }

                for (index, (frame, want)) in zip(frames, expected.frames).enumerated() {
                    let got = FrameEncoder.normalForm(frame)

                    if got != want.header {
                        failures.append("\(label): frame \(index) header \(got) != \(want.header)")
                    }

                    let body = Self.body(of: frame)

                    if body.count != want.length || sha256Hex(body) != want.sha256 {
                        failures.append("\(label): frame \(index) body length/sha256 differ")
                    }

                    if let text = want.text, String(decoding: body, as: UTF8.self) != text {
                        failures.append("\(label): frame \(index) body text differs")
                    }

                    if let base64 = want.base64, body.base64EncodedString() != base64 {
                        failures.append("\(label): frame \(index) body base64 differs")
                    }
                }
            }

            // Round trip: encode each expected frame, decode the result, same frame back.
            let (frames, _) = decodeAll(bytes)

            for (index, frame) in frames.enumerated() {
                do {
                    let again = try FrameEncoder.encode(frame)
                    let (back, end) = decodeAll(again)

                    if end != "eof" || back != [frame] {
                        failures.append("\(name): frame \(index) did not survive encode and decode (end \(end))")
                    }
                } catch {
                    failures.append("\(name): frame \(index) could not be re-encoded: \(error)")
                }
            }

            checked += 1
        }

        XCTAssertEqual(failures, [], failures.joined(separator: "\n"))
        XCTAssertEqual(checked, 97)
    }

    private static func body(of frame: Frame) -> Data {
        switch frame {
        case let .request(_, request): return request.body
        case let .response(_, response): return response.body
        case .ready, .shutdown: return Data()
        }
    }
}

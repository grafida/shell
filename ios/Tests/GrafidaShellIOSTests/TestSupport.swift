// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import CryptoKit
import Foundation
import XCTest
@testable import GrafidaShellIOS

enum TestData {
    /// The shell's own wire-protocol fixtures (`protocol/fixtures/`), found from this source file. That works on the
    /// simulator and on the Mac, where the test process can read the checkout; it does not work on a device, which has no
    /// access to the source tree.
    static var fixtures: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // GrafidaShellIOSTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // the repository
            .appendingPathComponent("protocol/fixtures", isDirectory: true)
    }

    static func fixtureNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: fixtures.path)
            .filter { $0.hasSuffix(".json") }
            .map { String($0.dropLast(5)) }
            .sorted()
    }

    static func json(_ url: URL) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    }

    /// Appends one JSON line to the file named by `GRAFIDA_TIMINGS_FILE` (passed through `TEST_RUNNER_`), if any.
    static func record(_ line: [String: Any]) {
        guard let path = ProcessInfo.processInfo.environment["GRAFIDA_TIMINGS_FILE"],
              let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
        else { return }

        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            handle.write(Data("\n".utf8))
            try? handle.close()
        } else {
            try? (data + Data("\n".utf8)).write(to: URL(fileURLWithPath: path))
        }
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// A fixture's `.json`, read with Foundation (not with the code under test).
struct FixtureExpectation {
    struct ExpectedFrame {
        var header: JSONValue
        var length: Int
        var sha256: String
        var text: String?
        var base64: String?
    }

    var description: String
    var frames: [ExpectedFrame]
    var end: String

    init(name: String) throws {
        let object = try TestData.json(TestData.fixtures.appendingPathComponent(name + ".json")) as! [String: Any]

        description = object["description"] as! String
        end = object["end"] as! String
        frames = (object["frames"] as! [[String: Any]]).map { frame in
            let body = frame["body"] as! [String: Any]

            return ExpectedFrame(
                header: FixtureExpectation.convert(frame["header"]!),
                length: body["length"] as! Int,
                sha256: body["sha256"] as! String,
                text: body["text"] as? String,
                base64: body["base64"] as? String
            )
        }
    }

    /// Foundation's JSON value as ours; integers keep their decimal form.
    static func convert(_ value: Any) -> JSONValue {
        switch value {
        case is NSNull: return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return .number(number.stringValue)
        case let text as String: return .string(text)
        case let items as [Any]: return .array(items.map(convert))
        case let members as [String: Any]: return .object(members.mapValues(convert))
        default: fatalError("unexpected JSON value")
        }
    }
}

/// Runs a decoder over a whole stream, feeding it in pieces of `chunk` bytes (0 = all at once).
/// Returns every frame decoded and the end: `eof` or the error code.
func decodeAll(_ bytes: Data, chunk: Int = 0, maxBodyBytes: UInt64 = FrameProtocol.defaultMaxBodyBytes) -> (frames: [Frame], end: String) {
    var decoder = FrameDecoder(maxBodyBytes: maxBodyBytes)
    var frames: [Frame] = []
    let step = chunk == 0 ? max(bytes.count, 1) : chunk
    var index = bytes.startIndex

    do {
        while index < bytes.endIndex {
            let upper = min(index + step, bytes.endIndex)
            decoder.feed(bytes[index..<upper])
            index = upper

            while let frame = try decoder.next() {
                frames.append(frame)
            }
        }

        try decoder.finish()

        return (frames, "eof")
    } catch {
        return (frames, (error as? ProtocolError)?.rawValue ?? "other:\(error)")
    }
}

/// The values a test app's `shell.json` gives the process-wide policy; every test that needs the scheme, the no-store paths
/// or the deep-link scheme starts from this.
enum TestConfig {
    static func apply() {
        ShellPolicy.configure(scheme: "shell", noStorePaths: ["/api/"], startPath: "/")
        DeepLinks.configure(schemes: ["myapp"])
    }
}

class ConfiguredTestCase: XCTestCase {
    override func setUp() {
        super.setUp()
        TestConfig.apply()
    }
}

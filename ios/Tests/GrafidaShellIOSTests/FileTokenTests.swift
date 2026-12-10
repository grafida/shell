// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import UniformTypeIdentifiers
import XCTest
@testable import GrafidaShellIOS

final class FileTokenTests: XCTestCase {
    func testATokenResolvesInItsOwnSessionOnly() {
        let first = TokenStore()
        let token = first.issue(path: "/tmp/a.png")

        XCTAssertEqual(try? first.resolve(token).get(), "/tmp/a.png")
        XCTAssertEqual(token.count, 16 + 1 + 32)

        XCTAssertEqual(TokenStore().resolve(token), .failure(.stale))
    }

    func testForgedTokensAreUnknown() {
        let store = TokenStore()
        let real = store.issue(path: "/x")
        let session = String(real.prefix(16))

        for forged in ["", "x", "/etc/passwd", "\(session)-\(String(repeating: "0", count: 32))", String(real.dropLast())] {
            XCTAssertEqual(store.resolve(forged), .failure(.unknown), forged)
        }
    }

    func testTheRewriteDropsAPathFromThePageAndResolvesTheToken() {
        let store = TokenStore()
        let token = store.issue(path: "/tmp/picked/ab/pic.png")

        // No token: a path header the page made up is dropped.
        var result = FileHeaders.rewrite(["x-shell-file-path": ["/etc/shadow"], "accept": ["*/*"]], store: store)
        XCTAssertEqual(try? result.get(), ["accept": ["*/*"]])

        // A good token: the path header is the shell's, the token header is gone, the other headers stay.
        result = FileHeaders.rewrite(["x-shell-file": [token], "x-shell-file-path": ["/etc/shadow"], "accept": ["*/*"]], store: store)
        XCTAssertEqual(try? result.get(), ["x-shell-file-path": ["/tmp/picked/ab/pic.png"], "accept": ["*/*"]])
    }

    func testTheRewriteRefusesBadTokens() {
        let store = TokenStore()
        let good = store.issue(path: "/tmp/a")
        let stale = TokenStore().issue(path: "/tmp/b")

        let cases: [(HeaderMap, String)] = [
            (["x-shell-file": ["forged"]], "unknown_file_token"),
            (["x-shell-file": [stale]], "stale_file_token"),
            (["x-shell-file": [good, good]], "bad_file_token"),
            (["x-shell-file": []], "bad_file_token"),
        ]

        for (headers, code) in cases {
            XCTAssertEqual(FileHeaders.rewrite(headers, store: store), .failure(FileHeaders.Rejection(code: code)), code)
        }

        let unsafe = store.issue(path: "/tmp/a\r\nx-evil: 1")
        XCTAssertEqual(FileHeaders.rewrite(["x-shell-file": [unsafe]], store: store), .failure(FileHeaders.Rejection(code: "unsupported_path")))
    }

    func testExtensionsBecomeContentTypes() {
        XCTAssertEqual(FilePicker.contentTypes(forExtensions: [".pdf", "png"]), [.pdf, .png])
        XCTAssertEqual(FilePicker.contentTypes(forExtensions: []), [.item])
        XCTAssertEqual(FilePicker.contentTypes(forExtensions: ["", "."]), [.item])
    }

    func testPickedCopiesLandInTheirOwnDirectoryUnderTheirOwnName() {
        let root = URL(fileURLWithPath: "/tmp/root")
        let one = FilePicker.destination(for: URL(fileURLWithPath: "/somewhere/report.pdf"), in: root)
        let two = FilePicker.destination(for: URL(fileURLWithPath: "/elsewhere/report.pdf"), in: root)

        XCTAssertEqual(one.lastPathComponent, "report.pdf")
        XCTAssertEqual(one.deletingLastPathComponent().deletingLastPathComponent().path, root.path)
        XCTAssertNotEqual(one, two)
    }

    func testFilterExtensionsParsing() {
        XCTAssertEqual(NativeEndpoints.filterExtensions([:]), [])
        XCTAssertEqual(NativeEndpoints.filterExtensions(["filters": [["name": "A", "extensions": ["a", "b"]], ["name": "B", "extensions": ["c"]]]]), ["a", "b", "c"])
        XCTAssertNil(NativeEndpoints.filterExtensions(["filters": "x"]))
    }
}

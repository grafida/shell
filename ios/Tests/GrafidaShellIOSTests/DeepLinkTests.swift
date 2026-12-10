// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import XCTest
@testable import GrafidaShellIOS

final class DeepLinkTests: ConfiguredTestCase {
    func testAcceptsOnlyTheAppsScheme() {
        XCTAssertEqual(DeepLinks.accept("myapp://item/1"), "myapp://item/1")
        XCTAssertEqual(DeepLinks.accept("MyApp://item/1"), "MyApp://item/1")
        XCTAssertEqual(DeepLinks.accept("myapp:item/1"), "myapp:item/1")

        for refused in ["https://example.com/", "javascript:alert(1)", "shell://app/", "file:///etc/passwd", "myapp", "myapp:", "", "://x"] {
            XCTAssertNil(DeepLinks.accept(refused), refused)
        }
    }

    func testRefusesWhitespaceControlCharactersAndLongURLs() {
        XCTAssertNil(DeepLinks.accept("myapp://item/1 2"))
        XCTAssertNil(DeepLinks.accept("myapp://item/1\n"))
        XCTAssertNil(DeepLinks.accept("myapp://item/\u{0}1"))
        XCTAssertNil(DeepLinks.accept("myapp://item/1\u{2028}"))

        let limit = DeepLinks.maxURLBytes
        let fits = "myapp://" + String(repeating: "a", count: limit - 8)
        XCTAssertEqual(fits.utf8.count, limit)
        XCTAssertEqual(DeepLinks.accept(fits), fits)
        XCTAssertNil(DeepLinks.accept(fits + "a"))
    }

    func testDispatchScriptCarriesTheURLAsJSON() {
        let script = DeepLinks.dispatchScript(for: "myapp://item/7?import=x")

        XCTAssertTrue(script.hasPrefix("window.dispatchEvent(new CustomEvent('shell:open-url', {detail: {"))
        XCTAssertTrue(script.contains("\"url\""))
        XCTAssertTrue(script.contains("myapp:\\/\\/item\\/7?import=x") || script.contains("myapp://item/7?import=x"))
    }

    func testQueueDrainsOldestFirstAndKeepsTheNewestSixteen() {
        let queue = OpenURLQueue()

        for number in 1...20 {
            queue.push("myapp://item/\(number)")
        }

        let drained = queue.drain()

        XCTAssertEqual(drained.count, DeepLinks.queueCap)
        XCTAssertEqual(drained.first, "myapp://item/5")
        XCTAssertEqual(drained.last, "myapp://item/20")
        XCTAssertEqual(queue.drain(), [])
    }
}

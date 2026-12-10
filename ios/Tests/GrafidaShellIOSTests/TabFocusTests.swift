// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

@testable import GrafidaShellIOS
import WebKit
import XCTest

final class TabFocusTests: XCTestCase {
    /// The host's web view lets Tab reach links and buttons (WebKit's tabs-to-links preference, macOS-only in the header).
    func testTabReachesLinksAndButtons() {
        let preferences = WKWebViewConfiguration().preferences

        XCTAssertEqual(preferences.value(forKey: "tabFocusesLinks") as? Bool, false, "WebKit's default changed")
        XCTAssertTrue(HostViewController.letTabReachLinks(preferences))
        XCTAssertEqual(preferences.value(forKey: "tabFocusesLinks") as? Bool, true)
    }
}

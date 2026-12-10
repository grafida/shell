// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import UserNotifications
import XCTest
@testable import GrafidaShellIOS

final class NotificationRulesTests: ConfiguredTestCase {
    func testAuthorizationStatusMapping() {
        XCTAssertEqual(NotificationRules.permission(for: .authorized), .granted)
        XCTAssertEqual(NotificationRules.permission(for: .provisional), .granted)
        XCTAssertEqual(NotificationRules.permission(for: .ephemeral), .granted)
        XCTAssertEqual(NotificationRules.permission(for: .denied), .denied)
        XCTAssertEqual(NotificationRules.permission(for: .notDetermined), .prompt)
    }

    func testNotifyAsksFirstWhenTheUserHasNotAnswered() {
        XCTAssertEqual(NotificationRules.showStep(for: .granted), .show)
        XCTAssertEqual(NotificationRules.showStep(for: .prompt), .askFirst)
        XCTAssertEqual(NotificationRules.showStep(for: .denied), .refuse)
        XCTAssertEqual(NotificationRules.showStep(for: .unsupported), .refuse)
    }

    func testStatusJSONShapes() {
        let granted = NotificationRules.statusJSON(.granted)
        XCTAssertEqual(granted["supported"] as? Bool, true)
        XCTAssertEqual(granted["permission"] as? String, "granted")

        let unsupported = NotificationRules.statusJSON(.unsupported)
        XCTAssertEqual(unsupported["supported"] as? Bool, false)
        XCTAssertEqual(unsupported["clicks"] as? Bool, false)
        XCTAssertEqual(unsupported["reason"] as? String, "unavailable")
    }

    func testTitlesAreOneLineOfPlainText() {
        XCTAssertEqual(NotificationRules.cleanTitle("A\nB\tC"), "A B C")
        XCTAssertEqual(NotificationRules.cleanTitle("  x  "), "x")
        XCTAssertNil(NotificationRules.cleanTitle("\u{0}"))
        XCTAssertNil(NotificationRules.cleanTitle(""))
        XCTAssertEqual(NotificationRules.cleanTitle("Καλημέρα"), "Καλημέρα")
        XCTAssertEqual(NotificationRules.cleanTitle("a\u{202E}b\u{2066}c"), "abc")
    }

    func testBodiesKeepLineBreaksAndNothingElse() {
        XCTAssertEqual(NotificationRules.cleanBody("a\r\nb\rc"), "a\nb\nc")
        XCTAssertEqual(NotificationRules.cleanBody("a\u{7}b"), "a b")
        XCTAssertEqual(NotificationRules.cleanBody("a\n\n\n\nb"), "a\n\nb")
        XCTAssertEqual(NotificationRules.cleanBody("a\u{2028}b\u{2029}c"), "a\nb\nc")
        XCTAssertEqual(NotificationRules.cleanBody("end \n\n"), "end")
        let keep = "\u{1F468}\u{200D}\u{1F469} \u{2764}\u{FE0F}"
        XCTAssertEqual(NotificationRules.cleanBody(keep), keep)
    }

    func testLongTextIsCutOnACharacterBoundary() {
        let cut = NotificationRules.truncate(String(repeating: "é", count: 250), to: 200)
        XCTAssertEqual(cut.count, 200)
        XCTAssertTrue(cut.hasSuffix("\u{2026}"))
        XCTAssertEqual(NotificationRules.truncate("short", to: 200), "short")
    }

    func testPrepareProducesAnIdAndCleansTheText() {
        guard case let .success(prepared) = NotificationRules.prepare(["title": " Hi\n", "body": "x\r\ny", "url": "myapp://item/1"]) else {
            return XCTFail("a valid notification was refused")
        }

        XCTAssertEqual(prepared.title, "Hi")
        XCTAssertEqual(prepared.body, "x\ny")
        XCTAssertEqual(prepared.url, "myapp://item/1")
        XCTAssertEqual(prepared.id.count, 16)
    }

    func testTheRateLimiterAdmitsThirtyInAMinute() {
        var limiter = NotificationRateLimiter()
        let start = Date(timeIntervalSince1970: 5_000_000)

        for _ in 0..<30 { XCTAssertTrue(limiter.admit(at: start)) }

        XCTAssertFalse(limiter.admit(at: start.addingTimeInterval(59)))
        XCTAssertTrue(limiter.admit(at: start.addingTimeInterval(60)))
    }
}

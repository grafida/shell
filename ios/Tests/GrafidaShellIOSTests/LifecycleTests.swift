// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import XCTest
@testable import GrafidaShellIOS

final class LifecycleTests: XCTestCase {
    func testAtMostThreeRestartsInAMinute() {
        var policy = RestartPolicy()
        let start = Date(timeIntervalSince1970: 1_000_000)

        XCTAssertTrue(policy.allowRestart(at: start))
        XCTAssertTrue(policy.allowRestart(at: start.addingTimeInterval(1)))
        XCTAssertTrue(policy.allowRestart(at: start.addingTimeInterval(2)))
        XCTAssertFalse(policy.allowRestart(at: start.addingTimeInterval(3)))
        XCTAssertFalse(policy.allowRestart(at: start.addingTimeInterval(59.9)))
    }

    func testTheWindowSlides() {
        var policy = RestartPolicy()
        let start = Date(timeIntervalSince1970: 1_000_000)

        for offset in [0.0, 10, 20] { XCTAssertTrue(policy.allowRestart(at: start.addingTimeInterval(offset))) }

        XCTAssertFalse(policy.allowRestart(at: start.addingTimeInterval(30)))
        // The first restart is 60 s old now, so one slot is free again.
        XCTAssertTrue(policy.allowRestart(at: start.addingTimeInterval(60)))
        XCTAssertFalse(policy.allowRestart(at: start.addingTimeInterval(61)))
    }

    func testTryAgainStartsTheHistoryAfresh() {
        var policy = RestartPolicy(maxRestarts: 1, window: 60)
        let now = Date()

        XCTAssertTrue(policy.allowRestart(at: now))
        XCTAssertFalse(policy.allowRestart(at: now))
        policy.reset()
        XCTAssertTrue(policy.allowRestart(at: now))
    }

    func testEndingABackgroundTaskTwiceIsHarmless() {
        let task = BackgroundTask.begin("test")
        task.end()
        task.end()
    }
}

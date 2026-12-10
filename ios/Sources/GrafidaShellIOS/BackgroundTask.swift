// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import UIKit

/// Keeps the app running for a while after it goes to the background, so a request the worker is answering can finish. `end()` is
/// idempotent; the system's expiration handler ends it too. Main thread.
final class BackgroundTask {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    static func begin(_ name: String) -> BackgroundTask {
        let task = BackgroundTask()

        task.identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak task] in
            fputs("[host] background time expired for \(name)\n", stderr)
            task?.end()
        }

        return task
    }

    func end() {
        guard identifier != .invalid else { return }

        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

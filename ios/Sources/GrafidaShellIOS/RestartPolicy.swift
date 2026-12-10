// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// When a worker that died after `ready` is started again: at most `maxRestarts` in `window` seconds (`shell.json`:
/// `worker.restart`), after that the native error view takes over. Pure, with the clock passed in.
struct RestartPolicy {
    let maxRestarts: Int
    let window: TimeInterval
    private var restarts: [Date] = []

    init(maxRestarts: Int = 3, window: TimeInterval = 60) {
        self.maxRestarts = maxRestarts
        self.window = window
    }

    /// Whether a restart is allowed at `now`; when it is, it is counted.
    mutating func allowRestart(at now: Date) -> Bool {
        restarts.removeAll { now.timeIntervalSince($0) >= window }

        guard restarts.count < maxRestarts else { return false }

        restarts.append(now)

        return true
    }

    /// The user asked to try again: the history starts afresh.
    mutating func reset() {
        restarts = []
    }
}

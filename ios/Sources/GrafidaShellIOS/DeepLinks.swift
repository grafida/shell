// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// Deep links (`myapp://...`), after the Rust shell's `deeplink.rs`. **A deep link is untrusted input**: any web page can
/// make the system open one. The host checks only the scheme and the size and hands the URL on unchanged; what it means is the
/// page's business.
enum DeepLinks {
    /// `shell.json`: `deepLinks.schemes`. Empty (no deep links) until `configure` runs.
    nonisolated(unsafe) private(set) static var schemes: [String] = []

    static func configure(schemes: [String]) {
        self.schemes = schemes.map { $0.lowercased() }
    }

    /// The longest URL passed on.
    static let maxURLBytes = 2048

    /// URLs waiting for the page; the oldest is dropped beyond this.
    static let queueCap = 16

    /// `url` as the host will hand it on, or nil when it is not a URL of one of `schemes`: longer than `maxURLBytes`, holding a
    /// control character or whitespace, or of another scheme. The URL itself is returned unchanged.
    static func accept(_ url: String, schemes: [String] = DeepLinks.schemes) -> String? {
        if url.utf8.count > maxURLBytes { return nil }

        for scalar in url.unicodeScalars where scalar.properties.generalCategory == .control || scalar.properties.isWhitespace {
            return nil
        }

        guard let colon = url.firstIndex(of: ":") else { return nil }

        let rest = url[url.index(after: colon)...]

        if rest.isEmpty { return nil }

        return schemes.contains(url[..<colon].lowercased()) ? url : nil
    }

    /// The script that tells the page a URL has been queued: a `shell:open-url` event on `window` with `detail: {url}`. The page
    /// drains the queue (`GrafidaShell.onOpenUrl`); the event is a nudge, so a URL is handled once however many ways it travels.
    static func dispatchScript(for url: String) -> String {
        let detail = (try? JSONSerialization.data(withJSONObject: ["url": url])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"

        return "window.dispatchEvent(new CustomEvent('shell:open-url', {detail: \(detail)}));"
    }
}

// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation
import UserNotifications

/// What the page may ask the system to show, after the Rust shell's `notify.rs`: pure rules, no UIKit.
enum NotificationRules {
    static let maxTitleCharacters = 200
    static let maxBodyCharacters = 1000
    static let rateLimit = 30
    static let rateWindow: TimeInterval = 60

    /// A notification as the platform shows it: already validated and cleaned.
    struct Prepared: Equatable {
        let id: String
        let title: String
        let body: String
        let url: String?
    }

    /// The page-facing permission (`javascript.md`, "Notifications").
    enum Permission: String {
        case granted, denied, prompt, unsupported
    }

    static func permission(for status: UNAuthorizationStatus) -> Permission {
        switch status {
        case .authorized, .provisional, .ephemeral: return .granted
        case .denied: return .denied
        case .notDetermined: return .prompt
        @unknown default: return .denied
        }
    }

    /// What `POST /_native/notify` does for each permission, as the desktop shell's `notify.rs` does on macOS: show it, show the
    /// system prompt first and then show it only if the user allowed it, or refuse (`notifications_denied`).
    enum ShowStep: Equatable {
        case show
        case askFirst
        case refuse
    }

    static func showStep(for permission: Permission) -> ShowStep {
        switch permission {
        case .granted: return .show
        case .prompt: return .askFirst
        case .denied, .unsupported: return .refuse
        }
    }

    /// The body of `GET /_native/notifications` and `POST /_native/notifications/permission`.
    static func statusJSON(_ permission: Permission) -> [String: Any] {
        let supported = permission != .unsupported

        return [
            "supported": supported,
            "permission": permission.rawValue,
            "reason": supported ? NSNull() : "unavailable",
            "clicks": supported,
        ]
    }

    /// The `error` code of a refused request.
    struct Rejection: Error, Equatable {
        let code: String
        init(_ code: String) { self.code = code }
    }

    /// A `POST notify` body as a `Prepared`, or the error code (`bad_request`, `unsupported_url`).
    static func prepare(_ body: [String: Any], id: String = ShellRandom.hex(bytes: 8)) -> Result<Prepared, Rejection> {
        guard let rawTitle = body["title"] as? String, let title = cleanTitle(rawTitle) else { return .failure(Rejection("bad_request")) }

        let text: String

        switch body["body"] {
        case nil, is NSNull: text = ""
        case let string as String: text = truncate(cleanBody(string), to: maxBodyCharacters)
        default: return .failure(Rejection("bad_request"))
        }

        let url: String?

        switch body["url"] {
        case nil, is NSNull: url = nil
        case let string as String:
            guard let accepted = DeepLinks.accept(string) else { return .failure(Rejection("unsupported_url")) }
            url = accepted
        default: return .failure(Rejection("bad_request"))
        }

        return .success(Prepared(id: id, title: truncate(title, to: maxTitleCharacters), body: text, url: url))
    }

    private static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
        (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control
    }

    /// One line of plain text: control characters are spaces, bidi controls go, runs of whitespace collapse, the ends are trimmed. Nil when
    /// nothing is left.
    static func cleanTitle(_ raw: String) -> String? {
        var spaced = String.UnicodeScalarView()

        for scalar in raw.unicodeScalars where !isBidiControl(scalar) {
            spaced.append(isControl(scalar) ? " " : scalar)
        }

        let title = String(spaced).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")

        return title.isEmpty ? nil : title
    }

    /// Plain text with line breaks: CRLF, CR, U+2028 and U+2029 become LF, any other control character a space, the end is trimmed and at most
    /// two line breaks in a row are kept.
    static func cleanBody(_ raw: String) -> String {
        let unified = raw.replacingOccurrences(of: "\r\n", with: "\n")
        var out = String.UnicodeScalarView()
        var breaks = 0

        for scalar in unified.unicodeScalars where !isBidiControl(scalar) {
            if scalar == "\n" || scalar == "\r" || scalar.value == 0x2028 || scalar.value == 0x2029 {
                breaks += 1

                if breaks <= 2 { out.append("\n") }

                continue
            }

            breaks = 0
            out.append(isControl(scalar) ? " " : scalar)
        }

        var text = String(out)

        while let last = text.last, last.isWhitespace { text.removeLast() }

        return text
    }

    /// At most `limit` characters; a longer text is cut to `limit - 1` characters and ends in an ellipsis.
    static func truncate(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }

        return String(text.prefix(limit - 1)) + "\u{2026}"
    }
}

/// At most `NotificationRules.rateLimit` notifications in `NotificationRules.rateWindow` seconds.
struct NotificationRateLimiter {
    private var sent: [Date] = []

    mutating func admit(at now: Date) -> Bool {
        sent.removeAll { now.timeIntervalSince($0) >= NotificationRules.rateWindow }

        guard sent.count < NotificationRules.rateLimit else { return false }

        sent.append(now)

        return true
    }
}

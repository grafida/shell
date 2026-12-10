// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// What the native endpoints need from the platform.
protocol NativeHost: AnyObject {
    /// The web engine's version, for `GET /_native/info`.
    func webViewVersion() -> String
    /// Hands an http(s) URL to the system; `completion` says whether it was accepted. Called on the main thread.
    func open(url: String, completion: @escaping (Bool) -> Void)
    /// Notifications (`NotificationService`); the completions are called on the main thread.
    func notificationStatus(completion: @escaping (NotificationRules.Permission) -> Void)
    func requestNotificationPermission(completion: @escaping (NotificationRules.Permission) -> Void)
    func admitNotification() -> Bool
    /// The file picker; `extensions` are the filters' extensions, flattened. The completion is called on the main thread.
    func pickFiles(extensions: [String], multiple: Bool, completion: @escaping (FilePicker.Result) -> Void)
    func showNotification(_ notification: NotificationRules.Prepared, completion: @escaping (Result<Void, NotificationService.Refusal>) -> Void)
}

/// URLs waiting for the SPA (`POST /_native/open-urls` drains it, oldest first). Deep links and notification clicks fill it; it
/// keeps the newest `DeepLinks.queueCap`, and a URL that arrives before the page exists waits here.
final class OpenURLQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [String] = []

    func push(_ url: String) {
        lock.lock()
        defer { lock.unlock() }

        if urls.count >= DeepLinks.queueCap {
            urls.removeFirst()
        }

        urls.append(url)
    }

    func drain() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let drained = urls
        urls = []

        return drained
    }
}

/// `/_native/*`, answered by the shell itself (the Rust shell's `native.rs`): same methods, success JSON and error
/// codes, so `shell.js` behaves as under the desktop shell. The set: info, open-url, open-urls and the notification endpoints.
/// Everything else the desktop shell has (dialogs,
/// reveal, window, quit, clipboard) is `404 not_supported`, which `shell.js` turns into a `ShellError`.
struct NativeEndpoints {
    let host: NativeHost
    let queue: OpenURLQueue
    let shellVersion: String
    var tokens = TokenStore()
    /// `shell.json`: the presence of `notifications`. Without it the three notification endpoints are `404 not_found`, as on
    /// the desktop.
    var notificationsEnabled = true

    private static let notificationEndpoints: Set<String> = ["notifications", "notifications/permission", "notify"]

    /// Endpoints the desktop shell answers that this platform does not.
    static let unavailable: Set<String> = [
        "dialog/select-folder", "dialog/save-file", "reveal", "window/theme", "window/title", "quit",
    ]

    /// The method an endpoint takes, or nil when it does not exist at all.
    static func expectedMethod(_ endpoint: String) -> String? {
        switch endpoint {
        case "info", "notifications": return "GET"
        case "open-urls", "open-url", "notifications/permission", "notify", "dialog/open-file": return "POST"
        #if DEBUG
        case "debug/issue-file": return "POST"
        #endif
        default: return nil
        }
    }

    /// `completion` is called exactly once: on the main thread for `open-url` and the notification endpoints, synchronously otherwise.
    func handle(method: String, endpoint: String, body: Data, completion: @escaping (ShellResponse) -> Void) {
        guard let expected = Self.expectedMethod(endpoint), notificationsEnabled || !Self.notificationEndpoints.contains(endpoint) else {
            if Self.unavailable.contains(endpoint) {
                completion(ShellPolicy.errorResponse(status: 404, code: "not_supported"))
            } else {
                completion(ShellPolicy.errorResponse(status: 404, code: "not_found"))
            }

            return
        }

        guard method.uppercased() == expected else {
            var response = ShellPolicy.errorResponse(status: 405, code: "method_not_allowed")
            response.headers["allow"] = [expected]
            completion(response)

            return
        }

        var parsed: [String: Any] = [:]

        if expected == "POST" {
            if let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
                parsed = object
            } else if !body.isEmpty {
                completion(ShellPolicy.errorResponse(status: 400, code: "bad_request"))

                return
            }
        }

        switch endpoint {
        case "info":
            completion(ShellPolicy.jsonResponse(status: 200, [
                "shell": shellVersion,
                "protocol": FrameProtocol.version,
                "platform": "ios",
                "arch": "arm64",
                "webview": host.webViewVersion(),
            ]))

        case "open-urls":
            completion(ShellPolicy.jsonResponse(status: 200, ["urls": queue.drain()]))

        case "notifications":
            DispatchQueue.main.async {
                host.notificationStatus { completion(ShellPolicy.jsonResponse(status: 200, NotificationRules.statusJSON($0))) }
            }

        case "notifications/permission":
            DispatchQueue.main.async {
                host.requestNotificationPermission { completion(ShellPolicy.jsonResponse(status: 200, NotificationRules.statusJSON($0))) }
            }

        case "notify":
            let prepared: NotificationRules.Prepared

            switch NotificationRules.prepare(parsed) {
            case let .success(value): prepared = value
            case let .failure(rejection):
                completion(ShellPolicy.errorResponse(status: 400, code: rejection.code))

                return
            }

            DispatchQueue.main.async {
                guard host.admitNotification() else {
                    completion(ShellPolicy.errorResponse(status: 429, code: "too_many_notifications"))

                    return
                }

                host.showNotification(prepared) { result in
                    switch result {
                    case .success: completion(ShellPolicy.jsonResponse(status: 200, ["id": prepared.id]))
                    case .failure(.denied): completion(ShellPolicy.errorResponse(status: 403, code: "notifications_denied"))
                    case let .failure(.failed(message)): completion(ShellPolicy.errorResponse(status: 500, code: "notify_failed", detail: message))
                    }
                }
            }

        case "dialog/open-file":
            guard let extensions = Self.filterExtensions(parsed) else {
                completion(ShellPolicy.errorResponse(status: 400, code: "bad_request"))

                return
            }

            let multiple = parsed["multiple"] as? Bool ?? false

            DispatchQueue.main.async {
                host.pickFiles(extensions: extensions, multiple: multiple) { result in
                    switch result {
                    case .busy:
                        completion(ShellPolicy.errorResponse(status: 409, code: "dialog_busy"))
                    case .cancelled:
                        completion(ShellPolicy.jsonResponse(status: 200, ["cancelled": true]))
                    case let .failed(message):
                        completion(ShellPolicy.errorResponse(status: 500, code: "dialog_failed", detail: message))
                    case let .picked(urls):
                        completion(ShellPolicy.jsonResponse(status: 200, ["files": urls.map { self.entry(for: $0) }]))
                    }
                }
            }

        #if DEBUG
        case "debug/issue-file":
            // A stand-in for a pick, so a file token can be tried without a person: writes `content` to a file called `name` in a fresh
            // directory of the app's tmp dir and answers its token.
            let name = (parsed["name"] as? String).map { ($0 as NSString).lastPathComponent } ?? "debug.txt"
            let target = FilePicker.destination(for: URL(fileURLWithPath: "/" + name), in: FilePicker.pickedRoot)

            do {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data((parsed["content"] as? String ?? "").utf8).write(to: target)
                completion(ShellPolicy.jsonResponse(status: 200, ["token": tokens.issue(path: target.path)]))
            } catch {
                completion(ShellPolicy.errorResponse(status: 500, code: "debug_failed", detail: "\(error)"))
            }
        #endif

        case "open-url":
            let url = parsed["url"] as? String ?? ""
            let lower = url.lowercased()

            guard lower.hasPrefix("http://") || lower.hasPrefix("https://"), let external = ShellPolicy.externalURL(url) else {
                completion(ShellPolicy.errorResponse(status: 400, code: "unsupported_url"))

                return
            }

            DispatchQueue.main.async {
                host.open(url: external) { opened in
                    completion(opened
                        ? ShellPolicy.jsonResponse(status: 200, ["ok": true])
                        : ShellPolicy.errorResponse(status: 500, code: "open_failed", detail: "the system declined to open the URL"))
                }
            }

        default:
            completion(ShellPolicy.errorResponse(status: 404, code: "not_found"))
        }
    }

    /// `filters: [{name, extensions[]}]`, flattened to the extensions; absent means no filter. Nil when malformed.
    static func filterExtensions(_ body: [String: Any]) -> [String]? {
        guard let filters = body["filters"] else { return [] }

        guard let list = filters as? [[String: Any]] else { return nil }

        var extensions: [String] = []

        for filter in list {
            guard filter["name"] is String, let some = filter["extensions"] as? [String] else { return nil }

            extensions += some
        }

        return extensions
    }

    /// One picked file as the page sees it: a fresh token, the name and the size, never the path.
    private func entry(for url: URL) -> [String: Any] {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0

        return ["token": tokens.issue(path: url.path), "name": url.lastPathComponent, "size": size]
    }
}

// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// The platform-neutral rules between the web view and the worker, ported from the Rust shell's `bridge.rs`, `http.rs`
/// and `navigation.rs`. Pure functions only (no WebKit), so the tests can reach every decision.
enum ShellPolicy {
    /// `shell.json`: the scheme and the one host the app answers to. Empty until `configure` runs (the host does it once,
    /// before any page loads, from the app's manifest).
    nonisolated(unsafe) private(set) static var scheme = ""
    nonisolated(unsafe) private(set) static var origin = "://app"

    /// `shell.json`: `noStorePaths`.
    nonisolated(unsafe) private(set) static var noStorePaths: [String] = []

    /// `shell.json`: `startPath`.
    nonisolated(unsafe) private(set) static var startPath = "/"

    /// `shell.json`: `webview.frameGuard`. On: only the app's own frames may show its pages (the frame buster and
    /// `frame-ancestors 'self'`) and only they, or the main frame, may navigate to or request them.
    nonisolated(unsafe) private(set) static var frameGuard = true

    /// Takes the app-specific values from its manifest. Call once at start-up, before the first request.
    static func configure(scheme: String, noStorePaths: [String], startPath: String, frameGuard: Bool = true) {
        self.frameGuard = frameGuard
        self.scheme = scheme
        self.origin = scheme + "://app"
        self.noStorePaths = noStorePaths
        self.startPath = startPath
    }

    static let nativePrefix = "/_native/"

    // MARK: Paths

    /// The path of the URL, still percent-encoded; `/` when absent. Query and fragment removed (`Request::path`).
    static func rawPath(of url: String) -> String {
        var rest = Substring(url)

        if let range = url.range(of: "://") {
            rest = url[range.upperBound...]
        }

        if let end = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            rest = rest[..<end]
        }

        if let slash = rest.firstIndex(of: "/") {
            return String(rest[slash...])
        }

        return "/"
    }

    /// The raw path percent-decoded once, as bytes. `nil` when an escape decodes to `/` or NUL (Apache's
    /// `AllowEncodedSlashes Off`). A `%` not followed by two hex digits stays as it is (`Request::decoded_path`).
    static func decodedPath(of url: String) -> [UInt8]? {
        let raw = Array(rawPath(of: url).utf8)
        var decoded: [UInt8] = []
        decoded.reserveCapacity(raw.count)
        var i = 0

        while i < raw.count {
            if raw[i] == UInt8(ascii: "%"), i + 2 < raw.count, let hi = hex(raw[i + 1]), let lo = hex(raw[i + 2]) {
                let byte = hi << 4 | lo

                if byte == UInt8(ascii: "/") || byte == 0 {
                    return nil
                }

                decoded.append(byte)
                i += 3
            } else {
                decoded.append(raw[i])
                i += 1
            }
        }

        return decoded
    }

    private static func hex(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return digit - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    // MARK: Classification

    enum Target: Equatable {
        /// `shell://app` itself.
        case app
        /// `about:blank` / `about:srcdoc`.
        case blank
        /// http or https.
        case web
        /// Anything else.
        case other
    }

    static func classify(_ url: String) -> Target {
        if url.hasPrefix(origin) {
            let rest = url.dropFirst(origin.count)

            if rest.isEmpty || "/?#".contains(rest.first!) {
                return .app
            }
        }

        if url == "about:blank" || url == "about:srcdoc" {
            return .blank
        }

        let lower = url.prefix(8).lowercased()

        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return .web
        }

        return .other
    }

    // MARK: Navigation

    enum Decision: Equatable {
        case allow
        /// Cancel it and open this http(s) URL in the system browser.
        case openExternally(String)
        case refuse
    }

    /// The form of an http(s) URL the system is handed, or `nil` when it must not be opened (whitespace, controls,
    /// credentials, no host, another scheme). Backslashes are percent-encoded.
    static func externalURL(_ url: String) -> String? {
        if url.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) {
            return nil
        }

        guard let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let string = components.url?.absoluteString
        else { return nil }

        return string.replacingOccurrences(of: "\\", with: "%5C")
    }

    private static func openExternally(_ url: String) -> Decision {
        externalURL(url).map(Decision.openExternally) ?? .refuse
    }

    /// Whether a frame whose security origin is `protocol://host` is the app itself. Compared member by member, as
    /// WebKit reports them, so `shell://app.evil` is not the app (`navigation::frame_is_app`).
    static func frameIsApp(protocol frameProtocol: String, host: String) -> Bool {
        guard let range = origin.range(of: "://") else { return false }

        return frameProtocol == origin[..<range.lowerBound] && host == origin[range.upperBound...]
    }

    /// A navigation action known to target a subframe (`navigation::for_subframe_navigation`). The layered
    /// `forNavigation` rule, except that, while `frameGuard` is on, a frame may only be sent to the app's own pages by
    /// the app: `sourceIsApp` is whether the frame that started the navigation has the app's origin. `nil`, WebKit
    /// naming no source, is refused too (WebKit names the parent even for an iframe's initial load, so a nameless
    /// source is not something the app's own page produces).
    static func forSubframeNavigation(url: String, user: Bool, sourceIsApp: Bool?) -> Decision {
        if frameGuard, classify(url) == .app, sourceIsApp != true {
            return .refuse
        }

        return forNavigation(url: url, user: user)
    }

    /// What `WKURLSchemeTask`'s private `_frame` told about the frame that made a request.
    enum RequestFrame: Equatable {
        /// WebKit has no `_frame` on the task (the private selector is gone).
        case unavailable
        /// The selector exists but names no frame.
        case none
        case frame(isMainFrame: Bool, protocol: String, host: String)
    }

    /// Whether a request for one of the app's URLs may be answered, given its frame (`navigation::frame_may_request`
    /// and the scheme handler's `frame_may_request`): the main frame always, a subframe only with the app's origin.
    /// A foreign embed's `<img src>` or `no-cors` fetch carries neither `Origin` nor `Sec-Fetch-Site` on WKWebView, so
    /// the frame is the only thing that gives it away. `unavailable` lets the request through (the app does not go
    /// dark when WebKit drops the selector); `none` refuses it. Always true while `frameGuard` is off.
    static func frameMayRequest(_ frame: RequestFrame) -> Bool {
        guard frameGuard else { return true }

        switch frame {
        case .unavailable: return true
        case .none: return false
        case let .frame(isMainFrame, frameProtocol, host): return isMainFrame || frameIsApp(protocol: frameProtocol, host: host)
        }
    }

    /// A navigation action in any frame; `user` is true for a link click, a form submission or a gesture.
    static func forNavigation(url: String, user: Bool) -> Decision {
        switch (classify(url), user) {
        case (.app, _), (.blank, _): return .allow
        case (.web, true): return openExternally(url)
        case (.other, true): return .refuse
        // Possibly a subframe loading its own content (an embed): the main frame's response is checked later.
        case (.web, false): return .allow
        case (.other, false): return .refuse
        }
    }

    /// A request for a new window (`window.open`, `target=_blank`): the app never opens one.
    static func forNewWindow(url: String, user: Bool) -> Decision {
        classify(url) == .web && user ? openExternally(url) : .refuse
    }

    // MARK: Requests

    /// What the scheme handler does with a request before it reaches the worker or the native endpoints.
    enum Gate: Equatable {
        case proceed
        /// Answer this JSON error and go no further.
        case reject(status: Int, code: String)
    }

    /// `Bridge::handle`'s first three steps. `headers` are lower-cased.
    static func gate(url: String, headers: HeaderMap) -> Gate {
        if let origin = headers["origin"]?.first, origin != Self.origin {
            return .reject(status: 403, code: "cross_origin")
        }

        if let site = headers["sec-fetch-site"]?.first, site.trimmingCharacters(in: .whitespaces).lowercased() == "cross-site" {
            return .reject(status: 403, code: "cross_origin")
        }

        if classify(url) != .app {
            return .reject(status: 404, code: "not_found")
        }

        if decodedPath(of: url) == nil {
            return .reject(status: 404, code: "bad_path")
        }

        return .proceed
    }

    /// Whether the (decoded) path belongs to the shell's own endpoints.
    static func nativeEndpoint(in url: String) -> String? {
        guard let path = decodedPath(of: url) else { return nil }

        let prefix = Array(nativePrefix.utf8)

        guard path.starts(with: prefix) else { return nil }

        return String(decoding: path.dropFirst(prefix.count), as: UTF8.self)
    }

    // MARK: Headers

    /// WebKit's header fields as the shell's header map: lower-case names; WebKit already combines repeated values,
    /// so each name keeps its one value, split nothing.
    static func headerMap(from fields: [String: String]?) -> HeaderMap {
        var map: HeaderMap = [:]

        for (name, value) in fields ?? [:] {
            map[name.lowercased(), default: []].append(value)
        }

        return map
    }

    /// The response header fields WebKit takes: multi-values joined with `", "`. The shell adds `cache-control: no-store`
    /// under `noStorePaths` when the worker sent no cache header of its own, and `frame-ancestors 'self'` unless the worker
    /// chose a framing policy (`Bridge::forward`).
    static func responseFields(for headers: HeaderMap, url: String) -> [String: String] {
        var headers = headers
        let path = decodedPath(of: url) ?? []

        if noStorePaths.contains(where: { path.starts(with: Array($0.utf8)) }),
           headers["cache-control"] == nil, headers["expires"] == nil {
            headers["cache-control"] = ["no-store"]
        }

        if frameGuard, !setsFramingPolicy(headers) {
            headers["content-security-policy", default: []].append(noForeignFraming)
        }

        return headers.mapValues { $0.joined(separator: ", ") }
    }

    static let noForeignFraming = "frame-ancestors 'self'"

    /// Whether the worker chose its own framing policy: `x-frame-options` or a `frame-ancestors` directive.
    static func setsFramingPolicy(_ headers: HeaderMap) -> Bool {
        if headers["x-frame-options"] != nil {
            return true
        }

        let policies = (headers["content-security-policy"] ?? []).flatMap { $0.split(separator: ",") }

        return policies.contains { policy in
            policy.split(separator: ";").contains { directive in
                directive.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("frame-ancestors")
            }
        }
    }

    /// An error body the shell itself produces: JSON, never cached.
    static func jsonResponse(status: Int, _ object: [String: Any]) -> ShellResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)

        return ShellResponse(
            status: status,
            headers: ["content-type": ["application/json; charset=utf-8"], "cache-control": ["no-store"]],
            body: data
        )
    }

    static func errorResponse(status: Int, code: String, detail: String? = nil) -> ShellResponse {
        var object: [String: Any] = ["error": code]

        if let detail {
            object["detail"] = detail
        }

        return jsonResponse(status: status, object)
    }

    /// The script injected into every frame so that a foreign page framing the app empties itself (WKWebView does not
    /// enforce `frame-ancestors` on a scheme handler's response). `navigation.rs::frame_buster`.
    static func frameBuster() -> String {
        """
        (() => {
          const APP = "\(origin)";
          if (window === window.top || location.origin !== APP) return;
          let foreign = false;
          const ancestors = location.ancestorOrigins;
          if (ancestors) {
            for (let i = 0; i < ancestors.length; i++) if (ancestors[i] !== APP) foreign = true;
          } else {
            try {
              for (let w = window.parent; ; w = w.parent) {
                if (w.origin !== APP) { foreign = true; break; }
                if (w === w.top) break;
              }
            } catch (e) { foreign = true; }
          }
          if (!foreign) return;
          window.stop();
          const empty = () => { if (document.documentElement) document.documentElement.remove(); };
          empty();
          document.addEventListener("readystatechange", empty);
        })();
        """
    }
}

// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import XCTest
@testable import GrafidaShellIOS

final class ShellPolicyTests: ConfiguredTestCase {
    private func decoded(_ url: String) -> [UInt8]? { ShellPolicy.decodedPath(of: url) }

    func testPathStripsOriginQueryAndFragment() {
        XCTAssertEqual(ShellPolicy.rawPath(of: "shell://app/api/x?y=1#z"), "/api/x")
        XCTAssertEqual(ShellPolicy.rawPath(of: "shell://app"), "/")
        XCTAssertEqual(ShellPolicy.rawPath(of: "shell://app?x"), "/")
        XCTAssertEqual(ShellPolicy.rawPath(of: "shell://app/a%2Fb"), "/a%2Fb")
    }

    func testDecodedPathDecodesOnceAndRefusesEscapedSlashOrNul() {
        XCTAssertEqual(decoded("shell://app/%61pi/x?y=%2F#%00"), Array("/api/x".utf8))
        XCTAssertEqual(decoded("shell://app/%5Fnative/%69nfo"), Array("/_native/info".utf8))
        XCTAssertEqual(decoded("shell://app/%2541"), Array("/%41".utf8))
        XCTAssertEqual(decoded("shell://app/%zz/%4/%"), Array("/%zz/%4/%".utf8))
        XCTAssertEqual(decoded("shell://app/%FF"), [0x2f, 0xff])

        for url in ["shell://app/a%2Fb", "shell://app/a%2fb", "shell://app/%2F", "shell://app/a%00", "shell://app/%5Fnative%2Finfo"] {
            XCTAssertNil(decoded(url), url)
        }
    }

    func testGateRefusesForeignOriginCrossSiteForeignHostAndBadPaths() {
        XCTAssertEqual(ShellPolicy.gate(url: "shell://app/api/x", headers: [:]), .proceed)
        XCTAssertEqual(ShellPolicy.gate(url: "shell://app/api/x", headers: ["origin": ["shell://app"]]), .proceed)
        XCTAssertEqual(ShellPolicy.gate(url: "shell://app/api/x", headers: ["sec-fetch-site": ["same-origin"]]), .proceed)
        XCTAssertEqual(ShellPolicy.gate(url: "shell://app/api/x", headers: ["origin": ["https://evil.example"]]), .reject(status: 403, code: "cross_origin"))
        XCTAssertEqual(ShellPolicy.gate(url: "shell://app/api/x", headers: ["sec-fetch-site": [" Cross-Site "]]), .reject(status: 403, code: "cross_origin"))
        XCTAssertEqual(ShellPolicy.gate(url: "shell://other/api/x", headers: [:]), .reject(status: 404, code: "not_found"))
        XCTAssertEqual(ShellPolicy.gate(url: "shell://application/", headers: [:]), .reject(status: 404, code: "not_found"))
        XCTAssertEqual(ShellPolicy.gate(url: "shell://app/api%2Fdrafts", headers: [:]), .reject(status: 404, code: "bad_path"))
        XCTAssertEqual(ShellPolicy.gate(url: "shell://app/_native/window%2Ftitle", headers: [:]), .reject(status: 404, code: "bad_path"))
    }

    func testNativeEndpointIsFoundOnTheDecodedPath() {
        XCTAssertEqual(ShellPolicy.nativeEndpoint(in: "shell://app/_native/info"), "info")
        XCTAssertEqual(ShellPolicy.nativeEndpoint(in: "shell://app/%5Fnative/%69nfo"), "info")
        XCTAssertNil(ShellPolicy.nativeEndpoint(in: "shell://app/api/info"))
        XCTAssertNil(ShellPolicy.nativeEndpoint(in: "shell://app/_native%2Finfo"))
    }

    func testHeaderMapLowerCasesNamesAndKeepsValuesWhole() {
        let map = ShellPolicy.headerMap(from: ["Content-Type": "application/json", "X-Multi": "one, two"])

        XCTAssertEqual(map["content-type"], ["application/json"])
        XCTAssertEqual(map["x-multi"], ["one, two"])
        XCTAssertEqual(ShellPolicy.headerMap(from: nil), [:])
    }

    func testResponseFieldsAddNoStoreUnderApiOnly() {
        let api = ShellPolicy.responseFields(for: ["content-type": ["application/json"]], url: "shell://app/api/config")
        XCTAssertEqual(api["cache-control"], "no-store")

        let page = ShellPolicy.responseFields(for: ["content-type": ["text/html"]], url: "shell://app/")
        XCTAssertNil(page["cache-control"])

        let own = ShellPolicy.responseFields(for: ["cache-control": ["max-age=60"]], url: "shell://app/api/x")
        XCTAssertEqual(own["cache-control"], "max-age=60")

        let expires = ShellPolicy.responseFields(for: ["expires": ["0"]], url: "shell://app/api/x")
        XCTAssertNil(expires["cache-control"])

        // A path that only decodes into /api/ still counts.
        XCTAssertEqual(ShellPolicy.responseFields(for: [:], url: "shell://app/%61pi/x")["cache-control"], "no-store")
    }

    func testResponseFieldsJoinMultiValuesAndAddFramingPolicy() {
        let fields = ShellPolicy.responseFields(for: ["x-multi": ["a", "b"]], url: "shell://app/x")
        XCTAssertEqual(fields["x-multi"], "a, b")
        XCTAssertEqual(fields["content-security-policy"], "frame-ancestors 'self'")

        let own = ShellPolicy.responseFields(for: ["x-frame-options": ["DENY"]], url: "shell://app/x")
        XCTAssertNil(own["content-security-policy"])

        let csp = ShellPolicy.responseFields(for: ["content-security-policy": ["default-src 'self'; frame-ancestors 'none'"]], url: "shell://app/x")
        XCTAssertEqual(csp["content-security-policy"], "default-src 'self'; frame-ancestors 'none'")

        let other = ShellPolicy.responseFields(for: ["content-security-policy": ["default-src 'self'"]], url: "shell://app/x")
        XCTAssertEqual(other["content-security-policy"], "default-src 'self', frame-ancestors 'self'")
    }

    func testClassify() {
        XCTAssertEqual(ShellPolicy.classify("shell://app"), .app)
        XCTAssertEqual(ShellPolicy.classify("shell://app/x?y#z"), .app)
        XCTAssertEqual(ShellPolicy.classify("shell://app?x"), .app)
        XCTAssertEqual(ShellPolicy.classify("shell://app.evil.example/"), .other)
        XCTAssertEqual(ShellPolicy.classify("about:blank"), .blank)
        XCTAssertEqual(ShellPolicy.classify("about:srcdoc"), .blank)
        XCTAssertEqual(ShellPolicy.classify("HTTPS://www.example.com/"), .web)
        XCTAssertEqual(ShellPolicy.classify("http://localhost"), .web)
        XCTAssertEqual(ShellPolicy.classify("mailto:a@b.c"), .other)
        XCTAssertEqual(ShellPolicy.classify("file:///etc/passwd"), .other)
    }

    func testNavigationPolicy() {
        XCTAssertEqual(ShellPolicy.forNavigation(url: "shell://app/#/config", user: true), .allow)
        XCTAssertEqual(ShellPolicy.forNavigation(url: "about:blank", user: false), .allow)
        XCTAssertEqual(ShellPolicy.forNavigation(url: "https://www.example.com/", user: true), .openExternally("https://www.example.com/"))
        XCTAssertEqual(ShellPolicy.forNavigation(url: "https://www.example.com/", user: false), .allow)
        XCTAssertEqual(ShellPolicy.forNavigation(url: "mailto:a@b.c", user: true), .refuse)
        XCTAssertEqual(ShellPolicy.forNavigation(url: "file:///etc/passwd", user: false), .refuse)
        XCTAssertEqual(ShellPolicy.forNewWindow(url: "https://www.example.com/", user: true), .openExternally("https://www.example.com/"))
        XCTAssertEqual(ShellPolicy.forNewWindow(url: "https://www.example.com/", user: false), .refuse)
        XCTAssertEqual(ShellPolicy.forNewWindow(url: "shell://app/", user: true), .refuse)
    }

    func testExternalURLRefusesCredentialsWhitespaceAndOtherSchemes() {
        XCTAssertNotNil(ShellPolicy.externalURL("https://www.example.com/a?b=c"))
        XCTAssertNil(ShellPolicy.externalURL("https://bank.example@evil.example/"))
        XCTAssertNil(ShellPolicy.externalURL("https://user:pw@evil.example/"))
        XCTAssertNil(ShellPolicy.externalURL("https://exa mple.com/"))
        XCTAssertNil(ShellPolicy.externalURL("https://example.com/\n"))
        XCTAssertNil(ShellPolicy.externalURL("javascript:alert(1)"))
        XCTAssertNil(ShellPolicy.externalURL("https:///nohost"))
        XCTAssertEqual(ShellPolicy.externalURL("https://example.com/a\\b"), "https://example.com/a%5Cb")
    }

    // MARK: Frame source checks (M1)

    func testOnlyTheMainFrameAndTheAppsOwnFramesMayRequestTheApp() {
        XCTAssertTrue(ShellPolicy.frameMayRequest(.frame(isMainFrame: true, protocol: "", host: "")))
        XCTAssertTrue(ShellPolicy.frameMayRequest(.frame(isMainFrame: true, protocol: "https", host: "example.com")))
        XCTAssertTrue(ShellPolicy.frameMayRequest(.frame(isMainFrame: false, protocol: "shell", host: "app")))
        // A foreign embed, a sandboxed (opaque) srcdoc frame, and look-alikes of the app's origin.
        XCTAssertFalse(ShellPolicy.frameMayRequest(.frame(isMainFrame: false, protocol: "https", host: "www.youtube.com")))
        XCTAssertFalse(ShellPolicy.frameMayRequest(.frame(isMainFrame: false, protocol: "", host: "")))
        XCTAssertFalse(ShellPolicy.frameMayRequest(.frame(isMainFrame: false, protocol: "shell", host: "app.evil")))
        XCTAssertFalse(ShellPolicy.frameMayRequest(.frame(isMainFrame: false, protocol: "shellx", host: "app")))
        // WebKit names no frame: refused; no selector at all: let through (and logged once by the handler).
        XCTAssertFalse(ShellPolicy.frameMayRequest(.none))
        XCTAssertTrue(ShellPolicy.frameMayRequest(.unavailable))
    }

    func testFrameGuardOffLetsEveryFrameRequestAndNavigate() {
        ShellPolicy.configure(scheme: "shell", noStorePaths: [], startPath: "/", frameGuard: false)
        defer { TestConfig.apply() }

        XCTAssertTrue(ShellPolicy.frameMayRequest(.none))
        XCTAssertTrue(ShellPolicy.frameMayRequest(.frame(isMainFrame: false, protocol: "https", host: "example.com")))
        XCTAssertEqual(ShellPolicy.forSubframeNavigation(url: "shell://app/x", user: false, sourceIsApp: false), .allow)
        XCTAssertEqual(ShellPolicy.forSubframeNavigation(url: "shell://app/x", user: false, sourceIsApp: nil), .allow)
        // No framing header either: the desktop drops it with the guard.
        XCTAssertNil(ShellPolicy.responseFields(for: [:], url: "shell://app/")["content-security-policy"])
    }

    func testFrameGuardOnAddsTheFramingHeader() {
        XCTAssertEqual(ShellPolicy.responseFields(for: [:], url: "shell://app/")["content-security-policy"], "frame-ancestors 'self'")
    }

    func testForeignFrameCannotSendASubframeToTheApp() {
        XCTAssertEqual(ShellPolicy.forSubframeNavigation(url: "shell://app/api/export", user: false, sourceIsApp: false), .refuse)
        XCTAssertEqual(ShellPolicy.forSubframeNavigation(url: "shell://app/api/export", user: true, sourceIsApp: false), .refuse)
        // A nameless source is not something the app's own page produces.
        XCTAssertEqual(ShellPolicy.forSubframeNavigation(url: "shell://app/embed.html", user: false, sourceIsApp: nil), .refuse)
        XCTAssertEqual(ShellPolicy.forSubframeNavigation(url: "shell://app/embed.html", user: false, sourceIsApp: true), .allow)

        // Everything else is the layered rule, whoever asks.
        for source in [true, false, nil] as [Bool?] {
            XCTAssertEqual(
                ShellPolicy.forSubframeNavigation(url: "https://youtu.be/x", user: false, sourceIsApp: source),
                ShellPolicy.forNavigation(url: "https://youtu.be/x", user: false)
            )
            XCTAssertEqual(ShellPolicy.forSubframeNavigation(url: "about:blank", user: false, sourceIsApp: source), .allow)
            XCTAssertEqual(ShellPolicy.forSubframeNavigation(url: "shell://apple/", user: false, sourceIsApp: source), .refuse)
        }

        XCTAssertEqual(ShellPolicy.forSubframeNavigation(url: "shell://app.evil/", user: false, sourceIsApp: false), .refuse)
    }

    func testFrameIsAppComparesMembersExactly() {
        XCTAssertTrue(ShellPolicy.frameIsApp(protocol: "shell", host: "app"))
        XCTAssertFalse(ShellPolicy.frameIsApp(protocol: "shell", host: "app.evil"))
        XCTAssertFalse(ShellPolicy.frameIsApp(protocol: "shell", host: ""))
        XCTAssertFalse(ShellPolicy.frameIsApp(protocol: "", host: "app"))
    }
}

final class NativeEndpointsTests: ConfiguredTestCase {
    private final class StubHost: NativeHost {
        var opened: [String] = []
        func webViewVersion() -> String { "stub" }
        func open(url: String, completion: @escaping (Bool) -> Void) { opened.append(url); completion(true) }
        var permission = NotificationRules.Permission.prompt
        var shown: [NotificationRules.Prepared] = []
        var admit = true
        var pick = FilePicker.Result.cancelled
        var pickRequests: [([String], Bool)] = []
        func pickFiles(extensions: [String], multiple: Bool, completion: @escaping (FilePicker.Result) -> Void) {
            pickRequests.append((extensions, multiple))
            completion(pick)
        }
        func notificationStatus(completion: @escaping (NotificationRules.Permission) -> Void) { completion(permission) }
        func requestNotificationPermission(completion: @escaping (NotificationRules.Permission) -> Void) { permission = .granted; completion(permission) }
        func admitNotification() -> Bool { admit }
        func showNotification(_ notification: NotificationRules.Prepared, completion: @escaping (Result<Void, NotificationService.Refusal>) -> Void) {
            if permission == .granted {
                shown.append(notification)
                completion(.success(()))
            } else {
                completion(.failure(.denied))
            }
        }
    }

    private let host = StubHost()
    private lazy var endpoints = NativeEndpoints(host: host, queue: OpenURLQueue(), shellVersion: "9.9")

    private func call(_ method: String, _ endpoint: String, _ body: String = "") -> (Int, [String: Any]) {
        var result: ShellResponse?
        let done = expectation(description: endpoint)
        endpoints.handle(method: method, endpoint: endpoint, body: Data(body.utf8)) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 2)
        let json = (try? JSONSerialization.jsonObject(with: result!.body)) as? [String: Any] ?? [:]
        XCTAssertEqual(result!.headers["cache-control"], ["no-store"])

        return (result!.status, json)
    }

    func testNotificationEndpointsAre404WhenTheManifestHasNoNotifications() {
        endpoints.notificationsEnabled = false

        XCTAssertEqual(call("GET", "notifications").0, 404)
        XCTAssertEqual(call("POST", "notifications/permission").0, 404)
        XCTAssertEqual(call("POST", "notify", #"{"title":"x"}"#).0, 404)
        XCTAssertTrue(host.shown.isEmpty)
        XCTAssertEqual(call("GET", "info").0, 200)
    }

    func testInfo() {
        let (status, json) = call("GET", "info")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(json["shell"] as? String, "9.9")
        XCTAssertEqual(json["protocol"] as? Int, 1)
        XCTAssertEqual(json["platform"] as? String, "ios")
    }

    func testMethodsAndBodiesAreChecked() {
        XCTAssertEqual(call("POST", "info").0, 405)
        XCTAssertEqual(call("GET", "open-url").0, 405)
        XCTAssertEqual(call("POST", "open-url", "[1]").0, 400)
        XCTAssertEqual(call("GET", "nope").1["error"] as? String, "not_found")
    }

    func testOpenURLOnlyOpensWebURLs() {
        XCTAssertEqual(call("POST", "open-url", #"{"url":"https://www.example.com/"}"#).0, 200)
        XCTAssertEqual(host.opened, ["https://www.example.com/"])

        for url in ["file:///etc/passwd", "javascript:alert(1)", "https:x", "", "https://u@evil.example/"] {
            let body = String(data: try! JSONSerialization.data(withJSONObject: ["url": url]), encoding: .utf8)!
            let (status, json) = call("POST", "open-url", body)
            XCTAssertEqual(status, 400, url)
            XCTAssertEqual(json["error"] as? String, "unsupported_url", url)
        }

        XCTAssertEqual(host.opened.count, 1)
    }

    func testNotificationStatusAndPermission() {
        var (status, json) = call("GET", "notifications")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(json["supported"] as? Bool, true)
        XCTAssertEqual(json["permission"] as? String, "prompt")
        XCTAssertEqual(json["clicks"] as? Bool, true)
        XCTAssertTrue(json["reason"] is NSNull)

        (status, json) = call("POST", "notifications/permission")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(json["permission"] as? String, "granted")
        XCTAssertEqual(call("POST", "notifications").0, 405)
        XCTAssertEqual(call("GET", "notify").0, 405)
    }

    func testNotifyRefusesBeforePermissionAndShowsAfter() {
        let body = #"{"title":"Item 42","body":"The customer replied.","url":"myapp://item/42"}"#
        var (status, json) = call("POST", "notify", body)
        XCTAssertEqual(status, 403)
        XCTAssertEqual(json["error"] as? String, "notifications_denied")
        XCTAssertTrue(host.shown.isEmpty)

        host.permission = .granted
        (status, json) = call("POST", "notify", body)
        XCTAssertEqual(status, 200)
        XCTAssertEqual((json["id"] as? String)?.count, 16)
        XCTAssertEqual(host.shown.first?.url, "myapp://item/42")
    }

    func testNotifyChecksItsInput() {
        host.permission = .granted

        for (body, code) in [
            (#"{}"#, "bad_request"), (#"{"title":"   "}"#, "bad_request"), (#"{"title":1}"#, "bad_request"),
            (#"{"title":"T","body":5}"#, "bad_request"), (#"{"title":"T","url":7}"#, "bad_request"),
            (#"{"title":"T","url":"https://evil.example/"}"#, "unsupported_url"),
        ] {
            let (status, json) = call("POST", "notify", body)
            XCTAssertEqual(status, 400, body)
            XCTAssertEqual(json["error"] as? String, code, body)
        }

        host.admit = false
        let (status, json) = call("POST", "notify", #"{"title":"T"}"#)
        XCTAssertEqual(status, 429)
        XCTAssertEqual(json["error"] as? String, "too_many_notifications")
        XCTAssertTrue(host.shown.isEmpty)
    }

    func testOpenFileAnswersTokensNamesAndSizes() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("endpoint-test-\(UUID().uuidString).txt")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        host.pick = .picked([file])
        let (status, json) = call("POST", "dialog/open-file", #"{"multiple":true,"filters":[{"name":"Images","extensions":[".png","jpg"]}]}"#)
        XCTAssertEqual(status, 200)

        let entry = try XCTUnwrap((json["files"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["name"] as? String, file.lastPathComponent)
        XCTAssertEqual(entry["size"] as? Int, 5)
        XCTAssertNil(entry["path"])

        let token = try XCTUnwrap(entry["token"] as? String)
        XCTAssertEqual(try? endpoints.tokens.resolve(token).get(), file.path)
        XCTAssertEqual(host.pickRequests.first?.0, [".png", "jpg"])
        XCTAssertEqual(host.pickRequests.first?.1, true)
    }

    func testOpenFileCancelBusyAndBadFilters() {
        host.pick = .cancelled
        XCTAssertEqual(call("POST", "dialog/open-file").1["cancelled"] as? Bool, true)

        host.pick = .busy
        XCTAssertEqual(call("POST", "dialog/open-file").0, 409)

        for body in [#"{"filters":5}"#, #"{"filters":[{"name":"x"}]}"#, #"{"filters":[{"name":1,"extensions":["a"]}]}"#, #"{"filters":[{"name":"x","extensions":[1]}]}"#] {
            XCTAssertEqual(call("POST", "dialog/open-file", body).0, 400, body)
        }

        XCTAssertEqual(call("GET", "dialog/open-file").0, 405)
    }

    func testDesktopOnlyEndpointsAreNotSupported() {
        for endpoint in NativeEndpoints.unavailable {
            let (status, json) = call("POST", endpoint, "{}")
            XCTAssertEqual(status, 404, endpoint)
            XCTAssertEqual(json["error"] as? String, "not_supported", endpoint)
        }
    }

    func testOpenURLsDrainsTheQueue() {
        endpoints.queue.push("myapp://x")
        XCTAssertEqual(call("POST", "open-urls").1["urls"] as? [String], ["myapp://x"])
        XCTAssertEqual(call("POST", "open-urls").1["urls"] as? [String], [])
    }
}

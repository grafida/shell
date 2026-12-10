// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import XCTest
@testable import GrafidaShellIOS

final class ShellManifestTests: XCTestCase {
    /// A manifest that sets every member the iOS host reads, and several it ignores.
    private let full = #"""
    {
        "$schema": "https://github.com/grafida/shell/raw/main/schema/shell.schema.json",
        "id": "com.example.myapp",
        "title": "My App",
        "scheme": "myscheme",
        "dataDir": "myapp",
        "startPath": "/start",
        "noStorePaths": ["/api/", "/live/"],
        "deepLinks": {"schemes": ["myapp", "MyOther"]},
        "notifications": {},
        "window": {"width": 1280, "height": 860, "minWidth": 1000, "minHeight": 640, "theme": "system"},
        "worker": {
            "binary": "myapp-worker",
            "args": [],
            "readyTimeoutMs": 20000,
            "maxBodyBytes": 1048576,
            "restart": {"max": 5, "windowSeconds": 120}
        },
        "dev": {"worker": ["php", "src/worker.php"]},
        "webview": {"contextMenu": true, "devtools": "env:MYAPP_DEBUG", "spellCheck": true, "backgroundThrottling": false},
        "menu": {"preset": "standard"},
        "logDir": "auto"
    }
    """#

    private func decode(_ json: String) throws -> ShellManifest {
        try ShellManifest.decode(Data(json.utf8))
    }

    func testAFullManifestDecodesEveryMemberTheHostReads() throws {
        let manifest = try decode(full)

        XCTAssertEqual(manifest.id, "com.example.myapp")
        XCTAssertEqual(manifest.title, "My App")
        XCTAssertEqual(manifest.scheme, "myscheme")
        XCTAssertEqual(manifest.startPath, "/start")
        XCTAssertEqual(manifest.noStorePaths, ["/api/", "/live/"])
        XCTAssertEqual(manifest.deepLinks?.schemes, ["myapp", "MyOther"])
        XCTAssertNotNil(manifest.notifications)
        XCTAssertEqual(manifest.worker.readyTimeoutMs, 20_000)
        XCTAssertEqual(manifest.worker.maxBodyBytes, 1_048_576)
        XCTAssertEqual(manifest.worker.restart, .init(max: 5, windowSeconds: 120))
    }

    func testAMinimalManifestGetsTheDesktopDefaults() throws {
        let manifest = try decode(#"{"id":"com.example.x","title":"X","scheme":"x","window":{},"worker":{"binary":"w"}}"#)

        XCTAssertEqual(manifest.startPath, "/")
        XCTAssertEqual(manifest.noStorePaths, [])
        XCTAssertNil(manifest.deepLinks)
        XCTAssertNil(manifest.notifications)
        XCTAssertEqual(manifest.worker.readyTimeoutMs, 15_000)
        XCTAssertEqual(manifest.worker.maxBodyBytes, 128 << 20)
        XCTAssertEqual(manifest.worker.restart, .init(max: 3, windowSeconds: 60))
    }

    func testMembersTheDesktopRejectsOrIgnoresDoNotBreakTheIOSDecoder() throws {
        let manifest = try decode(#"{"id":"com.example.x","title":"X","scheme":"x","somethingNew":{"a":1},"worker":{"newKnob":true}}"#)

        XCTAssertEqual(manifest.scheme, "x")
        XCTAssertEqual(manifest.worker.readyTimeoutMs, 15_000)
    }

    func testARequiredMemberIsNamedWhenItIsMissing() {
        XCTAssertThrowsError(try decode(#"{"id":"com.example.x","title":"X"}"#)) { error in
            XCTAssertEqual(error as? ShellManifest.LoadError, .invalid("the member \"scheme\" is required"))
        }
    }

    func testInvalidValuesAreRefused() {
        XCTAssertThrowsError(try decode(#"{"id":"a.b","title":"X","scheme":"x","startPath":"start"}"#))
        XCTAssertThrowsError(try decode(#"{"id":"a.b","title":"X","scheme":""}"#))
        XCTAssertThrowsError(try decode("not json"))
    }

    func testAMissingFileIsAClearProblem() {
        // The test bundle has no shell.json at its root.
        switch ShellConfiguration.load(from: Bundle(for: ShellManifestTests.self)) {
        case let .failure(problem):
            XCTAssertEqual(problem, .manifest(.missing))
            XCTAssertTrue(problem.description.contains("shell.json"))
        case .success:
            XCTFail("a bundle without shell.json cannot load")
        }
    }

    func testTheManifestDrivesTheProcessWidePolicy() throws {
        let configuration = ShellConfiguration(manifest: try decode(full), workerScript: "app/worker.php")
        configuration.apply()
        defer { TestConfig.apply() }

        XCTAssertEqual(ShellPolicy.scheme, "myscheme")
        XCTAssertEqual(ShellPolicy.origin, "myscheme://app")
        XCTAssertEqual(ShellPolicy.startPath, "/start")
        XCTAssertEqual(ShellPolicy.noStorePaths, ["/api/", "/live/"])
        XCTAssertEqual(ShellPolicy.classify("myscheme://app/x"), .app)
        XCTAssertEqual(ShellPolicy.gate(url: "myscheme://app/live/x", headers: [:]), .proceed)
        XCTAssertEqual(ShellPolicy.responseFields(for: [:], url: "myscheme://app/live/x")["cache-control"], "no-store")
        XCTAssertNil(ShellPolicy.responseFields(for: [:], url: "myscheme://app/other")["cache-control"])

        // Deep-link schemes are matched without regard to case, as the desktop does.
        XCTAssertNotNil(DeepLinks.accept("myother://x"))
        XCTAssertNotNil(DeepLinks.accept("MYAPP://x"))
        XCTAssertNil(DeepLinks.accept("shell://app/"))
    }

    func testFrameGuardDefaultsOnAndTheManifestCanTurnItOff() throws {
        XCTAssertTrue(try decode(#"{"id":"a.b","title":"T","scheme":"s"}"#).webview.frameGuard)
        XCTAssertTrue(try decode(#"{"id":"a.b","title":"T","scheme":"s","webview":{"devtools":false}}"#).webview.frameGuard)
        XCTAssertFalse(try decode(#"{"id":"a.b","title":"T","scheme":"s","webview":{"frameGuard":false}}"#).webview.frameGuard)

        let configuration = ShellConfiguration(manifest: try decode(#"{"id":"a.b","title":"T","scheme":"s","webview":{"frameGuard":false}}"#), workerScript: "w.php")
        configuration.apply()
        defer { TestConfig.apply() }
        XCTAssertFalse(ShellPolicy.frameGuard)
    }

    func testNoDeepLinksMeansNoSchemeIsAccepted() throws {
        ShellConfiguration(manifest: try decode(#"{"id":"a.b","title":"X","scheme":"x"}"#), workerScript: "w.php").apply()
        defer { TestConfig.apply() }

        XCTAssertNil(DeepLinks.accept("myapp://x"))
    }

    func testWorkerOptionsComeFromTheManifestAndTheInfoPlistKey() throws {
        let options = PHPWorker.Options(configuration: ShellConfiguration(manifest: try decode(full), workerScript: "app/src/worker.php"))

        XCTAssertEqual(options.script, "app/src/worker.php")
        XCTAssertEqual(options.identifier, "com.example.myapp")
        XCTAssertEqual(options.readyTimeout, 20)
        XCTAssertEqual(options.maxBodyBytes, 1_048_576)
    }

    func testRestartPolicyFollowsTheManifest() throws {
        let restart = try decode(full).worker.restart
        var policy = RestartPolicy(maxRestarts: restart.max, window: TimeInterval(restart.windowSeconds))
        let now = Date()

        for _ in 0..<5 { XCTAssertTrue(policy.allowRestart(at: now)) }

        XCTAssertFalse(policy.allowRestart(at: now))
        XCTAssertTrue(policy.allowRestart(at: now.addingTimeInterval(121)))
    }

    func testMismatchesWithTheBundleAreWarningsNotErrors() throws {
        let manifest = try decode(full)

        XCTAssertEqual(ShellConfiguration.warnings(for: manifest, bundleIdentifier: "com.example.myapp", urlSchemes: ["myapp", "myother"]), [])

        let warnings = ShellConfiguration.warnings(for: manifest, bundleIdentifier: "com.example.other", urlSchemes: ["myapp"])

        XCTAssertEqual(warnings.count, 2)
        XCTAssertTrue(warnings[0].contains("com.example.other"))
        XCTAssertTrue(warnings[1].contains("MyOther"))
    }

    func testTheDefaultPHPIniShipsWithThePackage() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "php", withExtension: "ini"))
        let ini = try String(contentsOf: url, encoding: .utf8)

        XCTAssertTrue(ini.contains("pcre.jit = 0"))
        XCTAssertTrue(ini.contains("disable_functions = exec,passthru,shell_exec,system,proc_open,popen,pcntl_exec,dl"))
    }
}

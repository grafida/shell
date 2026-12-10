// swift-tools-version:6.0
// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.
//
// EXPERIMENTAL. The iPadOS host of grafida/shell: a UIKit shell that embeds PHP 8.4 in the app process and serves the
// app's page to a WKWebView, speaking the same worker protocol as the desktop shell. An app adds this package
// (https://github.com/grafida/shell, an exact version), bundles its `shell.json` and its payload, and names
// `GrafidaShellWorkerScript` in its Info.plist (docs/user/ios.md). The sources are under ios/; this manifest is at the
// repository root because SwiftPM only finds a package from Git there.
//
// GrafidaPHP is the XCFramework `ios/scripts/build-php.sh` builds (static PHP, OpenSSL, curl and the C bridge). An app
// downloads it from a release of grafida/shell, checked against the checksum below. A clone that has built it, which
// has `ios/Artifacts/GrafidaPHP.xcframework`, uses that instead: that is how the host is developed.

import Foundation
import PackageDescription

/// The release asset GrafidaPHP comes from, and its SHA-256 (`swift package compute-checksum`). A release changes them
/// only when the XCFramework changes; otherwise they keep naming the release that published it (docs/dev/RELEASE.md).
let phpArchiveURL = "https://github.com/grafida/shell/releases/download/0.6.0/GrafidaPHP.xcframework.zip"
let phpArchiveChecksum = "381d4d7e26407a1109acc1447774228353e620efc8661db26d39831154c7e22e"

let localPHP = "ios/Artifacts/GrafidaPHP.xcframework"
let usesLocalPHP = FileManager.default.fileExists(atPath: Context.packageDirectory + "/" + localPHP)

let package = Package(
    name: "GrafidaShellIOS",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "GrafidaShellIOS", targets: ["GrafidaShellIOS"]),
    ],
    targets: [
        usesLocalPHP
            ? .binaryTarget(name: "GrafidaPHP", path: localPHP)
            : .binaryTarget(name: "GrafidaPHP", url: phpArchiveURL, checksum: phpArchiveChecksum),
        .target(
            name: "GrafidaShellIOS",
            dependencies: ["GrafidaPHP"],
            path: "ios/Sources/GrafidaShellIOS",
            resources: [.copy("Resources/php.ini")],
            swiftSettings: [
                .define("DEBUG", .when(configuration: .debug)),
            ],
            linkerSettings: [
                .linkedLibrary("xml2"),
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z"),
                .linkedLibrary("iconv"),
                .linkedLibrary("resolv"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("UIKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .testTarget(
            name: "GrafidaShellIOSTests",
            dependencies: ["GrafidaShellIOS"],
            path: "ios/Tests/GrafidaShellIOSTests"
        ),
    ],
    // The sources are written for Swift 5 concurrency checking (plain classes with locks and queues).
    swiftLanguageModes: [.v5]
)

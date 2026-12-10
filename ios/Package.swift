// swift-tools-version:6.0
// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.
//
// EXPERIMENTAL. The iPadOS host of grafida/shell: a UIKit shell that embeds PHP 8.4 in the app process and serves the
// app's page to a WKWebView, speaking the same worker protocol as the desktop shell. An app adds this package, bundles
// its `shell.json` and its payload, and names `GrafidaShellWorkerScript` in its Info.plist.
//
// `Artifacts/GrafidaPHP.xcframework` is built by `ios/scripts/build-php.sh` (static PHP, OpenSSL and curl).

import PackageDescription

let package = Package(
    name: "GrafidaShellIOS",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "GrafidaShellIOS", targets: ["GrafidaShellIOS"]),
    ],
    targets: [
        .binaryTarget(name: "GrafidaPHP", path: "Artifacts/GrafidaPHP.xcframework"),
        .target(
            name: "GrafidaShellIOS",
            dependencies: ["GrafidaPHP"],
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
            dependencies: ["GrafidaShellIOS"]
        ),
    ],
    // The sources are written for Swift 5 concurrency checking (plain classes with locks and queues).
    swiftLanguageModes: [.v5]
)

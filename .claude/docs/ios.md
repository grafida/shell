# iOS host notes (experimental)

Read before touching `ios/` or the root `Package.swift`. The host is an experimental Swift package
(`GrafidaShellIOS`) over a static `GrafidaPHP.xcframework`; user docs are `docs/user/ios.md`. Nothing app-specific may be hard-coded: the app's
`shell.json` and Info.plist supply it.

- **The embed SAPI has no `php://fd` and no `STDIN`/`STDOUT`/`STDERR` constants.** Why: `php_fopen_wrapper.c` allows
  `php://fd` only in the `cli` SAPI. How to apply: the worker gets its streams from `grafida_bridge_streams()` (the C
  bridge in `ios/Bridge/`) and calls `Worker::serve()`, never `Worker::run()`.
- **One PHP thread with a 16 MiB stack; every PHP call (init, execute, shutdown) runs on it.** Why: the default
  thread stack overflows on deep recursion. How to apply: never call into PHP from another thread. The host
  restarts a dead worker in the same process, so `PHPRuntime.allowRepeatedRuns` (the rerun guard,
  `grafida_php_allow_rerun`) must be on; 20 restarts were measured without a leak worth recording.
- **TLS is Apple SecTrust; no CA file is bundled and `curl.cainfo` is not set.** Why: curl is built with
  `--with-apple-sectrust`. How to apply: if SecTrust misbehaves on a device, a downloaded `cacert.pem` is the
  fallback; do not disable verification.
- **Keychain items use `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.** Why: secrets must not sync or leave the
  device. How to apply: an unsigned build may fail with `-34018`; record it, add no file fallback.
- **The simulator enforces none of the iPadOS limits** (fork ban, JIT ban, suspension, Keychain entitlements). How
  to apply: treat simulator passes as partial; run the package consumer's tests on a real iPad as well, and check
  `nm -u` on the device slice.
- **The XCFramework must be rebuilt after any change to `ios/Bridge/`** (`ios/scripts/build-php.sh`; it is gitignored
  under `ios/Artifacts/`). Why: Swift sees only the prebuilt archive. How to apply: change `grafida_bridge.h`, the C
  file and the consumer's PHP stub in the same piece of work.
- **No `unsafeFlags` in `Package.swift`.** Why: SwiftPM refuses packages with them as dependencies of another
  package. How to apply: link settings use `linkedLibrary` and `linkedFramework`; the consumer links nothing by hand.
- **iOS-only settings go in the Info.plist** (`GrafidaShellWorkerScript`), not in `shell.json`. Why: the desktop
  manifest parser denies unknown fields. The iOS decoder reads a subset of `shell.json` and ignores the rest.
- **The scheme-task frame check reads WebKit's private `_frame`.** (`ShellSchemeHandler`, `frameMayRequest`.) Fine for
  this experimental host; a problem for App Store review. How to apply: revisit before any store distribution. The
  navigation check uses KVC `sourceFrame`; a nil source is refused, an absent selector is let through and logged once.
- **Tab-to-links is set through KVC.** (`HostViewController.letTabReachLinks`.) `WKPreferences.tabFocusesLinks` is
  declared for macOS only, but iOS WebKit answers `setTabFocusesLinks:` at run time (iOS 27 simulator). Without it, Tab
  on a hardware keyboard skips links and buttons. How to apply: keep the `responds(to:)` guard; like `_frame`, revisit
  before any store distribution; the unit test fails if WebKit's default or the selector changes.
- **The manifest is at the repository root; the sources stay in `ios/`.** Why: SwiftPM finds a package from Git only
  at the root. How to apply: target paths name `ios/…`; there is no `ios/Package.swift`; run `xcodebuild` and `swift`
  from the root (`/.build/`, `/.swiftpm/` are gitignored there).
- **GrafidaPHP is a release asset, pinned by checksum.** `Package.swift` names `phpArchiveURL` and
  `phpArchiveChecksum`, and uses `ios/Artifacts/GrafidaPHP.xcframework` instead when it exists (a clone that built
  it). Why: an app pins the package by exact version; the 46 MB archive cannot be in Git. How to apply: the zip whose
  checksum is committed is the one published: never rebuild or re-zip it between computing the checksum and
  `local-release.sh publish`, which refuses a mismatch. A release that does not change PHP or the bridge keeps the
  earlier URL and checksum (docs/dev/RELEASE.md).
- **The build tree is outside the home directory** (`/tmp/grafida-shell-ios-php`, `GRAFIDA_PHP_BUILD_ROOT`). Why: PHP
  records its prefix and configure command, OpenSSL its directories and the compiler every `__FILE__`, and the
  XCFramework is published. How to apply: `build-php.sh` refuses a build root under `$HOME` and an XCFramework that
  holds `$HOME`, and a build tree that is a symlink or not the account's own (`/tmp` is shared: another account
  could plant libraries); it sets the tree to 0700 before `--clean` deletes in it. Keep these checks.
- **The Debug-only `--run-script` hook reads no manifest**, so it uses the package's default body limit (128 MiB), not
  the app's. Do not read limits from a run made through it.
- **Worker log lines are `.private` outside Debug** (unified log), and the stderr echo is Debug-only. Why: lines can
  carry URLs. How to apply: never make a log line `.public` outside `#if DEBUG`.
- **`PHP_OS_FAMILY` is `Darwin`**, so apps must detect the host through the bridge functions.
- **A backgrounded app is suspended within seconds**; page timers stop. A background path would need a native
  `BGAppRefreshTask`, not page JavaScript.
- **Build products stay out of the tree** (`ios/Artifacts/`, `ios/.build-php/downloads/` are gitignored). Never commit a
  team id.

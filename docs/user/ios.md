# The iPadOS host (experimental)

> [!WARNING]
> **Experimental.** The iPadOS host is not supported, it may change incompatibly or go away, and it is not part of
> the release assets: you build it yourself. Use it to try your app on an iPad, not to ship one.

The shell's desktop builds run your PHP worker as a child process. iPadOS does not let an app start child processes,
so the iPadOS host does something different: it is a **Swift package** (`ios/` in the shell's repository) that embeds a
static PHP 8.4 in your app and runs the worker **inside the app's own process**, on a dedicated thread. The page is
shown in a `WKWebView` at `<scheme>://app`, exactly as on the desktop, and the page and the worker speak the same
[wire protocol](../../protocol/v1.md), carried over in-process pipes instead of stdin and stdout.

Your `shell.json` is read at run time, so the same manifest drives the desktop and the iPad app. The host reads
`id`, `title`, `scheme`, `startPath`, `noStorePaths`, `deepLinks`, `notifications`, `worker.readyTimeoutMs`,
`worker.maxBodyBytes`, `worker.restart` and `webview.frameGuard`. It ignores the rest (`window`, `menu`, `dev`, `logDir`
and so on have no meaning on an iPad). Nothing about your app is hard-coded in the package.

## What is different from the desktop

* **No child processes.** `exec`, `shell_exec`, `system`, `passthru`, `proc_open`, `popen`, `pcntl_exec` and `dl()`
  are disabled in the default `php.ini`. Code that launches a program must check `function_exists()` first and refuse
  cleanly.
* **No JIT and no `dlopen`.** PHP is built without the PCRE JIT (`pcre.jit` is `0`) and without loadable extensions.
  Only the extensions built into the XCFramework exist.
* **`PHP_OS_FAMILY` is `Darwin`**, the same as on a Mac. Do not use it to tell an iPad from a Mac. Detect the host
  through what the host provides: the function `grafida_bridge_streams()` exists only there.
* **The app is suspended in the background.** A few seconds after the user leaves the app, iPadOS stops it, so the
  page's timers stop too. `webview.backgroundThrottling: false` has no effect on an iPad. Work that must happen while
  the app is away cannot be done from the page.
* **Certificates** are checked by Apple's trust store (SecTrust). No CA file is bundled and `curl.cainfo` is not set.
* **Secrets** belong in the Keychain (see [the PHP side](#the-php-side)). There is no desktop secret service.
* **Files** are chosen with the system document picker and reach the worker as tokens, as on the desktop.
* **A crashed worker is restarted** in the same process, within the budget of `worker.restart`.
* **The page reaches the bottom of the screen.** The web view starts below the status bar and runs to the screen's
  bottom edge, under the home indicator; the display's rounded corners clip a few pixels of the page's bottom corners.
  Leave a little room under the last item of a page that scrolls.
* **Tab reaches links and buttons** with a hardware keyboard, not only text fields (Safari's "Press Tab to highlight
  each item" behaviour), so a keyboard user can move through the whole page.

## Building an app

You need a Mac with Apple Silicon, Xcode, and the grafida/shell repository. The app's minimum is iPadOS 17.

1. **Build the XCFramework.** In the shell's repository run `bash ios/scripts/build-php.sh`. It downloads PHP,
   OpenSSL and curl, checks each tarball's SHA-256, and cross-builds them for the device and the simulator into
   `ios/Artifacts/GrafidaPHP.xcframework`. It takes a few minutes. `ios/scripts/smoke-xcframework.sh` runs the
   simulator slice in a booted simulator to prove PHP starts.
2. **Create an Xcode app project** of your own (iPad, UIKit lifecycle, no storyboard) and add the package as a
   **local package** dependency, pointing at the shell's `ios/` folder. Link the product `GrafidaShellIOS`. Your
   bundle identifier, display name and URL types live in your project, not in the shell.
3. **Write the app delegate.** The whole of it is:

   ```swift
   import GrafidaShellIOS

   @main
   final class AppDelegate: ShellAppDelegate {}
   ```

   The package supplies the scene delegate.
4. **Bundle `shell.json`** at the root of the app bundle, and your **payload** as a folder reference named
   `payload`. The payload is your PHP application as plain files: there is no PHAR on iOS. It holds your worker script
   and your `vendor/` directory (installed without development packages).
5. **Set the Info.plist keys.** `GrafidaShellWorkerScript` (required) is the worker script relative to `payload/`, for
   example `app/src/worker.php`. If the manifest has `deepLinks`, list the same schemes in `CFBundleURLTypes`. iOS-only
   settings go in the Info.plist because the desktop manifest parser rejects members it does not know. A Debug build
   logs a warning when the bundle identifier differs from the manifest's `id`, or a deep-link scheme is missing from
   `CFBundleURLTypes`.
6. **Optionally ship `payload/php.ini`.** Without it the package's own default is used (a 1 GiB `memory_limit`,
   `pcre.jit = 0`, the process functions disabled, errors to stderr, no arguments in stack traces). A `php.ini` of
   yours replaces it completely, so start from the default and keep the iPadOS lines.

While the packager does not know iOS, staging the payload is your own script. Keep build products out of the source
tree, and never commit your development team's identifier: pass it on the `xcodebuild` command line.

## The PHP side

The embed SAPI has no `STDIN` or `STDOUT` constants and refuses `php://fd/N`, so a worker script cannot use
`Worker::run()` (which reads the process's own stdio and exits). The host registers a function that returns the
transport's streams, and the worker serves them:

```php
if (function_exists('grafida_bridge_streams')) {
    [$input, $output, $log] = grafida_bridge_streams();

    exit(Worker::serve($kernel, $options, $input, $output, $log));
}

Worker::run($kernel, $options);
```

`grafida_bridge_streams()` returns three resources: frames from the host (read, blocking), frames to the host (write),
and the worker's log (write). It can be called once per PHP lifetime; a second call throws a `LogicException`.
`Worker::serve()` returns its exit status instead of exiting, and the host decides what to do with it.

The host also registers four Keychain functions. Items are generic passwords, kept with
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so they are never synchronised to other devices or backups. Each one
throws a `RuntimeException` whose code is the Keychain's `OSStatus` when the Keychain refuses.

```php
function grafida_keychain_get(string $service, string $account): ?string;   // null when there is no item
function grafida_keychain_has(string $service, string $account): bool;      // existence, without the data
function grafida_keychain_set(string $service, string $account, string $secret): void;  // add or replace
function grafida_keychain_delete(string $service, string $account): void;   // a missing item is not an error
```

None of these exist on the desktop. Give your editor and your static analysis a stub file with the signatures, and
guard calls with `function_exists()`.

## Testing

The package has its own tests (72 at the time of writing). Run them from the shell's `ios/` folder on a simulator:

```sh
xcodebuild test -scheme GrafidaShellIOS -destination "platform=iOS Simulator,id=<simulator udid>"
```

They cover the frame codec, the conformance fixtures in `protocol/fixtures` (read through `#filePath`, so they run on a
simulator or a Mac, not on a physical device), the manifest mapping, the navigation and frame checks, deep links,
notifications and the worker's lifecycle. A test run that skipped everything is not a pass: check the counts.

Your own project tests the worker through the package with `@testable import GrafidaShellIOS`, which needs a Debug
build. A simulator enforces none of the iPadOS limits (no fork ban, no JIT ban, no suspension, looser Keychain), so
run your tests on a real iPad too before you trust them.

The Debug build also has a `--automation <name>` launch argument, which runs `payload/automation/<name>.js` in the page
once it has drawn, and a `--run-script <path under payload/>` argument, which runs a PHP script in the embedded
runtime. Neither exists in a Release build.

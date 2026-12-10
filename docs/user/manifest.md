# The `shell.json` manifest

`shell.json` is everything the shell needs to know about your app. The shell contains nothing specific to any
application: name, window, scheme, worker command and behaviour all come from here.

* **The contract is the JSON Schema**, [`schema/shell.schema.json`](../../schema/shell.schema.json), compiled into the shell.
  At start-up the shell validates the manifest against it and **refuses to run on any error**, naming the offending member.
* **Every object rejects unknown members.** A typo is an error, never a silently ignored setting.
* Add the schema to your editor for completion and validation:

  ```json
  {"$schema": "https://github.com/grafida/shell/raw/main/schema/shell.schema.json"}
  ```

  (`$schema` is the one member allowed beyond those documented below.)

## Where the shell looks for it

| Mode | Manifest | Worker | Worker's working directory |
|---|---|---|---|
| `grafida-shell --dev [APP_DIR]` | `APP_DIR/shell.json` (default: the current directory) | `dev.worker` | `APP_DIR` |
| `--manifest PATH` | That file | As above | As above |
| Packaged | `shell.json` beside the shell binary, or in `../Resources` (macOS bundle) | `worker.binary`, beside the shell binary | The manifest's directory |

In packaged mode paths are resolved from the shell's *real* path (symlinks followed), so a symlink to the executable
works.

## A complete example

Every setting at its default is omitted here except where shown for illustration:

```json
{
    "$schema": "https://github.com/grafida/shell/raw/main/schema/shell.schema.json",
    "id": "com.example.myapp",
    "title": "My App",
    "scheme": "myapp",
    "dataDir": "myapp",
    "startPath": "/",
    "noStorePaths": ["/api/"],
    "window": {"width": 1280, "height": 860, "minWidth": 900, "minHeight": 600, "theme": "system"},
    "worker": {
        "binary": "myapp-worker",
        "args": [],
        "readyTimeoutMs": 15000,
        "maxBodyBytes": 134217728,
        "restart": {"max": 3, "windowSeconds": 60}
    },
    "dev": {"worker": ["php", "bin/worker.php"]},
    "webview": {"contextMenu": true, "devtools": "env:MYAPP_DEBUG", "spellCheck": true, "backgroundThrottling": false},
    "menu": {"preset": "standard", "reservedChords": ["CmdOrCtrl+Shift+V"]},
    "deepLinks": {"schemes": ["myapp"]},
    "notifications": {},
    "logDir": "auto"
}
```

## Top level

| Member | Type | Required | Default | Meaning |
|---|---|---|---|---|
| `id` | string | **yes** | | Reverse-DNS application id, for example `com.example.myapp`: letters, digits and hyphens in at least two dot-separated parts, up to 255 characters. It is the macOS bundle id, the Windows AppUserModelID, and it names the log and runtime files. The packager also uses it for the Linux desktop entry and icons. **Do not change it after release.** |
| `title` | string | **yes** | | The window title until the page sets another with `setWindowTitle()`. Also used in the shell's alert dialogs. 1–255 characters. |
| `scheme` | string | **yes** | | The custom URL scheme your app is served on. Lower case, starts with a letter, then letters, digits, `+`, `.` or `-`; up to 64 characters. The page's origin is `<scheme>://app` on every platform, byte for byte. The names `about`, `blob`, `data`, `file`, `ftp`, `http`, `https`, `javascript`, `mailto`, `resource`, `view-source`, `ws` and `wss` are not allowed. **Do not change it after release**: stored documents and browser storage embed the origin. |
| `window` | object | **yes** | | See [`window`](#window). |
| `worker` | object | **yes** | | See [`worker`](#worker). |
| `dataDir` | string | no | the `id` | Name of the per-user directory in which the webview keeps its data (cookies, localStorage, IndexedDB, caches): on Linux `$XDG_DATA_HOME/<dataDir>/webkit`. Letters, digits, `.`, `_` and `-`, not starting with `.`; up to 255 characters. Choose it once: changing it makes the user's stored page data disappear. |
| `startPath` | string | no | `/` | The path of the first page, loaded once the worker has sent `ready`. Must start with `/`. |
| `noStorePaths` | array of strings | no | `[]` | Path prefixes (each starting with `/`, for example `"/api/"`). A response under one of them gets `Cache-Control: no-store` **if the worker sent neither `Cache-Control` nor `Expires`**. A header you set yourself always wins. The prefixes are compared with the percent-decoded path, so `/%61pi/x` is under `"/api/"`: write them decoded. |
| `dev` | object | no | | See [`dev`](#dev). |
| `webview` | object | no | | See [`webview`](#webview). |
| `menu` | object | no | | See [`menu`](#menu). |
| `deepLinks` | object | no | | Opt in to deep links and a single running instance. See [`deepLinks`](#deeplinks). Absent: neither exists. |
| `notifications` | object | no | | Opt in to system notifications. See [`notifications`](#notifications). Absent: the notification endpoints are `404` and the shell registers nothing with the system. |
| `logDir` | string | no | `"auto"` | Where the log goes: `"auto"` for the platform's log directory, or a path. A relative path is resolved against the [worker's working directory](#where-the-shell-looks-for-it): the app directory with `--dev`, the manifest's directory once packaged. Use one for development only: a packaged app is often installed where the user cannot write (`/opt/<name>` from a `.deb` or `.rpm`), and then there is no log file at all. See [Troubleshooting](troubleshooting.md#logs). |

## `window`

Sizes are logical pixels, integers from 1 to 32767.

| Member | Type | Required | Default | Meaning |
|---|---|---|---|---|
| `width` | integer | **yes** | | Initial width |
| `height` | integer | **yes** | | Initial height |
| `minWidth` | integer | no | | The user cannot resize below this |
| `minHeight` | integer | no | | |
| `theme` | `"light"`, `"dark"` or `"system"` | no | `"system"` | The window decoration (title bar) theme at start. The page can change it with `setWindowTheme()`. |

## `worker`

| Member | Type | Required | Default | Meaning |
|---|---|---|---|---|
| `binary` | string | **yes** | | The worker executable's file name. In a package the shell looks for it **beside the shell executable** (`Contents/MacOS` in a macOS bundle). On Windows `.exe` is added if the name has no extension. It is not used in `--dev`, but it names the packaged worker, so choose it now. If the file is missing the shell shows an alert. It must be a plain name, never a path: letters, digits, `.`, `_` and `-`, not starting with `.`, up to 255 characters (so no `/`, `\`, `:`, `..` or spaces). Why: the shell would run whatever that path named, and a program outside the package is one the packager neither built nor signed. The packager also names the worker stub and its `.phar` after this value. |
| `args` | array of strings | no | `[]` | Arguments passed to the packaged worker. |
| `readyTimeoutMs` | integer | no | `15000` | How long the worker has to send its `ready` frame. 1000–600000. A worker that is not ready in time is a fatal start-up failure. |
| `maxBodyBytes` | integer | no | `134217728` (128 MiB) | The largest body, per direction. 1048576 to 2^53 − 1. The shell passes it to the worker as the `SHELL_MAX_BODY_BYTES` environment variable, which `Worker::run()` honours. A larger request is answered `413 body_too_large` by the shell. |
| `restart.max` | integer | no | `3` | Worker restarts allowed within `restart.windowSeconds`. 0–100. One crash more is fatal: the shell shows an alert with the tail of the worker's stderr and quits. A failure *before the first `ready`* is always fatal. |
| `restart.windowSeconds` | integer | no | `60` | 1–86400. |

## `dev`

Only used with `--dev`.

| Member | Type | Meaning |
|---|---|---|
| `worker` | array of strings (at least one) | The worker command, run with the app directory as its working directory, for example `["php", "bin/worker.php"]`. Required for `--dev`. |

## `webview`

| Member | Type | Default | Meaning |
|---|---|---|---|
| `contextMenu` | boolean | `true` | Whether the webview's native right-click menu is available. It carries the spelling suggestions, so turn it off only if you provide your own. |
| `devtools` | boolean or `"env:NAME"` | `false` | The web inspector. `true` always, `false` never, `"env:NAME"` only when the environment variable `NAME` is set to something non-empty other than `0`. The `env:` form lets you keep it off for users and turn it on for yourself without rebuilding. |
| `spellCheck` | boolean | `true` | Turns on the webview's spell checker. Your page still decides per element with the `spellcheck` attribute. |
| `frameGuard` | boolean | `true` | Only your app may show its pages in a frame: a foreign page your app embeds (an article's `<iframe>`) cannot frame them to overlay them. `false` lets any page frame your pages and, on macOS (and in the experimental [iPadOS host](ios.md)), lets a foreign frame load and request your app's URLs. Turn it off only when your app has controls of its own. See [The PHP worker](php-worker.md#who-may-frame-your-pages). |
| `backgroundThrottling` | boolean | `true` | `false` keeps the page's timers running while the window is hidden, minimised or covered, for an app that checks for things in the background. macOS: the webview is told neither to suspend nor to throttle the page (without this a hidden page's timers stop after a while); Windows: Chromium's background timer throttling is turned off; Linux: there is nothing to turn off. `true` leaves each webview's own policy. It costs some power while the window is hidden, and is separate from [`notifications`](#notifications). |
| `dmabufRenderer` | `"auto"`, `"on"` or `"off"` | `"auto"` | **Linux only.** WebKitGTK's DMA-BUF renderer. `"auto"` turns it off when NVIDIA's proprietary driver is loaded, where it can leave the window blank. The user's own `WEBKIT_DISABLE_DMABUF_RENDERER` environment variable always wins. |

## `menu`

| Member | Type | Default | Meaning |
|---|---|---|---|
| `preset` | `"standard"` or `"none"` | `"standard"` | `"standard"`: on macOS the application, Edit and Window menus; on Linux and Windows no menu bar. `"none"`: no menus anywhere. |
| `reservedChords` | array of strings | `[]` | Key chords your page owns: the shell never binds them to a menu item, so they always reach the page (see [Keyboard shortcuts and menus](javascript.md#keyboard-shortcuts-and-menus)). Format: zero or more modifiers from `CmdOrCtrl`, `Cmd`, `Ctrl`, `Alt`, `Shift`, `Super`, then a key, joined by `+`: `"CmdOrCtrl+Shift+V"`. No duplicates. Only macOS has menu accelerators, so the list has no effect on Linux and Windows. On macOS `CmdOrCtrl` and `Super` mean Cmd, and a chord whose key is more than one character (`"Cmd+F12"`) passes validation but is silently ignored. |

> [!NOTE]
> **Custom application menus are not supported.** The only choice is between the standard menus and none. To give your
> users a menu, build it in the page.

## `deepLinks`

Lets the operating system open your app with a URL (`myapp://ticket/42`) and hands the URL to your page. It also makes
the app **single-instance**: launching it again focuses the window that is already open, and passes it the URL.
**Linux and macOS only** for the operating-system parts. On Windows the operating system does not open the app with these URLs yet (no scheme registration, no single instance); only a positional `scheme://…` argument on the command line and notification clicks deliver them.

| Member | Type | Meaning |
|---|---|---|
| `schemes` | array of strings (1–8) | The URL schemes your app answers to. Each is lower case, starts with a letter, then letters, digits, `+`, `.` or `-`, 2 to 32 characters, with no duplicates. `about`, `blob`, `data`, `file`, `ftp`, `http`, `https`, `javascript`, `mailto`, `resource`, `view-source`, `ws` and `wss` are not allowed, and neither is the manifest's own `scheme`. |

The packager registers the schemes with the system (`CFBundleURLTypes` on macOS, a `MimeType=x-scheme-handler/…` desktop
entry on Linux; see [Packaging](packaging.md)). The shell accepts one positional argument, a URL of one of these
schemes (`myapp --dev . myapp://ticket/42`, or the `%u` of a desktop entry); anything else exits with status 78.
Your page collects the URLs with [`GrafidaShell.onOpenUrl()`](javascript.md#deep-links).

> [!WARNING]
> **A deep link is untrusted input.** Any web page can make the system open `myapp://…`. The shell checks the scheme and
> the length (2048 bytes) and passes the URL on unchanged; deciding what it means is up to your app, which should treat it
> as it would a query string. See the [security model](security-model.md#deep-links-and-the-single-instance).

## `notifications`

Opts in to system notifications: [`GrafidaShell.notify()`](javascript.md#notifications). `{}` is enough.

| Member | Type | Default | Meaning |
|---|---|---|---|
| `sound` | boolean | `true` | Whether a notification plays the system's default sound. |

Opting in has these effects:

* **macOS**: the shell uses `UNUserNotificationCenter`, and asks the user for permission the first time (or when the page
  calls `requestNotificationPermission()`). It works only in the packaged `.app`: `--dev` reports `unbundled`.
* **Linux**: the shell talks to the session bus's `org.freedesktop.Notifications` and sets the `desktop-entry` hint to
  the manifest `id`. [shell-packager](packaging.md) 0.8.0 and later adds `X-GNOME-UsesNotifications=true` to the desktop
  entry.
* **Windows**: the first notification registers the manifest `id` as the app's AppUserModelID under
  `HKCU\Software\Classes\AppUserModelId\<id>` (name and icon, for this user only, without elevation).

A notification's `url` must be one of the [`deepLinks`](#deeplinks) schemes. See the
[security model](security-model.md#notifications).

## Rules of thumb

* **Decide `id`, `scheme` and `dataDir` before the first release.** They are the app's identity to the operating system
  and to the webview's storage.
* The manifest ships inside the package, as a plain file the user can read (and edit).
  Never put secrets in it.
* The packager reads the same file: `id`, `title` and `worker.binary` name the package contents, so the shell and the
  package cannot disagree. See [Packaging](packaging.md).
* Do not add your own members. To configure your app, use your own config file.

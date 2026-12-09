# Linux notes

Moved from the root `AGENTS.md`; same rules, loaded on demand.

- **On Linux the shell builds the WebKitGTK webview itself; wry is not used there.** wry's WebKit
  context is crate-private, so the scheme, the data directories and the sandbox could only be set
  after wry had created the webview, and `set_sandbox_enabled()` is a *fatal* error once a web process
  exists. `src/linux/` does it in WebKit's order: context (data manager, sandbox, spelling, scheme,
  security manager: secure **and** CORS-enabled) → webview → load the start URL after `ready`.
  The sandbox is verifiably on (`WebKitWebProcess`
  under `bwrap`); dialogs run in the UI process, outside it.
- **Every `shell://` request is parked in a UI-thread map and completed from it on the UI thread**
  (`linux/scheme.rs`). The body is read asynchronously on the main loop in 1 MiB chunks **to EOF**,
  and reading stops past `maxBodyBytes` → `413`. The responder only posts `(id, response)` through
  the tao event loop. `content-length`/`transfer-encoding` from the worker are dropped (B is the
  length).
- **The shell reads the clipboard for the app, and takes file drops for it**, because it is the
  process that owns the window and the page is sandboxed. A request carrying `x-shell-clipboard:
  read` gets the clipboard's text (GTK's own clipboard: no `wl-paste`/`xclip`, no prompt) as its
  **body**, with `x-shell-clipboard: text`; any other value of that header from the page is dropped,
  so a page cannot pass its own text off as the clipboard. A **file drag** (`text/uri-list` without
  `text/html`) is taken in GTK's drag signals *before* WebKit's class handlers (they are RUN_LAST),
  because the sandboxed web process cannot read the user's files — WebKit would hand the page only
  the `file://` URI. The shell issues tokens for the files and dispatches `shell:drop`
  (`{files: [{token, name, size}], x, y}`) into the page; a link or image dragged out of a browser
  (it offers `text/html`) and any drag within the page stay WebKit's. The automation channel's
  `drop` command delivers a drop the same way, since a native drag cannot be scripted on Wayland.
- **The navigation policy is layered, because WebKitGTK cannot tell a main-frame navigation from a
  subframe one** (`src/navigation.rs`). A navigation *action* off-origin is cancelled only when it
  carries a **user gesture** (then http(s) opens in the OS browser); a gesture-less one may be an
  embed loading in its `<iframe>` and is let through, and the main-frame **response** check
  (`is_main_frame_main_resource`) refuses anything off-origin before it renders. "User" is the
  gesture alone: `el.click()` from a script is a `LinkClicked` navigation too. `create` (window.open)
  never makes a window. Downloads and the context-menu items that navigate, reload, open windows or
  download are removed. A foreign frame *can* be sent to the app here (no source frame is known),
  so with `webview.frameGuard` on the webview's `UserContentManager` carries
  `navigation::frame_buster` (all frames, document start): WebKit ignores `frame-ancestors` on a
  scheme response on macOS, and WebKitGTK shares that code path (security.md L1).
- **Deep links (`src/deeplink.rs`, manifest `deepLinks`)**: `xdg-open myapp://…` runs the desktop entry's
  `Exec=<launcher> %u`, so the URL is the shell's one positional argument (`cli.rs`); the single-instance
  socket (`$XDG_RUNTIME_DIR/<id>/instance.sock`, else `<data dir>/run/`) forwards it to the running shell,
  whose `UserEvent::Open` calls `present()`. Under Wayland (GNOME) focus-stealing prevention may only flash
  the window: documented, not fought. Not yet run on a Linux machine (the first implementation was written
  and tested on macOS): `scripts/dev/deeplinks.sh` is the check to run there.
- **On KDE Plasma the title bar is KWin's, so the window theme is told to KWin too**
  (`src/linux/decoration.rs`). tao's `set_theme` only sets GTK's `gtk-application-prefer-dark-theme`,
  which reaches a title bar GTK draws (GNOME's) and not one KWin draws: on Plasma it stayed light in a
  dark app (grafida/grafida#92). Each theme change also sends Breeze's light or dark colour scheme
  (an absolute path found in the XDG data dirs; `system` = the empty name, the user's own) through
  `org_kde_kwin_server_decoration_palette` over GDK's own `wl_display`/`wl_surface` (a foreign-display
  wayland-client backend, so no new library), or as `_KDE_NET_WM_COLOR_SCHEME` (`STRING`) on X11,
  only when `XDG_CURRENT_DESKTOP` has `KDE`. Without the global (GNOME, wlroots) nothing is sent.
- **Process-wide settings go in `linux::environment::prepare()`, called from `main()` before any
  thread exists** (it sets environment variables): the program name = the manifest `id` (GTK's
  Wayland `app_id` and X11 `WM_CLASS`, so a packaged app's desktop entry must be named
  `<id>.desktop`), and `WEBKIT_DISABLE_DMABUF_RENDERER` per `webview.dmabufRenderer`. The user's
  own value of that variable always wins.
- **Notifications (`src/linux/notify.rs`) are `org.freedesktop.Notifications` over gio's D-Bus API**: no new crate and no
  new NEEDED library. Everything is asynchronous (`DBusConnection::call`, `signal_subscribe`) on the GTK main context
  tao drives; never `call_sync` from a notification (only `bus_get_sync`, a local connect). `GetCapabilities` (3 s)
  decides `no_service` (not cached when it fails: most daemons are D-Bus activatable) and whether `actions` and
  `body-markup` exist (the body is escaped when it does; the summary never is). The signals are `ActionInvoked` (only
  `default`, only for ids this shell created), `ActivationToken` (spec 1.2, arrives before `ActionInvoked`) and
  `NotificationClosed`. On a click the token goes to `gtk_window().set_startup_id()` before the window is raised, so a
  Wayland compositor accepts the focus request (xdg-activation). **A click after the app quit is not supported**:
  `ActionInvoked` goes to a D-Bus connection that no longer exists.
- **`webview.backgroundThrottling` has nothing to set on WebKitGTK** (no RunningBoard, no process suspension, no public
  setting); the shell logs that once. `scripts/dev/timers.sh` shows it.

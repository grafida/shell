# The JavaScript side

Your page is ordinary web content running in the system webview (WebView2 on Windows, WKWebView on macOS, WebKitGTK on
Linux). It talks to your PHP worker with `fetch()`, XHR or form posts against its own origin, `<scheme>://app`. That
needs nothing special.

What a webview cannot do is reach the desktop: pick a file, show a save dialog, read the clipboard, open a link in the
user's browser. For that the shell answers a small set of reserved URLs under `/_native/`, and the
`shell.js` helper from [grafida/shell-php](https://github.com/grafida/shell-php) wraps them in a `GrafidaShell` object.

## Loading `shell.js`

Serve the file from your own origin and load it before your code (see
[Serving `shell.js`](php-worker.md#serving-shelljs)):

```html
<script src="/shell.js"></script>
```

It is a classic script, not a module, and defines the global `GrafidaShell` (frozen). Every call returns a promise.

## Are we inside the shell?

```js
if (await GrafidaShell.available()) {
    // running in Grafida Shell
}
```

`available()` asks the shell once per page, caches the answer, and never rejects. If you also serve your app in a
browser, or from another host, use it to pick a web fallback. If your app only ever runs in the shell, you can skip it.

`await GrafidaShell.info()` returns `{shell, protocol, platform, arch, webview}`: the shell's version, the protocol
version, `"linux"` / `"macos"` / `"windows"`, the CPU architecture, and the webview's version.

## Handling errors

Two error classes, which mean different things:

| Class | Meaning | What to do |
|---|---|---|
| `GrafidaShell.ShellUnavailableError` | The page is **not** hosted by the shell (a plain browser, another host). `error.status` is the HTTP status of the non-JSON answer, or `0` when the request failed outright | Use your web fallback, or tell the user the feature needs the desktop app |
| `GrafidaShell.ShellError` | The shell is there and **refused** the call. `error.code` says why; `error.status` is the HTTP status; `error.detail` may carry text | Show a message. Do not fall back to the web version. |

```js
try {
    await GrafidaShell.openUrl(url);
} catch (e) {
    if (e instanceof GrafidaShell.ShellError) {
        console.warn('Refused:', e.code);      // e.g. "unsupported_url"
    } else {
        // ShellUnavailableError: not in the shell
    }
}
```

Codes you can meet: `bad_request` (400, malformed arguments), `not_found` (404), `method_not_allowed` (405, with an
`Allow` header naming the endpoint's method), `dialog_busy` (409, a dialog is already open: only one at a time),
`unsupported_url` (400), `unknown_file_token` and `stale_file_token` (400), `open_failed` and `reveal_failed` (500, the
operating system could not do it; `detail` has the reason). The notification codes are in
[Notifications](#notifications).

## Files are tokens, not paths

The page runs in a sandbox and must not learn real file paths. A file dialog therefore returns **tokens**: opaque
strings, valid for the current run of the shell and tied to the file the user picked. You pass the token to your PHP code,
and the shell turns it back into a path on the way.

```js
const result = await GrafidaShell.openFile({
    filters: [{name: 'Images', extensions: ['png', 'jpg']}],
    multiple: false,
});

if (!result.cancelled) {
    const file = result.files[0];             // {token, name, size}

    await fetch('/api/import', {
        method: 'POST',
        headers: GrafidaShell.fileHeaders(file.token),
    });
}
```

`fileHeaders(token)` is `{"X-Shell-File": token}`; the header's name is also `GrafidaShell.FILE_HEADER`. Before the
request reaches the worker the shell:

1. **drops any `X-Shell-File-Path` header the page sent**, so a script cannot forge a path;
2. looks the `X-Shell-File` token up and, if it is good, adds `X-Shell-File-Path: /the/real/path`;
3. removes the token header itself.

If the token is unknown or stale, the shell answers `400 unknown_file_token` or `400 stale_file_token` itself and your
worker never sees the request. It does the same with `400 bad_file_token` when the request carries more than one
`X-Shell-File` value (send one token per request), and with `400 unsupported_path` when the file's path cannot be put
in a header: it contains a line break or a NUL, or (on Linux) is not valid UTF-8. These come back to your own `fetch()`
as a JSON body, `{"error": "<code>"}`, not as a `ShellError`. Your PHP code reads the path from the header and does the
real work:

```php
$path = $request->header('X-Shell-File-Path');   // null when no token was sent
```

A script injected into the page can therefore only use files the user chose in this session. Treat `X-Shell-File-Path`
as the only trustworthy source of a path, and never accept a path from the request body.

## The calls

### Dialogs

| Call | Returns |
|---|---|
| `openFile({filters, multiple})` | `{cancelled: true}` or `{files: [{token, name, size}, …]}` |
| `selectFolder()` | `{cancelled: true}` or `{folder: {token, name}}` |
| `saveFile({suggestedName, filters})` | `{cancelled: true}` or `{file: {token, name}}` |

`filters` is a list of `{name: 'Images', extensions: ['png', 'jpg']}`; a leading dot in an extension is ignored. Leave it
out for no filter. The dialog is the operating system's own.

`saveFile` only chooses a destination. It does not create or write the file (the file may not exist yet). Send the
token to your worker, which writes to the path it receives in `X-Shell-File-Path`:

```js
const target = await GrafidaShell.saveFile({suggestedName: 'report.csv'});

if (!target.cancelled) {
    await fetch('/api/export', {method: 'POST', headers: GrafidaShell.fileHeaders(target.file.token)});
}
```

On Linux, dialogs go through the XDG Desktop Portal (falling back to `zenity`); see the
[system requirements](packaging.md#system-requirements).

### Dropped files

Files dropped on the window are taken by the shell (the web process cannot read them). Register a handler:

```js
const stop = GrafidaShell.onDrop(({files, x, y}) => {
    for (const f of files) {
        // f is {token, name, size}; x, y are viewport coordinates of the drop
        fetch('/api/import', {method: 'POST', headers: GrafidaShell.fileHeaders(f.token)});
    }
});
// later: stop();
```

Internally this is a `shell:drop` event on `window` whose `detail` is `{files, x, y}`. It never fires outside the shell.

### Deep links

If the [manifest](manifest.md#deeplinks) has `deepLinks`, the operating system can open the app with a URL, or hand one
to the running app (which the shell brings to the front). Subscribe to receive them:

```js
const stop = await GrafidaShell.onOpenUrl((url) => {
    // url is e.g. "myapp://ticket/42?import=draft", exactly as the system passed it
    router.go(parseMyAppUrl(url));
});
// later: stop();
```

* Every URL is delivered **once**. URLs that arrived before you subscribed (the app was started by a link, and the page
  was not ready) are delivered first, so subscribe once your handler can act. With no subscriber the shell keeps the
  newest 16.
* The promise rejects with `ShellUnavailableError` outside the shell, and with a `ShellError` whose code is `not_found`
  when the manifest has no `deepLinks`.
* **The URL is untrusted input**: any web page can make the system open `myapp://…`. Treat it like a query string; do
  not put a file path or a command in it, and never do something destructive because a URL asked for it.
* Internally the shell queues the URL and dispatches a `shell:open-url` event on `window` (`detail: {url}`), and
  `onOpenUrl` collects the queue with `POST _native/open-urls`. Under Wayland (GNOME in particular) the compositor may
  only flash the window instead of focusing it.

### Notifications

If the [manifest](manifest.md#notifications) has `notifications`, the page can show system notifications (macOS
Notification Center, a freedesktop notification daemon on Linux, toasts on Windows). Needs shell 0.5.0 and shell-php
0.4.0.

```js
const status = await GrafidaShell.notificationStatus();
if (status.supported) {
    // Subscribe first: a click that arrives before you subscribe waits in the shell's queue.
    await GrafidaShell.onOpenUrl((url) => router.go(parseMyAppUrl(url)));

    // From a settings toggle, not from the first background notification: on macOS this shows the system prompt.
    const asked = await GrafidaShell.requestNotificationPermission();

    if (asked.permission === 'granted') {
        try {
            const {id} = await GrafidaShell.notify({title: 'Ticket 42', body: 'The customer replied.', url: 'myapp://ticket/42'});
        } catch (e) {
            if (e instanceof GrafidaShell.ShellError) {
                console.warn('Not shown:', e.code, e.detail);
            }
        }
    }
} else {
    // status.reason says why: see the table below
}
```

* `notificationStatus()` and `requestNotificationPermission()` **never reject**, and `notificationStatus()` never shows a
  prompt. Both resolve to `{supported, permission, reason, clicks}`:
  * `permission` is `granted`, `denied`, `prompt` (macOS and the experimental [iPadOS host](ios.md): the user has not been asked yet) or `unsupported`. On Linux it
    is `granted` whenever a notification server answers, and never `denied`: GNOME's per-app switch drops notifications
    silently, and the shell cannot see it;
    `supported` is `permission !== 'unsupported'`.
  * `clicks` says whether clicking a notification will reach the page: `true` on macOS and Windows, on Linux whether
    the notification server lists the `actions` capability, and `false` when unsupported.
  * `reason` is `null` when supported, and otherwise one of: `no_shell` (the page is not hosted by the shell),
    `not_enabled` (the manifest has no `notifications`, or the shell is older than 0.5.0), `unbundled` (macOS, the app
    is not running from an `.app`: this includes a `--dev` run), `no_service` (Linux: no session bus, or nothing
    answers `org.freedesktop.Notifications`: a bare window manager needs a daemon such as dunst or mako),
    `unavailable` (Windows, or any other platform failure), or the code of a `ShellError`.
* `notificationStatus()` asks the system every time (nothing is cached), but **nothing tells your page when the user
  changes the setting** in System Settings or Windows' Settings: the system has no event for it. Call it again when
  the window gets focus, which is when the user comes back from there:
  ```js
  addEventListener('focus', refresh);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });
  ```
* `requestNotificationPermission()` shows the system prompt where there is one (macOS, and the experimental iPadOS
  host) and the user has not answered yet; elsewhere it answers what `notificationStatus()` would. `notify()` also asks
  first there if the permission is not determined yet, and then waits for the user.
* `notify({title, body?, url?})` resolves to `{id}` (16 hex characters). The text is **plain text**: control characters
  become spaces, and the bidirectional embedding, override and isolate characters (U+202A to U+202E and U+2066 to U+2069)
  are removed (other format characters, such as the joiners in emoji, stay). A body keeps its line breaks, at most two
  in a row, and U+2028 and U+2029 count as line breaks; the title is cut to 200 characters and the body
  to 1000, each ending in `…` when cut. An empty title is refused.
* `url` must be one of your [deep links](#deep-links): a URL of one of the manifest's `deepLinks.schemes`. Without
  `deepLinks`, any `url` is refused.
* **A click always brings the window forward.** With a `url`, it is delivered exactly like an external deep link, to the
  handlers subscribed with `onOpenUrl()`, once. A page that wants notification clicks must subscribe with `onOpenUrl()`.
* At most 30 notifications are accepted in 60 seconds; send one summary notification when a check finds many things.

`notify()` rejects with `ShellUnavailableError` outside the shell, and otherwise with a `ShellError`:

| `error.code` | Status | When |
|---|---|---|
| `not_found` | 404 | The manifest has no `notifications` (or the shell is older than 0.5.0). |
| `bad_request` | 400 | The body is not an object; `title` is missing, not a string, or empty after cleaning; `body` or `url` has the wrong type. |
| `unsupported_url` | 400 | `url` is not a URL of one of the manifest's `deepLinks.schemes`. |
| `notifications_unsupported` | 503 | The platform or build cannot show notifications; `error.detail` is `unbundled`, `no_service` or `unavailable`. |
| `notifications_denied` | 403 | The user (or a policy) turned notifications off for the app, or refused the prompt. |
| `too_many_notifications` | 429 | More than 30 notifications in the last 60 seconds. |
| `notify_failed` | 500 | The platform refused this one; `error.detail` is its message. |

Per platform:

* **macOS** needs the packaged `.app` (ad-hoc signing is enough locally). Run with `--dev`, the status is `unsupported`
  with the reason `unbundled`. Banners show **while the app is frontmost** too: decide in the page whether to notify
  when the window has the focus. A click on a notification of an app that has quit starts the app again, and the URL
  reaches `onOpenUrl()` once the page has subscribed.
* **Linux** talks to `org.freedesktop.Notifications`. Without the server's `actions` capability the notification
  shows, but a click cannot reach the page (`clicks` is `false`). Under Wayland (GNOME in particular) the compositor
  may only flash the window instead of focusing it. A server that sends no `ActivationToken` with the click (GNOME 42,
  e.g. Ubuntu 22.04) leaves the window where it is: the URL still reaches the page, and GNOME shows its own "is ready"
  banner instead of raising the window. **A click after the app has quit is not supported**: the click goes
  to a connection that no longer exists, and depending on the desktop it starts the app at its start page without the
  URL, or does nothing.
* **Windows** shows a toast under the app's AppUserModelID (the manifest `id`), which the shell registers for the user
  under `HKCU\Software\Classes\AppUserModelId\<id>`. Windows may refuse to give the app the foreground after a
  click on a toast and only flash its taskbar button. **A click after the app has quit, or on a toast in Action
  Center that has left the screen, may do nothing**: Windows has no deep-link registration or single instance in the
  shell yet.

Closing the window quits the app on every platform, and then no notification is sent: a page can only notify while
the app is running.

### Clipboard

```js
const response = await fetch('/api/paste', {method: 'POST', headers: GrafidaShell.clipboardHeaders()});
```

`clipboardHeaders()` is `{"X-Shell-Clipboard": "read"}`; the header's name is also `GrafidaShell.CLIPBOARD_HEADER`.
The shell replaces the request **body** with the clipboard's
text (empty if it holds none), replaces the header with `X-Shell-Clipboard: text`, and forwards it. Read the text from
`$request->body`. There is no prompt and no helper tool.

> [!IMPORTANT]
> **Any script in your page can read the clipboard this way, at any time, without a click or a prompt.** This is by
> design: it is what clipboard integration in a desktop app means. A foreign page embedded in yours cannot do it,
> because the custom header forces a CORS preflight that the shell refuses. A cross-site scripting hole in your own
> page, however, lets an attacker read whatever the user copies. See the [security model](security-model.md).

### Opening and revealing

| Call | What it does |
|---|---|
| `openUrl(url)` | Opens an `http://` or `https://` URL in the user's default browser, re-serialised as a browser would (`"` percent-encoded, `\` a `/` in the path and `%5C` elsewhere, the host lower-cased). Any other scheme, a URL containing whitespace or control characters, credentials (`user@`), or no host is refused with `unsupported_url`. |
| `reveal(token)` | Shows a picked file or folder in the system file manager. |

### The window

| Call | What it does |
|---|---|
| `setWindowTitle(title)` | Sets the title bar text. |
| `setWindowTheme('light' \| 'dark' \| 'system')` | Sets the title bar and window decoration theme. The page's own colours are your CSS. |
| `quit()` | Closes the window. The worker sees end of input and exits. |

The initial title and theme come from the [manifest](manifest.md).

## Links and navigation

The page may navigate within `<scheme>://app`. If the user clicks a link, submits a form or calls `window.open` to
somewhere else:

* an **`http`/`https`** destination is cancelled and opened in the user's browser;
* anything else (`file:`, `mailto:`, another scheme) is refused.

Embedded `<iframe>`s load normally, but a request carrying a foreign `Origin` header, or `Sec-Fetch-Site: cross-site`,
is answered `403 cross_origin` by the shell. Not every webview sends `Sec-Fetch-Site` (WKWebView on macOS does not), and
browsers send no `Origin` on a plain GET, so keep your GET handlers side-effect free: change state with `POST` plus a
custom header, which forces a CORS preflight that the shell refuses from a foreign page. On macOS (and in the experimental iPadOS host) the shell also
refuses any request for `<scheme>://app` made from a foreign frame (its navigation, an `<img>`, a `fetch`), since
there it can see which frame asked. Nor can a foreign frame show your pages inside itself: a script the shell puts
into every frame empties one of your pages that has a foreign frame above it, before your own scripts run. Your own
`about:blank` and `srcdoc` frames, and your pages inside them, are left alone. The manifest's `webview.frameGuard`
turns this off (see [The PHP worker](php-worker.md#who-may-frame-your-pages)).

> [!NOTE]
> **On Linux, a refused navigation may already have reached the website.** When a script, rather than the user's
> click, sends the window to a website, the shell refuses it. On macOS and Windows that happens before any request is
> made. On Linux, WebKitGTK does not tell the shell, when a navigation starts, whether it is for the window or for an
> embedded frame, and an embed must be allowed to load its own pages. So the shell refuses the navigation when the
> response arrives, before anything is shown. By then the site has seen the request: the DNS lookup, the connection,
> the URL and the request headers. The shell cannot avoid this without blocking every embedded frame.
>
> It gives your page no new power: unless your worker sends a `Content-Security-Policy`, your page may `fetch()` any
> URL anyway. If you need to limit what the page may contact, send one (`connect-src`, `img-src`, `frame-src`, …).
> No CSP directive limits where the window itself navigates.

Do your outbound HTTP (calling a remote service) from PHP, where you control the client and the credentials, not from
page JavaScript.

## Keyboard shortcuts and menus

On Linux and Windows the shell has no menu bar, and on macOS it has the standard application, Edit and Window menus
(`menu.preset`, see the [manifest](manifest.md#menu)). On macOS a key that a menu item binds is routed this way:

* **Edit shortcuts** (undo, redo, cut, copy, paste, select all, spelling) go to your page first. If your handler calls
  `preventDefault()`, the menu never sees the key; otherwise the menu's native command runs. A rich editor can
  therefore keep its own Cmd+Z.
* **Application and Window shortcuts** (Quit, Hide, Minimize, …) go to the menu first, so a page cannot stop the app
  from quitting.
* Any other key goes to your page.

If your page implements a shortcut that a menu item would otherwise take, list its chord in `menu.reservedChords`, so
the shell never binds it.

On macOS, with `menu.preset` `"standard"`, the application menu has an **About** `<title>` item (`title` from the
manifest). The shell has no About panel of its own: the item dispatches a `shell:about` event on the top-level page's
`window`, a plain `CustomEvent` with no `detail`. `shell.js` has no helper for it; listen for it yourself and show your
own About box:

```js
window.addEventListener('shell:about', () => showAboutDialog());
```

If the page does not listen, the item does nothing. On Linux and Windows the event never fires.

> [!NOTE]
> **Custom application menus are not supported.** You cannot add, change or remove menu items. A menu click never
> reaches your PHP code, and About (above) is the only item that reaches your page. If your app needs a menu, build it
> in HTML and CSS inside the page.

## Raw endpoints

You do not need the helper to call the native endpoints. Each is `<scheme>://app/_native/<endpoint>`, JSON in and out,
never cached, and does not reach your worker:

| Method | Endpoint | Body | Success |
|---|---|---|---|
| GET | `info` | | `{shell, protocol, platform, arch, webview}` |
| POST | `dialog/open-file` | `{filters?, multiple?}` | `{cancelled:true}` or `{files:[…]}` |
| POST | `dialog/select-folder` | | `{cancelled:true}` or `{folder:{…}}` |
| POST | `dialog/save-file` | `{suggestedName?, filters?}` | `{cancelled:true}` or `{file:{…}}` |
| POST | `open-url` | `{url}` | `{"ok":true}` |
| POST | `reveal` | `{token}` | `{"ok":true}` |
| POST | `window/theme` | `{theme}` | `{"ok":true}` |
| POST | `window/title` | `{title}` | `{"ok":true}` |
| POST | `quit` | | `{"ok":true}` |
| GET | `notifications` | | `{supported, permission, reason, clicks}`. Only when the manifest has `notifications`; otherwise `404 not_found`. |
| POST | `notifications/permission` | | The same shape; shows the system prompt on macOS (and the experimental iPadOS host) if the user has not been asked (and waits for the answer). Same `404` rule. |
| POST | `notify` | `{title, body?, url?}` | `{id}`, or an error from [the table](#notifications). Same `404` rule. |
| POST | `open-urls` | | `{urls:[…]}`: the deep links not collected yet, oldest first, and the queue is emptied. Only when the manifest has `deepLinks`; otherwise `404 not_found`. |

Errors are `{"error": "<code>"}` with the HTTP status noted above. An unknown endpoint is `404 not_found`; the wrong
method is `405 method_not_allowed`. The path `/_native/` is reserved: do not use it for routes of your own.

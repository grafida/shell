# Security model

This page says what the shell trusts, what it protects against, and what it leaves to you. Read it before you put
foreign content (an embedded video, an article's `<iframe>`) inside your app, or handle anything sensitive in it.

## Who is trusted

| Who | Trusted? | What the shell does about it |
|---|---|---|
| **You, the app's developer**: the manifest, the worker, the page | Yes | Nothing. The worker runs with the user's own rights and can do anything the user can. A user who installs your app trusts *you*, so the shell does not defend the user against your code. |
| **Your page**: scripts running at `<scheme>://app` | Yes | It may call every native endpoint and every route of your worker. |
| **Foreign content inside your page**: an `<iframe>` showing another site | No | It cannot use the native endpoints that do anything (they are all `POST`), call your worker's `POST` routes, show your pages inside its own frame (unless you set `webview.frameGuard` to `false`, which lets any page frame yours), or open the browser or a window without a click. On some platforms it **can** still send `GET` requests to your app, which is why your `GET` handlers must change nothing. See [Links and navigation](javascript.md#links-and-navigation). |
| **Other user accounts on the same computer** | No | The webview's data and the log are kept in the user's own directories (under their home folder or Windows profile), and on Linux and macOS the shell makes the log files readable by their owner only. |
| **The user's administrator, or other software running as the user** | Out of scope | It can read the user's files, attach a debugger or change the webview's settings. No desktop app can defend against that. |

The worker and the page are both your code, so the line the shell defends runs between them and *everything else*:
mainly foreign content embedded in the page.

## What this means for your code

* **A cross-site scripting (XSS) hole in your page gives the attacker everything your page can do.** That includes
  reading the clipboard at any moment without a click or a prompt (see [Clipboard](javascript.md#clipboard)),
  opening file dialogs, and calling every route of your worker. Escape whatever you put into HTML, especially content
  that came from the network or from a document the user opened.
* **Keep `GET` handlers free of side effects.** Change state with `POST` and a custom header. Not every webview tells
  the shell which frame sent a request, and a `GET` from a foreign frame may carry no `Origin`. The shell answers
  `403 cross_origin` to a request with a foreign `Origin`, and to one with no `Origin` that says
  `Sec-Fetch-Site: cross-site`. WKWebView (macOS, and the experimental iPadOS host) does not send that header; there the shell refuses a foreign
  frame's requests by the frame they come from instead, unless `webview.frameGuard` is `false` (see
  [Links and navigation](javascript.md#links-and-navigation)).
* **Never take a file path from the page.** Files reach your worker as tokens that the shell resolves itself (see
  [Files are tokens, not paths](javascript.md#files-are-tokens-not-paths)).
* **Your worker's stderr goes to the log.** Do not write passwords or keys there. The log is readable by the user's
  account only (Linux and macOS), but users send logs with bug reports.
* **A refused navigation may still have reached the network.** On Linux, a script-driven navigation of the window to
  a website is stopped after the request has gone out. See [Links and navigation](javascript.md#links-and-navigation).
  If you need to limit what your page may contact, send a `Content-Security-Policy` from your worker.

## Deep links and the single instance

Only an app whose manifest has [`deepLinks`](manifest.md#deeplinks) has either.

* **A deep link is untrusted input.** Any web page, mail or document can make the operating system launch
  `myapp://…`, so the URL comes from whoever wrote that page, not from the user. The shell checks that it is one of the
  manifest's schemes, at most 2048 bytes, with no control character or whitespace, and passes it on unchanged. It never
  acts on it. Make your app decide: accept an identifier (`myapp://ticket/42`) and fetch what it names yourself; never
  put a file path, a command or a token in a URL, and never do something destructive or irreversible only because a URL
  asked for it.
* **The single instance is a socket only its user can reach.** On Linux it is `$XDG_RUNTIME_DIR/<id>/instance.sock`
  (with no runtime directory, `$XDG_DATA_HOME/<dataDir>/run/`), on macOS `~/Library/Application Support/<dataDir>/run/instance.sock`.
  The directory is created `0700` and checked on every start: it must be a real directory (never a symlink) owned by
  the user, and a looser mode is tightened. The socket is `0600`. A second launch sends one line of at most 2048
  bytes; a slower or longer sender is dropped after a second. A stale socket (the first instance was killed) is
  removed only if nothing answers on it and it really is a socket. Other users of the computer cannot connect.
* Software running as the same user can connect and hand the app a URL. That is the same as running the
  `myapp://…` link itself, and is why the URL is untrusted.

## Notifications

Only an app whose manifest has [`notifications`](manifest.md#notifications) has the three endpoints; for any other they
are `404`, the shell registers nothing with the system and installs no delegate.

* **Only the app's own page can call them.** The bridge refuses a foreign `Origin`, a cross-site request and a foreign
  authority before `/_native/*` is reached (the same line that protects every native endpoint), so a foreign frame
  embedded in your page cannot post notifications.
* **Text is plain.** Control characters are replaced, the bidirectional embedding, override and isolate characters (U+202A to U+202E, U+2066 to U+2069) are removed so they cannot reorder the text the system draws after them, U+2028 and U+2029 are line breaks, and the length is limited. On Linux, `&`, `<` and `>` are escaped
  when the server renders markup. On Windows the toast is built through XML DOM calls, so the text cannot add elements,
  actions or a protocol launch. On macOS the strings are not interpreted.
* **A notification's `url` must be one of the manifest's deep-link schemes**, and it is checked again when the click
  arrives. A click can only hand the app's own page one of its own deep links; it never opens a browser or another app.
  The URL is still untrusted input to the page, like any [deep link](#deep-links-and-the-single-instance): it may come
  from the operating system's notification store, written by an earlier version of the app.
* **The rate limit is 30 a minute**, against a buggy page loop.
* **Notifications are visible on the lock screen and in the notification history** (macOS Notification Center, GNOME's
  message tray, Windows Action Center), and macOS stores the URL with the notification. **Never put a secret, a token
  or personal data the user would not want on the lock screen in a title, body or URL.**
* On Windows the shell writes `HKCU\Software\Classes\AppUserModelId\<id>` (per user, no elevation); the sample
  installer removes it on uninstall.

## The shell's releases

* **Ship only the release assets** (`grafida-shell-*` and, on Linux, `grafida-launcher-*` from the release page). The
  packager pins them by version (`shell.version`) and records, in the `shell-package.lock` you commit, the SHA-256 that
  GitHub keeps for each asset; every build checks the files against it (see
  [Packaging](packaging.md#the-lock-file-shell-packagelock)). That hash is GitHub's record, not one you computed: it
  catches a damaged or replaced download, and trusts the repository's releases. Pin an exact version
  (`"version": "0.4.2"`) when you want every build to use the same files whatever is published later.
* **Never ship a `debug-automation-*` build.** The shell's release build produces these debug builds for its own tests. They carry
  a remote-control channel: it is off unless the shell is started with `--automation`, it listens on `127.0.0.1` only,
  and every command needs a random token from a file only the user can read. They are never attached to a release,
  and nothing here tells you to download one.
* The release assets are built and published by the maintainer, on the maintainer's own Mac, from a tag that only the
  maintainer can push, with the toolchain pinned in `rust-toolchain.toml` (`scripts/release/local-release.sh`: Linux in
  an Ubuntu 22.04 container, macOS natively, Windows cross-compiled). No other build service is involved. Trusting the assets means
  trusting the maintainer's build machine and the crates the shell depends on. If that is not enough for you, build the
  shell yourself from the tag.

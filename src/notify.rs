//! System notifications (grafida/shell#2). Opt-in through the manifest's `notifications`; without
//! it the endpoints are `404`, the shell registers nothing with the system and installs no
//! delegate.
//!
//! Trust rules (docs/user/security-model.md):
//!
//! - The page calls the shell directly (`/_native/notify` and its two siblings). The bridge has
//!   already refused a foreign `Origin`, a cross-site request and a foreign authority before
//!   `/_native/*` is reached, so nothing here re-implements that.
//! - A notification's `url` must be a deep link of the app: it has to pass
//!   [`crate::deeplink::accept_url`] with the manifest's `deepLinks.schemes`. It is checked again
//!   when a click delivers it ([`click_url`]).
//! - A click always brings the window forward. With a `url` it also goes through the deep-link
//!   queue, so the page receives it through `onOpenUrl()`, like an external deep link.
//! - Title and body are plain text: [`Notifications::prepare`] replaces control characters and
//!   cuts the length, and each platform makes sure the text is never read as markup.
//!
//! Threading: the bridge (UI thread) validates the request and posts a [`Call`] through the event
//! loop; each platform's `run()` owns a UI-thread [`Backend`] (not `Send`) and hands it the call.
//! The backend answers through `done` callbacks, which may run on any thread. This keeps COM, gio
//! and AppKit-adjacent objects on the UI thread, as for `UserEvent::Dialog`.

use std::{
    collections::VecDeque,
    sync::Mutex,
    time::{Duration, Instant},
};

use serde_json::{Value, json};

use crate::deeplink::{self, DeepLinks};

/// The title is cut to this many characters.
pub const MAX_TITLE_CHARS: usize = 200;
/// The body is cut to this many characters.
pub const MAX_BODY_CHARS: usize = 1000;
/// At most this many notifications are admitted in [`RATE_WINDOW`].
pub const RATE_LIMIT: usize = 30;
pub const RATE_WINDOW: Duration = Duration::from_secs(60);

/// A notification as the platform shows it: already validated and cleaned.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Notification {
    pub id: String,
    pub title: String,
    pub body: String,
    pub url: Option<String>,
    pub sound: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Permission {
    Granted,
    Denied,
    Prompt,
    Unsupported,
}

impl Permission {
    pub fn as_str(self) -> &'static str {
        match self {
            Permission::Granted => "granted",
            Permission::Denied => "denied",
            Permission::Prompt => "prompt",
            Permission::Unsupported => "unsupported",
        }
    }
}

/// What `GET /_native/notifications` answers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Status {
    pub permission: Permission,
    pub reason: Option<&'static str>,
    /// Whether clicking a notification reaches the page.
    pub clicks: bool,
}

impl Status {
    pub fn unsupported(reason: &'static str) -> Status {
        Status {
            permission: Permission::Unsupported,
            reason: Some(reason),
            clicks: false,
        }
    }

    pub fn of(permission: Permission, clicks: bool) -> Status {
        Status {
            permission,
            reason: None,
            clicks,
        }
    }

    pub fn to_json(&self) -> Value {
        json!({
            "supported": self.permission != Permission::Unsupported,
            "permission": self.permission.as_str(),
            "reason": self.reason,
            "clicks": self.clicks,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NotifyError {
    /// The platform or build cannot show notifications; the reason is `unbundled`, `no_service`
    /// or `unavailable`.
    Unsupported(&'static str),
    /// The user (or policy) turned notifications off for the app, or refused the prompt.
    Denied,
    /// The platform refused this one.
    Failed(String),
}

pub type StatusDone = Box<dyn FnOnce(Status) + Send>;
pub type NotifyDone = Box<dyn FnOnce(Result<(), NotifyError>) + Send>;

/// What the bridge posts to the UI thread.
pub enum Call {
    Status(StatusDone),
    RequestPermission(StatusDone),
    Show(Notification, NotifyDone),
}

/// The platform's side, on the UI thread. Every method returns at once and answers through
/// `done`, from any thread.
pub trait Backend {
    /// Never prompts.
    fn status(&self, done: StatusDone);
    /// Prompts only where there is a prompt and no answer yet.
    fn request_permission(&self, done: StatusDone);
    /// Asks for permission first when it is still [`Permission::Prompt`].
    fn show(&self, notification: Notification, done: NotifyDone);
}

pub fn dispatch(backend: &dyn Backend, call: Call) {
    match call {
        Call::Status(done) => backend.status(done),
        Call::RequestPermission(done) => backend.request_permission(done),
        Call::Show(notification, done) => backend.show(notification, done),
    }
}

/// Answers everything with `unsupported` (macOS unbundled; any platform whose backend could not
/// start).
pub struct Unsupported(pub &'static str);

impl Backend for Unsupported {
    fn status(&self, done: StatusDone) {
        done(Status::unsupported(self.0));
    }

    fn request_permission(&self, done: StatusDone) {
        done(Status::unsupported(self.0));
    }

    fn show(&self, _: Notification, done: NotifyDone) {
        done(Err(NotifyError::Unsupported(self.0)));
    }
}

/// What the bridge holds: the rules, and the way to the UI thread.
pub struct Notifications {
    /// `deepLinks.schemes`; empty: no url is allowed.
    schemes: Vec<String>,
    sound: bool,
    post: Box<dyn Fn(Call) + Send + Sync>,
    sent: Mutex<VecDeque<Instant>>,
}

impl Notifications {
    pub fn new(
        schemes: Vec<String>,
        sound: bool,
        post: impl Fn(Call) + Send + Sync + 'static,
    ) -> Self {
        Notifications {
            schemes,
            sound,
            post: Box::new(post),
            sent: Mutex::default(),
        }
    }

    /// Hands a call to the UI thread.
    pub fn post(&self, call: Call) {
        (self.post)(call);
    }

    /// A `POST notify` body as a [`Notification`] with a fresh id, or the error code
    /// (`bad_request`, `unsupported_url`).
    pub fn prepare(&self, body: &Value) -> Result<Notification, &'static str> {
        let title = body
            .get("title")
            .and_then(Value::as_str)
            .ok_or("bad_request")?;
        let title = truncate(clean_title(title).ok_or("bad_request")?, MAX_TITLE_CHARS);

        let body_text = match body.get("body") {
            None | Some(Value::Null) => String::new(),
            Some(Value::String(text)) => truncate(clean_body(text), MAX_BODY_CHARS),
            Some(_) => return Err("bad_request"),
        };

        let url = match body.get("url") {
            None | Some(Value::Null) => None,
            Some(Value::String(url)) => {
                Some(deeplink::accept_url(url, &self.schemes).ok_or("unsupported_url")?)
            }
            Some(_) => return Err("bad_request"),
        };

        Ok(Notification {
            id: new_id(),
            title,
            body: body_text,
            url,
            sound: self.sound,
        })
    }

    /// The rate limit: `true` (and `now` is recorded) when fewer than [`RATE_LIMIT`] were admitted
    /// in the [`RATE_WINDOW`] before `now`.
    pub fn admit(&self, now: Instant) -> bool {
        let mut sent = self.sent.lock().unwrap();
        while sent
            .front()
            .is_some_and(|t| now.saturating_duration_since(*t) >= RATE_WINDOW)
        {
            sent.pop_front();
        }
        if sent.len() >= RATE_LIMIT {
            return false;
        }
        sent.push_back(now);
        true
    }
}

/// A clicked notification's url, checked again against the app's schemes (it may come from the
/// OS's store, written by an earlier version of the app). `None` when absent or refused.
pub fn click_url(url: Option<String>, links: Option<&DeepLinks>) -> Option<String> {
    links.and_then(|links| url.and_then(|url| links.accept(&url)))
}

/// 8 random bytes as 16 lower-case hex characters.
pub fn new_id() -> String {
    crate::tokens::random_hex(8)
}

/// The bidirectional embedding, override and isolate characters (U+202A to U+202E, U+2066 to
/// U+2069): one of them left open reorders everything the OS draws after it. Only these are
/// removed, never all format characters: joiners and variation selectors are part of emoji and of
/// several scripts.
fn is_bidi_control(c: char) -> bool {
    matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
}

/// One line of plain text: control characters (the line break included) are spaces, runs of
/// whitespace collapse, the ends are trimmed. `None` when nothing is left.
fn clean_title(raw: &str) -> Option<String> {
    let spaced: String = raw
        .chars()
        .filter(|c| !is_bidi_control(*c))
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect();
    let title = spaced.split_whitespace().collect::<Vec<_>>().join(" ");
    (!title.is_empty()).then_some(title)
}

/// Plain text with line breaks: `\r\n` and `\r` become `\n`, any other control character a space,
/// the end is trimmed and at most two line breaks in a row are kept.
fn clean_body(raw: &str) -> String {
    let unified = raw
        .replace("\r\n", "\n")
        .replace(['\r', '\u{2028}', '\u{2029}'], "\n");
    let mut out = String::with_capacity(unified.len());
    let mut breaks = 0;
    for c in unified.chars().filter(|c| !is_bidi_control(*c)) {
        if c == '\n' {
            breaks += 1;
            if breaks <= 2 {
                out.push('\n');
            }
            continue;
        }
        breaks = 0;
        out.push(if c.is_control() { ' ' } else { c });
    }
    out.truncate(out.trim_end().len());
    out
}

/// At most `max_chars` characters; a longer text is cut to `max_chars - 1` characters and ends in
/// `…`. Cuts on a character boundary.
fn truncate(text: String, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text;
    }
    let mut cut: String = text.chars().take(max_chars - 1).collect();
    cut.push('…');
    cut
}

/// `HRESULT_FROM_WIN32(ERROR_NOT_FOUND)`.
#[cfg(any(windows, test))]
const HRESULT_NOT_FOUND: i32 = 0x8007_0490_u32 as i32;

/// What a failed `ToastNotifier.Setting()` means. An AppUserModelID that has never shown a toast
/// has no notification settings yet, and Windows 11 answers `0x80070490` (element not found):
/// that is a fresh install, not a broken platform, so it counts as enabled. Anything else is
/// `unavailable`.
#[cfg(any(windows, test))]
pub fn setting_error(hresult: i32) -> Result<Permission, NotifyError> {
    if hresult == HRESULT_NOT_FOUND {
        Ok(Permission::Granted)
    } else {
        Err(NotifyError::Unsupported("unavailable"))
    }
}

/// `&`, `<` and `>` as entities, for a notification server that renders markup (in that order, so
/// the ampersands of the entities are not escaped again).
#[cfg(any(target_os = "linux", test))]
pub fn escape_markup(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

/// The `actions` array for `Notify`: the default action ("Open") only when the server has the
/// `actions` capability, so a click can reach the shell.
#[cfg(any(target_os = "linux", test))]
pub fn actions(capabilities: &[String]) -> Vec<&'static str> {
    if capabilities.iter().any(|c| c == "actions") {
        vec!["default", "Open"]
    } else {
        Vec::new()
    }
}

/// The body for `Notify`: escaped when the server renders markup (`body-markup`), as it is
/// otherwise.
#[cfg(any(target_os = "linux", test))]
pub fn body_for(capabilities: &[String], body: &str) -> String {
    if capabilities.iter().any(|c| c == "body-markup") {
        escape_markup(body)
    } else {
        body.to_string()
    }
}

/// Records what would have been shown, and answers like a platform whose permission is
/// [`Recorder::permission`]. For the automation channel and the tests.
#[cfg(any(test, all(feature = "automation", debug_assertions)))]
pub struct Recorder {
    pub permission: Mutex<Permission>,
    pub shown: Mutex<Vec<Notification>>,
}

#[cfg(any(test, all(feature = "automation", debug_assertions)))]
impl Default for Recorder {
    fn default() -> Self {
        Recorder {
            permission: Mutex::new(Permission::Granted),
            shown: Mutex::default(),
        }
    }
}

#[cfg(any(test, all(feature = "automation", debug_assertions)))]
impl Recorder {
    fn current(&self) -> Status {
        match *self.permission.lock().unwrap() {
            Permission::Unsupported => Status::unsupported("unavailable"),
            permission => Status::of(permission, true),
        }
    }
}

#[cfg(any(test, all(feature = "automation", debug_assertions)))]
impl Backend for std::sync::Arc<Recorder> {
    fn status(&self, done: StatusDone) {
        done(self.current());
    }

    fn request_permission(&self, done: StatusDone) {
        {
            let mut permission = self.permission.lock().unwrap();
            if *permission == Permission::Prompt {
                *permission = Permission::Granted;
            }
        }
        done(self.current());
    }

    fn show(&self, notification: Notification, done: NotifyDone) {
        let result = {
            let mut permission = self.permission.lock().unwrap();
            if *permission == Permission::Prompt {
                // As a user who clicks Allow would.
                *permission = Permission::Granted;
            }
            match *permission {
                Permission::Unsupported => Err(NotifyError::Unsupported("unavailable")),
                Permission::Denied => Err(NotifyError::Denied),
                Permission::Prompt | Permission::Granted => {
                    self.shown.lock().unwrap().push(notification);
                    Ok(())
                }
            }
        };
        done(result);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn element_not_found_from_setting_is_a_fresh_install_and_counts_as_granted() {
        assert_eq!(
            setting_error(0x8007_0490_u32 as i32),
            Ok(Permission::Granted)
        );
    }

    #[test]
    fn other_setting_errors_stay_unavailable() {
        for code in [0x8000_4005_u32, 0x8007_0005, 0x8007_0491, 0x8000_ffff] {
            assert_eq!(
                setting_error(code as i32),
                Err(NotifyError::Unsupported("unavailable"))
            );
        }
    }

    fn rules(schemes: &[&str]) -> Notifications {
        Notifications::new(
            schemes.iter().map(|s| s.to_string()).collect(),
            true,
            |_| {},
        )
    }

    fn prepared(n: &Notifications, v: Value) -> Result<Notification, &'static str> {
        n.prepare(&v)
    }

    /// The status is asked of the backend on every call: a change made in the system's settings
    /// shows on the next `notificationStatus()`, with no `notify()` in between.
    #[test]
    fn every_status_call_asks_the_backend() {
        let recorder = std::sync::Arc::new(Recorder::default());
        let ask = |recorder: &std::sync::Arc<Recorder>| {
            let answer = std::sync::Arc::new(Mutex::new(None));
            let slot = answer.clone();
            dispatch(
                recorder,
                Call::Status(Box::new(move |s| {
                    *slot.lock().unwrap() = Some(s.permission)
                })),
            );
            answer.lock().unwrap().take()
        };
        assert_eq!(ask(&recorder), Some(Permission::Granted));
        *recorder.permission.lock().unwrap() = Permission::Denied;
        assert_eq!(ask(&recorder), Some(Permission::Denied));
        *recorder.permission.lock().unwrap() = Permission::Granted;
        assert_eq!(ask(&recorder), Some(Permission::Granted));
    }

    #[test]
    fn titles_are_one_line_of_plain_text() {
        assert_eq!(clean_title("A\nB\tC").as_deref(), Some("A B C"));
        assert_eq!(clean_title("  x  ").as_deref(), Some("x"));
        assert_eq!(clean_title("\u{0}"), None);
        assert_eq!(clean_title(""), None);
        assert_eq!(clean_title("   "), None);
        assert_eq!(clean_title("Καλημέρα").as_deref(), Some("Καλημέρα"));
    }

    #[test]
    fn bodies_keep_line_breaks_and_nothing_else() {
        assert_eq!(clean_body("a\r\nb\rc"), "a\nb\nc");
        assert_eq!(clean_body("a\u{7}b"), "a b");
        assert_eq!(clean_body("a\tb"), "a b");
        assert_eq!(clean_body("a\n\n\n\nb"), "a\n\nb");
        assert_eq!(clean_body("end \n\n"), "end");
    }

    #[test]
    fn bidi_controls_go_and_other_format_characters_stay() {
        let bidi = "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}";
        assert_eq!(clean_title(&format!("a{bidi}b")).as_deref(), Some("ab"));
        assert_eq!(clean_body(&format!("a{bidi}b")), "ab");
        // A ZWJ emoji sequence, a variation selector and a left-to-right mark are kept.
        let keep = "\u{1F468}\u{200D}\u{1F469} \u{2764}\u{FE0F} \u{200E}";
        assert_eq!(clean_title(keep).as_deref(), Some(keep));
        assert_eq!(clean_body(keep), keep);
        // Breaks hidden behind bidi controls still count.
        assert_eq!(clean_body("a\n\u{202E}\n\u{2066}\n\nb"), "a\n\nb");
    }

    #[test]
    fn line_and_paragraph_separators_are_line_breaks() {
        assert_eq!(clean_body("a\u{2028}b\u{2029}c"), "a\nb\nc");
        assert_eq!(clean_body("a\u{2028}\u{2029}\n\u{2028}b"), "a\n\nb");
        assert_eq!(clean_title("a\u{2028}b\u{2029}c").as_deref(), Some("a b c"));
    }

    #[test]
    fn long_text_is_cut_on_a_character_boundary() {
        let cut = truncate("é".repeat(250), MAX_TITLE_CHARS);
        assert_eq!(cut.chars().count(), 200);
        assert!(cut.ends_with('…'));
        assert_eq!(cut.chars().filter(|c| *c == 'é').count(), 199);
        let exact = "é".repeat(200);
        assert_eq!(truncate(exact.clone(), MAX_TITLE_CHARS), exact);
    }

    #[test]
    fn urls_must_be_the_apps_deep_links() {
        let n = rules(&["testscheme"]);
        for good in ["testscheme://ticket/42", "TESTSCHEME://x"] {
            let r = prepared(&n, json!({"title": "t", "url": good})).unwrap();
            assert_eq!(r.url.as_deref(), Some(good));
        }
        let long = format!("testscheme://{}", "a".repeat(2049 - 13));
        assert_eq!(long.len(), 2049);
        for bad in [
            "https://evil.example/",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "shell://app/x",
            "testscheme:",
            "testscheme://a b",
            "testscheme://a\nb",
            long.as_str(),
        ] {
            assert_eq!(
                prepared(&n, json!({"title": "t", "url": bad})),
                Err("unsupported_url"),
                "{bad}"
            );
        }
        assert_eq!(
            prepared(&rules(&[]), json!({"title": "t", "url": "testscheme://x"})),
            Err("unsupported_url")
        );
        assert_eq!(
            prepared(&n, json!({"title": "t", "url": 42})),
            Err("bad_request")
        );
        assert_eq!(
            prepared(&n, json!({"title": "t", "url": null}))
                .unwrap()
                .url,
            None
        );
    }

    #[test]
    fn wrong_types_are_bad_requests() {
        let n = rules(&["testscheme"]);
        for v in [
            json!({"title": 42}),
            json!({"title": null}),
            json!({"title": ["x"]}),
            json!({}),
            json!({"title": "t", "body": {}}),
            json!({"title": "t", "body": 1}),
            json!([1]),
            json!("x"),
        ] {
            assert_eq!(prepared(&n, v.clone()), Err("bad_request"), "{v}");
        }
        assert_eq!(
            prepared(&n, json!({"title": " \n ", "body": "x"})),
            Err("bad_request")
        );
        let ok = prepared(&n, json!({"title": "t", "body": null})).unwrap();
        assert_eq!(ok.body, "");
        assert!(ok.sound);
    }

    #[test]
    fn ids_are_random_hex() {
        let (a, b) = (new_id(), new_id());
        for id in [&a, &b] {
            assert_eq!(id.len(), 16);
            assert!(id.chars().all(|c| matches!(c, '0'..='9' | 'a'..='f')));
        }
        assert_ne!(a, b);
    }

    #[test]
    fn the_rate_limit_is_thirty_a_minute() {
        let n = rules(&[]);
        let t0 = Instant::now();
        for _ in 0..RATE_LIMIT {
            assert!(n.admit(t0));
        }
        assert!(!n.admit(t0 + Duration::from_secs(59)));
        assert!(n.admit(t0 + Duration::from_secs(61)));
    }

    #[test]
    fn markup_is_escaped_in_the_right_order() {
        assert_eq!(escape_markup("a<b>&c"), "a&lt;b&gt;&amp;c");
        assert_eq!(escape_markup("&lt;"), "&amp;lt;");
    }

    #[test]
    fn linux_actions_and_markup_follow_the_servers_capabilities() {
        let caps = |c: &[&str]| c.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(actions(&caps(&["body", "actions"])), ["default", "Open"]);
        assert!(actions(&caps(&["body"])).is_empty());
        assert_eq!(
            body_for(&caps(&["body-markup"]), "a <b> & c"),
            "a &lt;b&gt; &amp; c"
        );
        assert_eq!(body_for(&caps(&["body"]), "a <b> & c"), "a <b> & c");
    }

    #[test]
    fn click_urls_are_checked_again() {
        let links = DeepLinks::new(vec!["testscheme".into()]);
        assert_eq!(click_url(Some("https://x/".into()), Some(&links)), None);
        assert_eq!(
            click_url(Some("testscheme://a".into()), Some(&links)).as_deref(),
            Some("testscheme://a")
        );
        assert_eq!(click_url(Some("testscheme://a".into()), None), None);
        assert_eq!(click_url(None, Some(&links)), None);
    }

    #[test]
    fn status_json() {
        for (permission, name) in [
            (Permission::Granted, "granted"),
            (Permission::Denied, "denied"),
            (Permission::Prompt, "prompt"),
        ] {
            assert_eq!(
                Status::of(permission, true).to_json(),
                json!({"supported": true, "permission": name, "reason": null, "clicks": true})
            );
        }
        assert_eq!(
            Status::unsupported("unbundled").to_json(),
            json!({"supported": false, "permission": "unsupported", "reason": "unbundled", "clicks": false})
        );
    }
}

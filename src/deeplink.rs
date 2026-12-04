//! Deep links and the single instance behind them. Both exist only when the manifest has
//! `deepLinks`; without it nothing here is ever created.
//!
//! **A deep link is untrusted input**: any web page can make the operating system open
//! `myapp://…`. The shell therefore checks only the scheme and the size, and hands the URL to the
//! page unchanged; what it means is the app's business (docs/user/security-model.md).
//!
//! The URL reaches the page through a small queue ([`OpenUrls`]): `POST /_native/open-urls` drains
//! it, so a URL that arrived before the page existed (a cold start) is not lost, and the page's
//! `shell:open-url` event is only a nudge to drain it again.
//!
//! The single instance is a per-user Unix domain socket (Linux and macOS). A second launch
//! connects to it, sends one line (the URL, or an empty line for a plain relaunch), waits for
//! `ok`, and exits. The directory is `0700` and owned by the user, the socket `0600`.

use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
};

/// The longest URL the shell passes on.
pub const MAX_URL_BYTES: usize = 2048;

/// The script that tells the page a URL has been queued: a `shell:open-url` event with
/// `detail: {url}`. The page drains the queue (`GrafidaShell.onOpenUrl`); the event is a nudge,
/// so a URL is handled once however many ways it travels.
pub fn dispatch_script(url: &str) -> String {
    let detail = serde_json::json!({ "url": url });
    format!("window.dispatchEvent(new CustomEvent('shell:open-url', {{detail: {detail}}}));")
}

/// URLs waiting for the page; the oldest is dropped beyond this.
pub const QUEUE_CAP: usize = 16;

/// `url` as the shell will hand it on, or `None` when it is not a URL of one of `schemes`: longer
/// than [`MAX_URL_BYTES`], holding a control character or whitespace, or of another scheme.
/// The URL itself is returned unchanged.
pub fn accept_url(url: &str, schemes: &[String]) -> Option<String> {
    if url.len() > MAX_URL_BYTES || url.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return None;
    }
    let (scheme, rest) = url.split_once(':')?;
    if rest.is_empty() {
        return None;
    }
    let scheme = scheme.to_ascii_lowercase();
    schemes.contains(&scheme).then(|| url.to_owned())
}

/// The URLs the page has not collected yet.
#[derive(Debug, Default)]
pub struct OpenUrls {
    queue: Mutex<VecDeque<String>>,
}

impl OpenUrls {
    pub fn push(&self, url: String) {
        let mut queue = self.queue.lock().unwrap();
        if queue.len() == QUEUE_CAP {
            queue.pop_front();
        }
        queue.push_back(url);
    }

    /// Everything queued, oldest first; the queue is empty afterwards.
    pub fn drain(&self) -> Vec<String> {
        self.queue.lock().unwrap().drain(..).collect()
    }
}

/// What the manifest's `deepLinks` turned into at run time. Cheap to clone: the clones share the
/// queue and the socket.
#[derive(Debug, Clone)]
pub struct DeepLinks {
    pub schemes: Vec<String>,
    pub queue: Arc<OpenUrls>,
    #[cfg(unix)]
    instance: Arc<Mutex<Option<instance::Instance>>>,
}

impl DeepLinks {
    pub fn new(schemes: Vec<String>) -> DeepLinks {
        DeepLinks {
            schemes,
            queue: Arc::default(),
            #[cfg(unix)]
            instance: Arc::default(),
        }
    }

    /// [`accept_url`] with this app's schemes.
    pub fn accept(&self, url: &str) -> Option<String> {
        accept_url(url, &self.schemes)
    }
}

#[cfg(unix)]
pub use instance::{Acquired, socket_path};

#[cfg(unix)]
mod instance {
    use std::{
        fs,
        io::{BufRead, BufReader, Read, Write},
        os::unix::{
            fs::{DirBuilderExt, FileTypeExt, MetadataExt, PermissionsExt},
            net::{UnixListener, UnixStream},
        },
        path::{Path, PathBuf},
        time::Duration,
    };

    use super::{DeepLinks, MAX_URL_BYTES};

    /// How long either side waits for the other to speak.
    const TIMEOUT: Duration = Duration::from_secs(1);

    /// The socket this process owns.
    #[derive(Debug)]
    pub struct Instance {
        listener: Option<UnixListener>,
        path: PathBuf,
    }

    #[derive(Debug)]
    pub enum Acquired {
        /// This process is the instance: the socket is bound.
        Primary,
        /// Another instance has the URL; this process should exit with success.
        Forwarded,
        /// There is no usable socket (the reason is for the log); run without single instance.
        Unavailable(String),
        /// An instance is there, but did not take the URL (the reason is for stderr).
        Failed(String),
    }

    /// Where the socket lives, given a way to read the environment. `None` when there is no home
    /// to put it in.
    pub fn socket_path(
        id: &str,
        data_dir: &str,
        env: impl Fn(&str) -> Option<std::ffi::OsString>,
    ) -> Option<PathBuf> {
        let var = |name: &str| env(name).filter(|v| !v.is_empty()).map(PathBuf::from);
        if cfg!(target_os = "macos") {
            let home = var("HOME")?;
            Some(
                home.join("Library/Application Support")
                    .join(data_dir)
                    .join("run/instance.sock"),
            )
        } else if let Some(runtime) = var("XDG_RUNTIME_DIR") {
            Some(runtime.join(id).join("instance.sock"))
        } else {
            let data =
                var("XDG_DATA_HOME").or_else(|| var("HOME").map(|h| h.join(".local/share")))?;
            Some(data.join(data_dir).join("run/instance.sock"))
        }
    }

    impl DeepLinks {
        /// Becomes the instance, or hands `url` to the one that is (`None`: a plain relaunch).
        pub fn acquire(&self, path: &Path, url: Option<&str>) -> Acquired {
            if let Err(e) = prepare_dir(path.parent().unwrap_or(Path::new("."))) {
                return Acquired::Unavailable(format!("the socket directory is unusable: {e}"));
            }
            // Two launches at once: the loser's bind fails, and its next connect finds the winner.
            for _ in 0..3 {
                match UnixStream::connect(path) {
                    Ok(stream) => {
                        return match forward(stream, url) {
                            Ok(()) => Acquired::Forwarded,
                            Err(e) => Acquired::Failed(e),
                        };
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::ConnectionRefused => {
                        // Nobody listens: a stale socket left by a process that died. Only a
                        // socket is ever removed.
                        match fs::symlink_metadata(path) {
                            Ok(m) if m.file_type().is_socket() => {
                                let _ = fs::remove_file(path);
                            }
                            Ok(_) => {
                                return Acquired::Unavailable(format!(
                                    "{} exists and is not a socket",
                                    path.display()
                                ));
                            }
                            Err(_) => {}
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(e) => return Acquired::Unavailable(format!("connect: {e}")),
                }
                match UnixListener::bind(path) {
                    Ok(listener) => {
                        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
                        *self.instance.lock().unwrap() = Some(Instance {
                            listener: Some(listener),
                            path: path.to_path_buf(),
                        });
                        return Acquired::Primary;
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => continue,
                    Err(e) => return Acquired::Unavailable(format!("bind: {e}")),
                }
            }
            Acquired::Unavailable("the socket kept changing hands".into())
        }

        /// Accepts connections on a background thread; `dispatch` gets each valid URL (`None` for
        /// a plain relaunch) and must not block. A no-op when this process is not the instance.
        pub fn serve(&self, dispatch: impl Fn(Option<String>) + Send + 'static) {
            let Some(listener) = self
                .instance
                .lock()
                .unwrap()
                .as_mut()
                .and_then(|i| i.listener.take())
            else {
                return;
            };
            let this = self.clone();
            let _ = std::thread::Builder::new()
                .name("instance".into())
                .spawn(move || {
                    for stream in listener.incoming().flatten() {
                        answer(stream, &this, &dispatch);
                    }
                });
        }

        /// Removes the socket. The event loop ends the process without dropping anything, so the
        /// platform layer calls this as it stops.
        pub fn close(&self) {
            if let Some(instance) = self.instance.lock().unwrap().as_ref() {
                let _ = fs::remove_file(&instance.path);
            }
        }
    }

    /// One client: a line of at most [`MAX_URL_BYTES`], answered `ok`, or `bad` for a URL that is
    /// not this app's. A client that is too slow or too long is dropped without an answer.
    fn answer(stream: UnixStream, links: &DeepLinks, dispatch: &impl Fn(Option<String>)) {
        if stream.set_read_timeout(Some(TIMEOUT)).is_err()
            || stream.set_write_timeout(Some(TIMEOUT)).is_err()
        {
            return;
        }
        let Ok(mut writer) = stream.try_clone() else {
            return;
        };
        let mut line = String::new();
        let limit = (MAX_URL_BYTES + 2) as u64;
        if BufReader::new(stream.take(limit))
            .read_line(&mut line)
            .is_err()
            || !line.ends_with('\n')
        {
            return;
        }
        let line = line.trim_end_matches(['\n', '\r']);
        let verdict = if line.is_empty() {
            dispatch(None);
            "ok"
        } else if let Some(url) = links.accept(line) {
            dispatch(Some(url));
            "ok"
        } else {
            "bad"
        };
        let _ = writeln!(writer, "{verdict}");
    }

    /// Sends the URL (or an empty line) and waits for the answer.
    fn forward(mut stream: UnixStream, url: Option<&str>) -> Result<(), String> {
        stream
            .set_read_timeout(Some(TIMEOUT))
            .and_then(|()| stream.set_write_timeout(Some(TIMEOUT)))
            .map_err(|e| e.to_string())?;
        writeln!(stream, "{}", url.unwrap_or("")).map_err(|e| format!("send: {e}"))?;
        let mut answer = String::new();
        BufReader::new(stream)
            .read_line(&mut answer)
            .map_err(|e| format!("the running instance did not answer: {e}"))?;
        match answer.trim_end() {
            "ok" => Ok(()),
            "bad" => Err("the running instance refused the URL".into()),
            other => Err(format!("unexpected answer {other:?}")),
        }
    }

    /// The directory exists, is a real directory (not a symlink) owned by this user, and is `0700`.
    fn prepare_dir(dir: &Path) -> std::io::Result<()> {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
        let meta = fs::symlink_metadata(dir)?;
        if !meta.is_dir() {
            return Err(std::io::Error::other(format!(
                "{} is not a directory",
                dir.display()
            )));
        }
        // SAFETY: geteuid has no preconditions.
        if meta.uid() != unsafe { libc::geteuid() } {
            return Err(std::io::Error::other(format!(
                "{} belongs to another user",
                dir.display()
            )));
        }
        if meta.permissions().mode() & 0o077 != 0 {
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn schemes() -> Vec<String> {
        vec!["myapp".into(), "other".into()]
    }

    #[test]
    fn only_a_listed_scheme_is_accepted_and_the_url_is_not_altered() {
        let s = schemes();
        for good in [
            "myapp://ticket/43581?import=moira",
            "MYAPP://Ticket/1",
            "other:x",
            "myapp://a%20b/%E2%9C%93",
        ] {
            assert_eq!(accept_url(good, &s).as_deref(), Some(good), "{good}");
        }
        for bad in [
            "",
            "myapp",
            "myapp:",
            "://x",
            "https://example.com",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "myapp2://x",
            " myapp://x",
            "myapp://x y",
            "myapp://x\n",
            "myapp://x\u{0}",
            "myapp://x\u{2028}y",
            "xmyapp://x",
        ] {
            assert_eq!(accept_url(bad, &s), None, "{bad:?}");
        }
    }

    #[test]
    fn the_page_event_carries_the_url_as_json() {
        assert_eq!(
            dispatch_script("myapp://a\"b"),
            "window.dispatchEvent(new CustomEvent('shell:open-url', {detail: {\"url\":\"myapp://a\\\"b\"}}));"
        );
    }

    #[test]
    fn a_url_is_at_most_2048_bytes() {
        let s = schemes();
        let ok = format!("myapp://{}", "a".repeat(MAX_URL_BYTES - 8));
        assert_eq!(ok.len(), MAX_URL_BYTES);
        assert!(accept_url(&ok, &s).is_some());
        assert!(accept_url(&format!("{ok}a"), &s).is_none());
    }

    #[test]
    fn the_queue_keeps_the_newest_sixteen_and_drains_once() {
        let q = OpenUrls::default();
        assert!(q.drain().is_empty());
        for i in 0..20 {
            q.push(format!("myapp://{i}"));
        }
        let urls = q.drain();
        assert_eq!(urls.len(), QUEUE_CAP);
        assert_eq!(urls.first().unwrap(), "myapp://4");
        assert_eq!(urls.last().unwrap(), "myapp://19");
        assert!(q.drain().is_empty());
    }
}

#[cfg(all(test, unix))]
mod socket_tests {
    use super::*;
    use std::{
        io::{Read, Write},
        os::unix::{
            fs::{FileTypeExt, PermissionsExt},
            net::{UnixListener, UnixStream},
        },
        path::PathBuf,
        sync::mpsc,
        time::Duration,
    };

    /// A short, private scratch directory (a socket path is limited to about 100 bytes).
    struct Scratch(PathBuf);

    impl Scratch {
        fn new() -> Self {
            let dir = PathBuf::from("/tmp").join(format!(
                "dl{}-{}",
                std::process::id(),
                crate::tokens::random_hex(3)
            ));
            std::fs::create_dir(&dir).unwrap();
            std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755)).unwrap();
            Scratch(dir)
        }
        fn sock(&self) -> PathBuf {
            self.0.join("run/instance.sock")
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn links() -> DeepLinks {
        DeepLinks::new(vec!["myapp".into()])
    }

    /// A primary instance whose dispatched URLs arrive on the returned channel.
    fn primary(scratch: &Scratch) -> (DeepLinks, mpsc::Receiver<Option<String>>) {
        let first = links();
        assert!(matches!(
            first.acquire(&scratch.sock(), None),
            Acquired::Primary
        ));
        let (tx, rx) = mpsc::channel();
        first.serve(move |url| tx.send(url).unwrap());
        (first, rx)
    }

    #[test]
    fn the_directory_is_private_and_the_socket_is_0600() {
        let scratch = Scratch::new();
        let (first, _rx) = primary(&scratch);
        let dir = std::fs::metadata(scratch.sock().parent().unwrap()).unwrap();
        assert_eq!(dir.permissions().mode() & 0o777, 0o700);
        let sock = std::fs::metadata(scratch.sock()).unwrap();
        assert!(sock.file_type().is_socket());
        assert_eq!(sock.permissions().mode() & 0o777, 0o600);
        first.close();
        assert!(!scratch.sock().exists());
    }

    #[test]
    fn a_loose_directory_is_tightened_and_a_symlink_is_refused() {
        let scratch = Scratch::new();
        let run = scratch.0.join("run");
        std::fs::create_dir(&run).unwrap();
        std::fs::set_permissions(&run, std::fs::Permissions::from_mode(0o777)).unwrap();
        let first = links();
        assert!(matches!(
            first.acquire(&scratch.sock(), None),
            Acquired::Primary
        ));
        assert_eq!(
            std::fs::metadata(&run).unwrap().permissions().mode() & 0o777,
            0o700
        );

        let other = Scratch::new();
        let target = other.0.join("real");
        std::fs::create_dir(&target).unwrap();
        std::os::unix::fs::symlink(&target, other.0.join("run")).unwrap();
        assert!(matches!(
            links().acquire(&other.sock(), None),
            Acquired::Unavailable(_)
        ));
    }

    #[test]
    fn a_second_launch_forwards_its_url_and_a_plain_one_forwards_nothing() {
        let scratch = Scratch::new();
        let (_first, rx) = primary(&scratch);

        let second = links();
        let url = "myapp://ticket/1?import=moira";
        assert!(matches!(
            second.acquire(&scratch.sock(), Some(url)),
            Acquired::Forwarded
        ));
        assert_eq!(
            rx.recv_timeout(Duration::from_secs(2)).unwrap().as_deref(),
            Some(url)
        );

        assert!(matches!(
            second.acquire(&scratch.sock(), None),
            Acquired::Forwarded
        ));
        assert_eq!(rx.recv_timeout(Duration::from_secs(2)).unwrap(), None);
    }

    #[test]
    fn a_stale_socket_is_replaced() {
        let scratch = Scratch::new();
        std::fs::create_dir_all(scratch.0.join("run")).unwrap();
        drop(UnixListener::bind(scratch.sock()).unwrap()); // the file stays, nobody listens
        assert!(scratch.sock().exists());
        assert!(matches!(
            links().acquire(&scratch.sock(), None),
            Acquired::Primary
        ));
    }

    #[test]
    fn something_that_is_not_a_socket_is_never_removed() {
        let scratch = Scratch::new();
        // A regular file cannot be connected to either way: connect says ECONNREFUSED on Linux and
        // macOS, which is where the "only a socket" rule matters.
        std::fs::create_dir_all(scratch.0.join("run")).unwrap();
        std::fs::write(scratch.sock(), "precious").unwrap();
        assert!(matches!(
            links().acquire(&scratch.sock(), None),
            Acquired::Unavailable(_)
        ));
        assert_eq!(std::fs::read_to_string(scratch.sock()).unwrap(), "precious");
    }

    #[test]
    fn a_url_of_another_scheme_is_refused_and_not_dispatched() {
        let scratch = Scratch::new();
        let (_first, rx) = primary(&scratch);
        let result = links().acquire(&scratch.sock(), Some("https://example.com/"));
        assert!(matches!(result, Acquired::Failed(_)), "{result:?}");
        assert!(rx.recv_timeout(Duration::from_millis(200)).is_err());
    }

    #[test]
    fn an_oversize_line_is_dropped_without_an_answer_and_the_next_client_is_served() {
        let scratch = Scratch::new();
        let (_first, rx) = primary(&scratch);

        let mut big = UnixStream::connect(scratch.sock()).unwrap();
        big.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let _ = big.write_all(&vec![b'a'; 4 * MAX_URL_BYTES]);
        let mut answer = String::new();
        let n = big.read_to_string(&mut answer).unwrap_or(0);
        assert_eq!(n, 0, "no answer for an oversize line: {answer:?}");
        assert!(rx.recv_timeout(Duration::from_millis(200)).is_err());

        assert!(matches!(
            links().acquire(&scratch.sock(), Some("myapp://x")),
            Acquired::Forwarded
        ));
        assert!(rx.recv_timeout(Duration::from_secs(2)).is_ok());
    }

    #[test]
    fn a_silent_client_is_dropped_after_its_timeout() {
        let scratch = Scratch::new();
        let (_first, rx) = primary(&scratch);
        let silent = UnixStream::connect(scratch.sock()).unwrap();
        let started = std::time::Instant::now();
        // Queued behind the silent client, which holds the accept loop for at most the timeout.
        assert!(matches!(
            links().acquire(&scratch.sock(), Some("myapp://late")),
            Acquired::Failed(_) | Acquired::Forwarded
        ));
        assert!(started.elapsed() < Duration::from_secs(5));
        drop(silent);
        let _ = rx.recv_timeout(Duration::from_secs(3));
    }

    #[test]
    fn the_socket_lives_where_the_platform_keeps_per_user_runtime_files() {
        let env = |pairs: &'static [(&'static str, &'static str)]| {
            move |name: &str| {
                pairs
                    .iter()
                    .find(|(k, _)| *k == name)
                    .map(|(_, v)| std::ffi::OsString::from(*v))
            }
        };
        let with_all = socket_path(
            "com.x.app",
            "xapp",
            env(&[("HOME", "/home/u"), ("XDG_RUNTIME_DIR", "/run/user/1000")]),
        )
        .unwrap();
        let bare = socket_path("com.x.app", "xapp", env(&[("HOME", "/home/u")])).unwrap();
        assert_eq!(socket_path("com.x.app", "xapp", env(&[])), None);
        if cfg!(target_os = "macos") {
            assert_eq!(with_all, bare);
            assert_eq!(
                bare,
                PathBuf::from("/home/u/Library/Application Support/xapp/run/instance.sock")
            );
        } else {
            assert_eq!(
                with_all,
                PathBuf::from("/run/user/1000/com.x.app/instance.sock")
            );
            assert_eq!(
                bare,
                PathBuf::from("/home/u/.local/share/xapp/run/instance.sock")
            );
        }
    }
}

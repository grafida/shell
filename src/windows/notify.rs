//! Windows notifications: toasts through `Windows.UI.Notifications` (grafida/shell#2).
//!
//! The AppUserModelID is the manifest `id`. The shell registers it lazily under
//! `HKCU\Software\Classes\AppUserModelId\<id>` (`DisplayName`, `IconUri`), without a Start Menu
//! shortcut, and never overwrites a value that exists (the installer may have written better
//! ones). It does **not** call `SetCurrentProcessExplicitAppUserModelID`: that would split a
//! pinned taskbar icon from the running window.
//!
//! The toast's XML is built through DOM calls only: the title and body are text nodes, so page
//! text can never add an element, an action or a protocol launch. Toasts use
//! `activationType="foreground"` with `launch` = the url; the click is `ToastNotification.Activated`,
//! which arrives on a thread-pool thread and only posts to the event loop.
//!
//! Protocol activation is not used: Windows has no deep-link registration and no single instance,
//! so a click after the app quit may do nothing (docs/user/javascript.md).

use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    path::Path,
    sync::Arc,
};

use windows::{
    Data::Xml::Dom::{IXmlNode, XmlDocument},
    Foundation::TypedEventHandler,
    UI::Notifications::{
        NotificationSetting, ToastActivatedEventArgs, ToastNotification, ToastNotificationManager,
        ToastNotifier,
    },
    Win32::{
        Foundation::ERROR_SUCCESS,
        System::Registry::{
            HKEY, HKEY_CURRENT_USER, KEY_READ, KEY_WRITE, REG_OPTION_NON_VOLATILE, REG_SZ,
            RegCloseKey, RegCreateKeyExW, RegQueryValueExW, RegSetValueExW,
        },
    },
    core::{HSTRING, IInspectable, Interface, PCWSTR, h},
};

use crate::{
    log::Log,
    notify::{Backend, Notification, NotifyDone, NotifyError, Permission, Status, StatusDone},
};

/// How many shown toasts are kept alive, so their `Activated` handlers stay connected.
const LIVE: usize = 64;

/// The toast notifier of this app. UI thread only.
pub struct Toasts {
    id: String,
    aumid: HSTRING,
    title: String,
    log: Arc<Log>,
    registered: Cell<bool>,
    /// `Activated` runs on a thread-pool thread: this only posts to the event loop.
    clicked: Arc<dyn Fn(Option<String>) + Send + Sync>,
    live: RefCell<VecDeque<ToastNotification>>,
}

impl Toasts {
    pub fn new(
        id: &str,
        title: &str,
        log: Arc<Log>,
        clicked: impl Fn(Option<String>) + Send + Sync + 'static,
    ) -> Toasts {
        Toasts {
            id: id.to_string(),
            aumid: HSTRING::from(id),
            title: title.to_string(),
            log,
            registered: Cell::new(false),
            clicked: Arc::new(clicked),
            live: RefCell::default(),
        }
    }

    /// Registers the AppUserModelID once, then makes the notifier.
    fn notifier(&self) -> Result<ToastNotifier, NotifyError> {
        if !self.registered.replace(true) {
            register(&self.id, &self.title, &self.log);
        }
        ToastNotificationManager::CreateToastNotifierWithId(&self.aumid)
            .map_err(|_| NotifyError::Unsupported("unavailable"))
    }

    /// Windows has no prompt: the user's (or policy's) switch is all there is.
    fn permission(&self) -> Result<(ToastNotifier, Permission), NotifyError> {
        let notifier = self.notifier()?;
        let setting = notifier
            .Setting()
            .map_err(|_| NotifyError::Unsupported("unavailable"))?;
        let permission = if setting == NotificationSetting::Enabled {
            Permission::Granted
        } else {
            Permission::Denied
        };
        Ok((notifier, permission))
    }

    fn build(&self, n: &Notification) -> windows::core::Result<ToastNotification> {
        let doc = XmlDocument::new()?;
        // A fixed skeleton: nothing the page sent goes through `LoadXml`.
        doc.LoadXml(h!(
            "<toast activationType=\"foreground\"><visual><binding template=\"ToastGeneric\"><text/></binding></visual></toast>"
        ))?;
        let binding = doc.GetElementsByTagName(h!("binding"))?.Item(0)?;
        let first = doc.GetElementsByTagName(h!("text"))?.Item(0)?;
        first.AppendChild(
            &doc.CreateTextNode(&HSTRING::from(&n.title))?
                .cast::<IXmlNode>()?,
        )?;
        if !n.body.is_empty() {
            let text = doc.CreateElement(h!("text"))?;
            text.AppendChild(
                &doc.CreateTextNode(&HSTRING::from(&n.body))?
                    .cast::<IXmlNode>()?,
            )?;
            binding.AppendChild(&text.cast::<IXmlNode>()?)?;
        }
        let root = doc.DocumentElement()?;
        if let Some(url) = &n.url {
            root.SetAttribute(h!("launch"), &HSTRING::from(url))?;
        }
        if !n.sound {
            let audio = doc.CreateElement(h!("audio"))?;
            audio.SetAttribute(h!("silent"), h!("true"))?;
            root.AppendChild(&audio.cast::<IXmlNode>()?)?;
        }

        let toast = ToastNotification::CreateToastNotification(&doc)?;
        toast.SetTag(&HSTRING::from(&n.id))?;
        let clicked = self.clicked.clone();
        toast.Activated(&TypedEventHandler::<ToastNotification, IInspectable>::new(
            move |_, args| {
                let url = args
                    .as_ref()
                    .and_then(|a| a.cast::<ToastActivatedEventArgs>().ok())
                    .and_then(|a| a.Arguments().ok())
                    .map(|h| h.to_string())
                    .filter(|s| !s.is_empty());
                clicked(url);
                Ok(())
            },
        ))?;
        Ok(toast)
    }
}

impl Backend for Toasts {
    fn status(&self, done: StatusDone) {
        done(match self.permission() {
            Ok((_, permission)) => Status::of(permission, true),
            Err(_) => Status::unsupported("unavailable"),
        });
    }

    fn request_permission(&self, done: StatusDone) {
        self.status(done);
    }

    fn show(&self, notification: Notification, done: NotifyDone) {
        done((|| {
            let (notifier, permission) = self.permission()?;
            if permission != Permission::Granted {
                return Err(NotifyError::Denied);
            }
            let failed = |e: windows::core::Error| NotifyError::Failed(e.message());
            let toast = self.build(&notification).map_err(failed)?;
            notifier.Show(&toast).map_err(failed)?;
            let mut live = self.live.borrow_mut();
            if live.len() == LIVE {
                live.pop_front();
            }
            live.push_back(toast);
            Ok(())
        })());
    }
}

/// Registers `HKCU\Software\Classes\AppUserModelId\<id>` with the app's name and icon, writing
/// only what is absent.
fn register(id: &str, title: &str, log: &Log) {
    let subkey = HSTRING::from(format!("Software\\Classes\\AppUserModelId\\{id}"));
    let mut key = HKEY::default();
    // SAFETY: plain registry calls on a key this function opens and closes.
    let wrote = unsafe {
        let status = RegCreateKeyExW(
            HKEY_CURRENT_USER,
            &subkey,
            None,
            PCWSTR::null(),
            REG_OPTION_NON_VOLATILE,
            KEY_READ | KEY_WRITE,
            None,
            &mut key,
            None,
        );
        if status != ERROR_SUCCESS {
            log.line(
                "shell",
                &format!("notifications: AppUserModelId {id} could not be registered ({status:?})"),
            );
            return;
        }
        let mut wrote = false;
        if !has_value(key, "DisplayName") {
            wrote |= set_string(key, "DisplayName", title);
        }
        if !has_value(key, "IconUri")
            && let Some(icon) = icon_next_to_the_executable()
        {
            wrote |= set_string(key, "IconUri", &icon);
        }
        let _ = RegCloseKey(key);
        wrote
    };
    log.line(
        "shell",
        &format!(
            "notifications: AppUserModelId {id} {}",
            if wrote {
                "registered"
            } else {
                "already registered"
            }
        ),
    );
}

/// `<exe dir>\<exe stem>.ico`, when that file exists (the packager's tree has it beside the exe).
fn icon_next_to_the_executable() -> Option<String> {
    let exe = std::env::current_exe().ok()?;
    let icon = exe.with_extension("ico");
    Path::new(&icon)
        .is_file()
        .then(|| icon.to_string_lossy().into_owned())
}

/// # Safety
/// `key` is an open key.
unsafe fn has_value(key: HKEY, name: &str) -> bool {
    // SAFETY: querying the size only.
    unsafe { RegQueryValueExW(key, &HSTRING::from(name), None, None, None, None) == ERROR_SUCCESS }
}

/// # Safety
/// `key` is an open key with write access.
unsafe fn set_string(key: HKEY, name: &str, value: &str) -> bool {
    let bytes: Vec<u8> = value
        .encode_utf16()
        .chain(std::iter::once(0))
        .flat_map(u16::to_le_bytes)
        .collect();
    // SAFETY: a NUL-terminated UTF-16 string of exactly `bytes.len()` bytes.
    unsafe {
        RegSetValueExW(key, &HSTRING::from(name), None, REG_SZ, Some(&bytes)) == ERROR_SUCCESS
    }
}

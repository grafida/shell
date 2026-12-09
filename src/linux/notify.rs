//! Linux notifications: `org.freedesktop.Notifications` over gio's D-Bus API (grafida/shell#2).
//!
//! No new dependency: `gio` is already used for `FileManager1.ShowItems`. Every call is
//! asynchronous (`DBusConnection::call`, `signal_subscribe`) on the GTK main context that tao's
//! loop drives; nothing here may `call_sync` from inside a notification. The one synchronous call
//! is `bus_get_sync`, which only connects to the local session bus.
//!
//! The server's ids are global, so a signal for an id this shell did not create is ignored.
//! `ActionInvoked` and `ActivationToken` reach a D-Bus connection that must still exist, which is
//! why a click after the app quit is not supported (docs/user/javascript.md).

use std::{
    cell::RefCell,
    collections::{HashMap, VecDeque},
    path::Path,
    rc::{Rc, Weak},
};

use gtk::{gio, glib, prelude::*};

use crate::{
    manifest::Manifest,
    notify::{
        Backend, Notification, NotifyDone, NotifyError, Permission, Status, StatusDone, actions,
        body_for,
    },
};

const SERVICE: &str = "org.freedesktop.Notifications";
const PATH: &str = "/org/freedesktop/Notifications";
const BUS: &str = "org.freedesktop.DBus";
const BUS_PATH: &str = "/org/freedesktop/DBus";

/// The server's notification ids we created and may hear a click for.
const REMEMBERED: usize = 256;

/// How long `GetCapabilities` may take, which includes starting an activatable service.
const CALL_TIMEOUT_MS: i32 = 3000;

type Clicked = Box<dyn Fn(Option<String>, Option<String>)>;

struct Inner {
    app_name: String,
    /// The manifest `id`: the desktop entry is `<id>.desktop`.
    desktop_entry: String,
    icon: String,
    connection: RefCell<Option<gio::DBusConnection>>,
    /// Cached after the first successful `GetCapabilities`.
    capabilities: RefCell<Option<Vec<String>>>,
    /// The server's ids of our notifications and their urls, oldest dropped past [`REMEMBERED`].
    urls: RefCell<VecDeque<(u32, Option<String>)>>,
    /// `ActivationToken` by notification id: removed on use or close.
    tokens: RefCell<HashMap<u32, String>>,
    /// `(url, activation token)`.
    clicked: Clicked,
}

/// The notification service of the session bus. UI thread only.
pub struct Bus {
    inner: Rc<Inner>,
}

impl Bus {
    pub fn new(
        manifest: &Manifest,
        clicked: impl Fn(Option<String>, Option<String>) + 'static,
    ) -> Bus {
        Bus {
            inner: Rc::new(Inner {
                app_name: manifest.title.clone(),
                desktop_entry: manifest.id.clone(),
                icon: icon(&manifest.id),
                connection: RefCell::default(),
                capabilities: RefCell::default(),
                urls: RefCell::default(),
                tokens: RefCell::default(),
                clicked: Box::new(clicked),
            }),
        }
    }
}

/// The AppImage's root icon when running from one (`$APPDIR/<id>.png`), else the id, which is the
/// hicolor icon name the packages install.
fn icon(id: &str) -> String {
    if let Some(dir) = std::env::var_os("APPDIR") {
        let png = Path::new(&dir).join(format!("{id}.png"));
        if png.is_file() {
            return png.to_string_lossy().into_owned();
        }
    }
    id.to_string()
}

impl Inner {
    /// The session bus, connected on first use (local and fast, so the sync call is acceptable).
    fn connection(self: &Rc<Self>) -> Option<gio::DBusConnection> {
        if let Some(connection) = self.connection.borrow().clone() {
            return Some(connection);
        }
        let connection = gio::bus_get_sync(gio::BusType::Session, gio::Cancellable::NONE).ok()?;
        let weak: Weak<Inner> = Rc::downgrade(self);
        connection.signal_subscribe(
            Some(SERVICE),
            Some(SERVICE),
            None,
            Some(PATH),
            None,
            gio::DBusSignalFlags::NONE,
            move |_, _, _, _, signal, parameters| {
                if let Some(inner) = weak.upgrade() {
                    inner.signal(signal, parameters);
                }
            },
        );
        // A new owner of the name (the daemon restarted, or another one took over) knows nothing of
        // our ids, tokens or capabilities.
        let weak: Weak<Inner> = Rc::downgrade(self);
        connection.signal_subscribe(
            Some(BUS),
            Some(BUS),
            Some("NameOwnerChanged"),
            Some(BUS_PATH),
            Some(SERVICE),
            gio::DBusSignalFlags::NONE,
            move |_, _, _, _, _, _| {
                if let Some(inner) = weak.upgrade() {
                    inner.forget();
                }
            },
        );
        *self.connection.borrow_mut() = Some(connection.clone());
        Some(connection)
    }

    /// Drops everything learnt from the previous owner of the service.
    fn forget(&self) {
        *self.capabilities.borrow_mut() = None;
        self.urls.borrow_mut().clear();
        self.tokens.borrow_mut().clear();
    }

    fn signal(&self, name: &str, parameters: &glib::Variant) {
        match name {
            "ActivationToken" => {
                if let Some((id, token)) = parameters.get::<(u32, String)>()
                    && self.urls.borrow().iter().any(|(known, _)| *known == id)
                {
                    self.tokens.borrow_mut().insert(id, token);
                }
            }
            "ActionInvoked" => {
                let Some((id, key)) = parameters.get::<(u32, String)>() else {
                    return;
                };
                if key != "default" {
                    return;
                }
                let url = {
                    let mut urls = self.urls.borrow_mut();
                    let Some(at) = urls.iter().position(|(known, _)| *known == id) else {
                        return;
                    };
                    urls.remove(at).and_then(|(_, url)| url)
                };
                let token = self.tokens.borrow_mut().remove(&id);
                (self.clicked)(url, token);
            }
            "NotificationClosed" => {
                if let Some((id, _reason)) = parameters.get::<(u32, u32)>() {
                    self.urls.borrow_mut().retain(|(known, _)| *known != id);
                    self.tokens.borrow_mut().remove(&id);
                }
            }
            _ => {}
        }
    }

    /// The server's capabilities: cached, or asked for. `None`: no session bus, or nothing answers
    /// `org.freedesktop.Notifications` (not cached: most services are D-Bus activatable, and may
    /// appear later; this is why the shell asks `GetCapabilities` and not `NameHasOwner`).
    fn capabilities(self: &Rc<Self>, then: impl FnOnce(Option<Vec<String>>) + 'static) {
        if let Some(cached) = self.capabilities.borrow().clone() {
            return then(Some(cached));
        }
        let Some(connection) = self.connection() else {
            return then(None);
        };
        let this = self.clone();
        connection.call(
            Some(SERVICE),
            PATH,
            SERVICE,
            "GetCapabilities",
            None,
            Some(glib::VariantTy::new("(as)").expect("a valid type string")),
            gio::DBusCallFlags::NONE,
            CALL_TIMEOUT_MS,
            gio::Cancellable::NONE,
            move |reply| match reply.ok().and_then(|v| v.get::<(Vec<String>,)>()) {
                Some((capabilities,)) => {
                    *this.capabilities.borrow_mut() = Some(capabilities.clone());
                    then(Some(capabilities));
                }
                None => then(None),
            },
        );
    }

    fn remember(&self, id: u32, url: Option<String>) {
        let mut urls = self.urls.borrow_mut();
        if urls.len() == REMEMBERED
            && let Some((old, _)) = urls.pop_front()
        {
            self.tokens.borrow_mut().remove(&old);
        }
        urls.push_back((id, url));
    }

    fn status_of(capabilities: Option<&[String]>) -> Status {
        match capabilities {
            // Linux has no permission prompt the shell can see: GNOME's per-app switch silently
            // drops notifications.
            Some(c) => Status::of(Permission::Granted, c.iter().any(|c| c == "actions")),
            None => Status::unsupported("no_service"),
        }
    }
}

impl Backend for Bus {
    fn status(&self, done: StatusDone) {
        self.inner
            .capabilities(move |c| done(Inner::status_of(c.as_deref())));
    }

    fn request_permission(&self, done: StatusDone) {
        self.status(done);
    }

    fn show(&self, notification: Notification, done: NotifyDone) {
        let this = self.inner.clone();
        self.inner.capabilities(move |capabilities| {
            let Some(capabilities) = capabilities else {
                return done(Err(NotifyError::Unsupported("no_service")));
            };
            let Some(connection) = this.connection() else {
                return done(Err(NotifyError::Unsupported("no_service")));
            };
            let hints = glib::VariantDict::new(None);
            hints.insert_value("desktop-entry", &this.desktop_entry.to_variant());
            hints.insert_value("urgency", &1u8.to_variant());
            if !notification.sound {
                hints.insert_value("suppress-sound", &true.to_variant());
            }
            let parameters = glib::Variant::tuple_from_iter([
                this.app_name.to_variant(),
                0u32.to_variant(),
                this.icon.to_variant(),
                // The summary is never markup, so it is never escaped.
                notification.title.to_variant(),
                body_for(&capabilities, &notification.body).to_variant(),
                actions(&capabilities)
                    .into_iter()
                    .map(String::from)
                    .collect::<Vec<_>>()
                    .to_variant(),
                hints.end(),
                (-1i32).to_variant(),
            ]);
            let url = notification.url.clone();
            let remember = this.clone();
            connection.call(
                Some(SERVICE),
                PATH,
                SERVICE,
                "Notify",
                Some(&parameters),
                Some(glib::VariantTy::new("(u)").expect("a valid type string")),
                gio::DBusCallFlags::NONE,
                CALL_TIMEOUT_MS,
                gio::Cancellable::NONE,
                move |reply| match reply {
                    Ok(reply) => {
                        if let Some((id,)) = reply.get::<(u32,)>() {
                            remember.remember(id, url);
                        }
                        done(Ok(()));
                    }
                    Err(e) if no_service(&e) => {
                        // The daemon went away since GetCapabilities was cached.
                        remember.forget();
                        done(Err(NotifyError::Unsupported("no_service")));
                    }
                    Err(e) => done(Err(NotifyError::Failed(e.to_string()))),
                },
            );
        });
    }
}

/// The bus said nobody owns `org.freedesktop.Notifications` (and nothing can activate it). gio 0.18
/// has no `DBusError` binding, and a remote error keeps its name in the message
/// (`GDBus.Error:org.freedesktop.DBus.Error.ServiceUnknown: …`).
fn no_service(error: &glib::Error) -> bool {
    let message = error.message();
    ["ServiceUnknown", "NameHasNoOwner"]
        .iter()
        .any(|name| message.contains(&format!("org.freedesktop.DBus.Error.{name}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn inner() -> Inner {
        Inner {
            app_name: String::new(),
            desktop_entry: String::new(),
            icon: String::new(),
            connection: RefCell::default(),
            capabilities: RefCell::new(Some(vec!["actions".into()])),
            urls: RefCell::new(VecDeque::from([(1, Some("x://y".into()))])),
            tokens: RefCell::new(HashMap::from([(1, "t".to_string())])),
            clicked: Box::new(|_, _| {}),
        }
    }

    #[test]
    fn a_new_owner_of_the_name_clears_what_the_old_one_told_us() {
        let inner = inner();
        inner.forget();
        assert!(inner.capabilities.borrow().is_none());
        assert!(inner.urls.borrow().is_empty());
        assert!(inner.tokens.borrow().is_empty());
    }

    #[test]
    fn a_missing_service_is_told_from_other_failures() {
        for name in ["ServiceUnknown", "NameHasNoOwner"] {
            let message = format!("GDBus.Error:org.freedesktop.DBus.Error.{name}: gone");
            assert!(no_service(&glib::Error::new(
                gio::IOErrorEnum::Failed,
                &message
            )));
        }
        let other = "GDBus.Error:org.freedesktop.DBus.Error.Failed: no";
        assert!(!no_service(&glib::Error::new(
            gio::IOErrorEnum::Failed,
            other
        )));
        assert!(!no_service(&glib::Error::new(
            gio::IOErrorEnum::TimedOut,
            "slow"
        )));
    }
}

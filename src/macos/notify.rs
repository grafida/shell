//! macOS notifications through `UNUserNotificationCenter` (grafida/shell#2).
//!
//! The centre works only for a process that runs from an `.app` bundle with a bundle identifier:
//! anywhere else (`composer start`, `cargo run`) its first use raises an Objective-C exception. So
//! [`Center::new`] checks the bundle first, and gets the centre inside `exception::catch` as well;
//! either way the answer is `None`, and the caller falls back to
//! [`crate::notify::Unsupported`]`("unbundled")`.
//!
//! The delegate is set before the event loop runs, so it is in place before launch finishes and a
//! click that relaunches the app is delivered. UserNotifications calls it on its own queue, so it
//! is **not** `MainThreadOnly`; its closure only posts to the event loop.
//!
//! Completion blocks run on a background queue. They only call the `done` callbacks and the
//! centre's thread-safe methods, and take each `FnOnce` out of a `Mutex<Option<_>>` so that the
//! block (a `Fn`) can run it once.

use std::{
    panic::AssertUnwindSafe,
    ptr::NonNull,
    sync::{Arc, Mutex},
};

use block2::RcBlock;
use objc2::{
    DefinedClass, MainThreadMarker, define_class, msg_send,
    rc::Retained,
    runtime::{AnyObject, Bool, ProtocolObject},
};
use objc2_foundation::{
    NSBundle, NSDictionary, NSError, NSObject, NSObjectProtocol, NSString, ns_string,
};
use objc2_user_notifications::{
    UNAuthorizationOptions, UNAuthorizationStatus, UNMutableNotificationContent, UNNotification,
    UNNotificationDefaultActionIdentifier, UNNotificationPresentationOptions,
    UNNotificationRequest, UNNotificationResponse, UNNotificationSettings, UNNotificationSound,
    UNUserNotificationCenter, UNUserNotificationCenterDelegate,
};

use crate::log::Log;
use crate::notify::{
    Backend, Notification, NotifyDone, NotifyError, Permission, Status, StatusDone,
};

/// Whether the process runs from an `.app` bundle with a bundle identifier.
pub fn bundled() -> bool {
    let bundle = NSBundle::mainBundle();
    bundle.bundleIdentifier().is_some()
        && bundle
            .bundleURL()
            .pathExtension()
            .is_some_and(|e| e.to_string() == "app")
}

type Clicked = Box<dyn Fn(Option<String>) + Send + Sync>;

define_class!(
    // SAFETY: NSObject has no subclassing requirements; the ivar is `Send + Sync` and
    // UserNotifications may call the delegate on any queue.
    #[unsafe(super(NSObject))]
    #[name = "GrafidaShellNotificationDelegate"]
    #[ivars = Clicked]
    pub struct NotificationDelegate;

    unsafe impl NSObjectProtocol for NotificationDelegate {}

    unsafe impl UNUserNotificationCenterDelegate for NotificationDelegate {
        /// Banners show even while the app is frontmost: the page decides whether to notify.
        #[unsafe(method(userNotificationCenter:willPresentNotification:withCompletionHandler:))]
        fn will_present(
            &self,
            _center: &UNUserNotificationCenter,
            _notification: &UNNotification,
            completion: &block2::DynBlock<dyn Fn(UNNotificationPresentationOptions)>,
        ) {
            completion.call((UNNotificationPresentationOptions::Banner
                | UNNotificationPresentationOptions::List
                | UNNotificationPresentationOptions::Sound,));
        }

        #[unsafe(method(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:))]
        fn did_receive(
            &self,
            _center: &UNUserNotificationCenter,
            response: &UNNotificationResponse,
            completion: &block2::DynBlock<dyn Fn()>,
        ) {
            let action = response.actionIdentifier();
            // SAFETY: a constant of the framework.
            if action.isEqualToString(unsafe { UNNotificationDefaultActionIdentifier }) {
                let info = response.notification().request().content().userInfo();
                let key: &AnyObject = ns_string!("url").as_ref();
                let url = info
                    .objectForKey(key)
                    .and_then(|v| v.downcast::<NSString>().ok())
                    .map(|v| v.to_string());
                (self.ivars())(url);
            }
            // Any other action (a dismissal) does nothing.
            completion.call(());
        }
    }
);

impl NotificationDelegate {
    fn new(clicked: Clicked) -> Retained<Self> {
        let this = <Self as objc2::AllocAnyThread>::alloc().set_ivars(clicked);
        // SAFETY: NSObject's designated initialiser.
        unsafe { msg_send![super(this), init] }
    }
}

/// The centre and its delegate (the centre holds its delegate weakly). UI thread.
pub struct Center {
    _center: Retained<UNUserNotificationCenter>,
    _delegate: Retained<NotificationDelegate>,
    log: Arc<Log>,
}

impl Center {
    /// `None` when the process is not an app bundle (the caller then uses
    /// `notify::Unsupported("unbundled")`).
    pub fn new(
        _mtm: MainThreadMarker,
        log: Arc<Log>,
        clicked: impl Fn(Option<String>) + Send + Sync + 'static,
    ) -> Option<Center> {
        if !bundled() {
            return None;
        }
        let center = objc2::exception::catch(AssertUnwindSafe(|| {
            UNUserNotificationCenter::currentNotificationCenter()
        }))
        .ok()?;
        let delegate = NotificationDelegate::new(Box::new(clicked));
        center.setDelegate(Some(ProtocolObject::from_ref(&*delegate)));
        Some(Center {
            _center: center,
            _delegate: delegate,
            log,
        })
    }
}

/// Wraps an `FnOnce` as the `Fn` a block needs; a second call does nothing.
fn once<A>(f: impl FnOnce(A) + Send + 'static) -> impl Fn(A) {
    let cell = Mutex::new(Some(f));
    move |a| {
        if let Some(f) = cell.lock().unwrap().take() {
            f(a);
        }
    }
}

fn permission_of(status: UNAuthorizationStatus) -> Permission {
    match status {
        UNAuthorizationStatus::NotDetermined => Permission::Prompt,
        UNAuthorizationStatus::Denied => Permission::Denied,
        // Authorized, Provisional, Ephemeral.
        _ => Permission::Granted,
    }
}

/// The current permission, read from the centre's settings.
fn read(then: impl FnOnce(Permission) + Send + 'static) {
    let block = RcBlock::new(once(move |settings: NonNull<UNNotificationSettings>| {
        // SAFETY: UserNotifications hands a live settings object to the block.
        let status = unsafe { settings.as_ref() }.authorizationStatus();
        then(permission_of(status));
    }));
    UNUserNotificationCenter::currentNotificationCenter()
        .getNotificationSettingsWithCompletionHandler(&block);
}

/// Shows the system prompt, then reads the permission again. An error from the request is not an
/// error here: the settings say what is now the case.
fn authorise(log: Arc<Log>, then: impl FnOnce(Permission) + Send + 'static) {
    let then = Mutex::new(Some(then));
    let block = RcBlock::new(move |_granted: Bool, error: *mut NSError| {
        // SAFETY: nil, or a live NSError for the duration of the block.
        if let Some(error) = unsafe { error.as_ref() } {
            log.line(
                "shell",
                &format!(
                    "notifications: the authorisation request failed: {}",
                    error.localizedDescription()
                ),
            );
        }
        if let Some(then) = then.lock().unwrap().take() {
            read(then);
        }
    });
    UNUserNotificationCenter::currentNotificationCenter()
        .requestAuthorizationWithOptions_completionHandler(
            UNAuthorizationOptions::Alert
                | UNAuthorizationOptions::Sound
                | UNAuthorizationOptions::Badge,
            &block,
        );
}

fn add(notification: Notification, done: NotifyDone) {
    let content = UNMutableNotificationContent::new();
    content.setTitle(&NSString::from_str(&notification.title));
    if !notification.body.is_empty() {
        content.setBody(&NSString::from_str(&notification.body));
    }
    if let Some(url) = &notification.url {
        let dictionary =
            NSDictionary::from_slices(&[ns_string!("url")], &[&*NSString::from_str(url)]);
        // SAFETY: a dictionary of strings, which is property-list data; `setUserInfo:` copies it.
        unsafe {
            let dictionary: Retained<NSDictionary> = Retained::cast_unchecked(dictionary);
            content.setUserInfo(&dictionary);
        }
    }
    if notification.sound {
        content.setSound(Some(&UNNotificationSound::defaultSound()));
    }
    let request = UNNotificationRequest::requestWithIdentifier_content_trigger(
        &NSString::from_str(&notification.id),
        &content,
        None,
    );
    let block = RcBlock::new(once(move |error: *mut NSError| {
        // SAFETY: nil, or a live NSError for the duration of the block.
        match unsafe { error.as_ref() } {
            Some(error) => done(Err(NotifyError::Failed(
                error.localizedDescription().to_string(),
            ))),
            None => done(Ok(())),
        }
    }));
    UNUserNotificationCenter::currentNotificationCenter()
        .addNotificationRequest_withCompletionHandler(&request, Some(&block));
}

impl Backend for Center {
    fn status(&self, done: StatusDone) {
        read(move |p| done(Status::of(p, true)));
    }

    fn request_permission(&self, done: StatusDone) {
        let log = self.log.clone();
        read(move |p| match p {
            Permission::Prompt => authorise(log, move |p| done(Status::of(p, true))),
            p => done(Status::of(p, true)),
        });
    }

    fn show(&self, notification: Notification, done: NotifyDone) {
        let log = self.log.clone();
        read(move |p| match p {
            Permission::Granted => add(notification, done),
            Permission::Prompt => authorise(log, move |p| {
                if p == Permission::Granted {
                    add(notification, done);
                } else {
                    done(Err(NotifyError::Denied));
                }
            }),
            _ => done(Err(NotifyError::Denied)),
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use objc2::sel;

    /// The class is wired to UserNotifications by selector name, so a typo would only show as a
    /// notification that never presents or clicks. This needs neither a bundle nor the centre.
    #[test]
    fn the_delegate_answers_both_selectors() {
        let delegate = NotificationDelegate::new(Box::new(|_| {}));
        assert!(delegate.respondsToSelector(
            sel!(userNotificationCenter:willPresentNotification:withCompletionHandler:)
        ));
        assert!(delegate.respondsToSelector(
            sel!(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:)
        ));
    }
}

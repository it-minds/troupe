// Running with the window closed (#1317), so that what the page hears while nobody is
// looking still becomes a notification: a session's news, a trigger's run ending.
//
//   closing the window   hides it rather than quitting, while the page says to keep
//                        running (its setting, on unless turned off); the page is told
//                        (`troupe://kept-running`) so it can say once where the app went
//   the tray             an icon (Windows, Linux) or a menu-bar item (macOS) with Open
//                        and Quit, the plain way to quit; a left click opens the window
//   the Dock             on macOS a click on the app's icon brings a hidden window back
//   start at login       the autostart plugin's entry, driven from here alone, which
//                        starts the app with `--hidden`: the window stays in the tray
//
// The window is made hidden (`tauri.conf.json`) and shown here once the app has started,
// unless it was started hidden, so a start at login never flashes a window. Opening the
// app again, or a click on a notification, comes forward through `notify::bring_forward`,
// which shows a hidden window as it does a minimised one.

use std::sync::atomic::{AtomicBool, Ordering};

use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{App, AppHandle, Emitter, Manager, RunEvent, State, Window, WindowEvent};
use tauri_plugin_autostart::ManagerExt;

use crate::notify::bring_forward;

/// What the page hears when the window was closed and the app kept running.
pub const KEPT_RUNNING: &str = "troupe://kept-running";

/// The argument a start at login passes, which keeps the window in the tray.
pub const HIDDEN: &str = "--hidden";

/// Whether closing the main window hides it, and whether the app is on its way out.
pub struct Background {
    keep: AtomicBool,
    quitting: AtomicBool,
}

impl Default for Background {
    // On until the page says otherwise, as its setting is.
    fn default() -> Self {
        Self {
            keep: AtomicBool::new(true),
            quitting: AtomicBool::new(false),
        }
    }
}

/// Whether a start's arguments ask for the window to stay hidden.
pub fn started_hidden<S: AsRef<str>>(args: &[S]) -> bool {
    args.iter().any(|a| a.as_ref() == HIDDEN)
}

/// The tray, and the window shown unless the app was started hidden.
pub fn setup(app: &mut App) {
    tray(app);
    let args: Vec<String> = std::env::args().collect();
    if !started_hidden(&args) {
        if let Some(window) = app.get_webview_window("main") {
            let _ = window.show();
        }
    }
}

// Linux finds its AppIndicator library when the tray is made and panics where there is
// none (stock GNOME without an extension); the app goes on without a tray there, and
// opening it again still brings the window back.
fn tray(app: &mut App) {
    let made = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| make_tray(app)));
    if !matches!(made, Ok(Ok(()))) {
        eprintln!("troupe: no tray on this desktop; opening Troupe again shows its window");
    }
}

fn make_tray(app: &mut App) -> tauri::Result<()> {
    let open_item = MenuItem::with_id(app, "open", "Open Troupe", true, None::<&str>)?;
    let quit_item = MenuItem::with_id(app, "quit", "Quit Troupe", true, None::<&str>)?;
    let menu = Menu::with_items(app, &[&open_item, &quit_item])?;
    let mut tray = TrayIconBuilder::with_id("main")
        .tooltip("Troupe")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| match event.id().as_ref() {
            "open" => bring_forward(app),
            "quit" => quit(app),
            _ => {}
        })
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                bring_forward(tray.app_handle());
            }
        });
    if let Some(icon) = app.default_window_icon() {
        tray = tray.icon(icon.clone());
    }
    tray.build(app)?;
    Ok(())
}

/// Quit for real: the window's close is not turned into hiding on the way out.
pub fn quit(app: &AppHandle) {
    app.state::<Background>()
        .quitting
        .store(true, Ordering::SeqCst);
    app.exit(0);
}

/// The main window's close hides it while the app is kept running. Any other window
/// closes as it always has.
pub fn on_window_event(window: &Window, event: &WindowEvent) {
    if window.label() != "main" {
        return;
    }
    if let WindowEvent::CloseRequested { api, .. } = event {
        let state = window.state::<Background>();
        if state.keep.load(Ordering::SeqCst) && !state.quitting.load(Ordering::SeqCst) {
            api.prevent_close();
            let _ = window.hide();
            let _ = window.emit_to("main", KEPT_RUNNING, ());
        }
    }
}

/// On macOS a click on the Dock icon of an app with its window hidden brings it back.
pub fn on_run_event(app: &AppHandle, event: &RunEvent) {
    #[cfg(target_os = "macos")]
    if let RunEvent::Reopen { .. } = event {
        bring_forward(app);
    }
    #[cfg(not(target_os = "macos"))]
    let _ = (app, event);
}

/// The page's setting: whether closing the window keeps the app running.
#[tauri::command]
pub fn background_keep(state: State<'_, Background>, keep: bool) {
    state.keep.store(keep, Ordering::SeqCst);
}

/// Whether the app starts at login, as the system has it.
#[tauri::command]
pub fn autostart_get(app: AppHandle) -> Result<bool, String> {
    app.autolaunch().is_enabled().map_err(|e| e.to_string())
}

/// Start the app at login, hidden in the tray, or stop.
#[tauri::command]
pub fn autostart_set(app: AppHandle, on: bool) -> Result<bool, String> {
    let launch = app.autolaunch();
    if on {
        launch.enable()
    } else {
        launch.disable()
    }
    .map_err(|e| e.to_string())?;
    launch.is_enabled().map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_start_at_login_stays_hidden_and_any_other_does_not() {
        assert!(started_hidden(&["troupe", HIDDEN]));
        assert!(!started_hidden(&["troupe"]));
        assert!(!started_hidden(&["troupe", "--session=s-1"]));
    }

    #[test]
    fn closing_keeps_running_until_the_page_says_otherwise() {
        let b = Background::default();
        assert!(b.keep.load(Ordering::SeqCst));
        assert!(!b.quitting.load(Ordering::SeqCst));
    }
}

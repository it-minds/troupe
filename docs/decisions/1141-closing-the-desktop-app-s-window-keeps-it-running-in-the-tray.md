---
number: 1141
title: Closing the desktop app's window keeps it running in the tray unless turned off, and the app may start at login hidden there
date: 2026-11-30
status: accepted
issue: 1317
paths:
  - clients/gui/apps/desktop/src-tauri/src/background.rs
  - clients/gui/apps/desktop/src-tauri/src/lib.rs
  - clients/gui/apps/desktop/src-tauri/tauri.conf.json
  - clients/gui/apps/desktop/src/background.ts
  - clients/gui/apps/desktop/src/views/Appearance.tsx
gist: Main window close hides it (setting `background`, default on); tray Open/Quit; start at login off by default, --hidden; window made hidden, shown in setup
---

- **Closing the main window hides it while the setting says to keep running**, which it
  does unless turned off. The page's watch on the plane and its daemon link go on, so
  notifications (a session's news, a trigger's run ending, #1312) reach a person with no
  window open. Not chosen: quitting on close, as before, since notifications were the point
  and a person had to leave a window open to get them.
- **The first close says where the app went, once**: an OS notification, kept as
  `background.told` on this computer. Windows users expect the close button to quit, and a
  silent tray icon is how an app gets reported as stuck.
- **A tray icon (Windows, Linux) or a menu-bar item (macOS) with Open and Quit.** Quit
  sets a flag the close handler reads, so the way out is never turned into hiding. On
  macOS a click on the Dock icon brings a hidden window back. Where Linux has no
  AppIndicator host, making the tray panics inside the library; that is caught, the app
  runs without a tray, and opening it again still shows the window.
- **Start at login is off by default** and is the system's own entry (the autostart
  plugin: the Run key, a LaunchAgent, an XDG autostart file), read and written through
  the shell, never kept in the page. It starts the app with `--hidden`.
- **The window is made hidden and shown in `setup`**, unless started hidden, so a start at
  login never flashes a window. Undo that and the window shows at every login.
- **A hidden page is kept awake**: the window's background throttling is turned off,
  which macOS honours, and the page holds a Web Lock while it keeps running, which
  WebView2 does not throttle or freeze a page for.
- **The setting is this computer's** (`troupe.pref.background`), not shared through the
  daemon: whether an app stays running is a fact about a machine, not a person.

Undone, closing the window quits the app again and nothing is said until it is reopened.

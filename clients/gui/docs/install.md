# Installing the desktop app past the operating system's warning

The installers are not signed by the operating systems, so each one will object when you
run it. [Security §6](../../../docs/admin/security.md#6-the-apps-are-not-os-code-signed)
says why, and which releases are signed. This page has the steps past each warning.

The installers are attached to each release of this repository, beside a `SHA256SUMS` over
everything in the release: check the SHA-256 against it before you run one, and do not hand
these to anyone outside the team.

```sh
# what the release says it contains, against what you downloaded
shasum -a 256 ~/Downloads/Troupe_0.1.0_universal.dmg     # macOS, Linux
certutil -hashfile Troupe_0.1.0_x64-setup.exe SHA256     # Windows
```

---

## Windows

SmartScreen shows **"Windows protected your PC"** and hides the Run button behind a link.

1. Right-click the downloaded `.exe` → **Properties** → tick **Unblock** → OK.
   This clears the mark-of-the-web and is usually enough on its own.
2. If SmartScreen still appears: **More info** → **Run anyway**.

From PowerShell, step 1 is:

```powershell
Unblock-File .\Troupe_0.1.0_x64-setup.exe
```

The installer is per-user (`installMode: currentUser`), so it needs no administrator. It
installs into `%LOCALAPPDATA%\Programs\troupe-desktop`. One from before 0.5.2 installed
into `%LOCALAPPDATA%\Troupe`, which Windows, ignoring case, reads as the daemon's state
directory `%LOCALAPPDATA%\troupe`; a newer one moves the app out of it and leaves the
sessions where they are. It will fetch the WebView2 runtime if Windows does not already
have it; every Windows 11 and most Windows 10 machines do.

## macOS

Gatekeeper refuses an unsigned, un-notarised app, and on recent macOS the old
Control-click-and-Open shortcut no longer works for one.

1. Open the `.dmg` and drag **Troupe** to Applications as usual.
2. Launch it once. macOS says it cannot verify the developer, and refuses.
3. **System Settings → Privacy & Security**, scroll to the bottom, and click
   **Open Anyway** next to the message about Troupe. Confirm.

If the app reports that it is **damaged and should be moved to the Bin**, that is the
quarantine attribute rather than a real problem, and this removes it:

```sh
xattr -dr com.apple.quarantine /Applications/Troupe.app
```

Run that only on a build whose checksum you have checked. It is exactly the step
notarisation exists to make unnecessary.

## Linux

Nothing blocks an unsigned build here; there is no signature to miss.

```sh
# AppImage — self-contained, needs only the executable bit
chmod +x Troupe_0.1.0_amd64.AppImage
./Troupe_0.1.0_amd64.AppImage

# Debian, Ubuntu
sudo apt install ./Troupe_0.1.0_amd64.deb

# Fedora, RHEL
sudo dnf install ./Troupe-0.1.0-1.x86_64.rpm
```

The build targets Ubuntu 22.04's glibc and WebKitGTK 4.1. It runs on anything that old
or newer; on anything older it will not start, and the AppImage is the only format that
might be made to.

---

## What you get and what you do not

Working: everything the browser build does, plus the one thing it cannot — the refresh
token kept outside the page, in `credentials.json` in your Troupe config directory
(`~/.config/troupe`, `%APPDATA%\troupe` on Windows), readable by your account alone, so
a relaunch does not mean signing in again. It is the file `troupe login` writes, so the
terminal client and the desktop app share one sign-in, and a machine signed in by the
installer opens the app signed in and at that plane. A sign-in an earlier release kept in
the operating system's credential store is moved there at the next launch. The sign-in
screen says where it is kept, so there is no guessing.

The shell also runs the *device* grant rather than the browser build's authorization-code
flow: a desktop app has no redirect to come back from, and the device grant is exactly
right for one.

The window opens where you last closed it, at that size: the place is kept in
`.window-state.json` in the app's own directory (`%APPDATA%\com.objective-mj.troupe` on
Windows, `~/Library/Application Support/com.objective-mj.troupe` on macOS,
`~/.config/com.objective-mj.troupe` on Linux). Delete it and the next launch opens
centred.

From 0.15.0 the app updates itself, only from a release the release key signed
([updating](../../../docs/user/updating.md#the-desktop-app)); one older than that is
updated once by its installer.

---

## Turning signing on

What turns it on and the runbooks are in the repository, not here; the state of it, and
what to expect from SmartScreen when it is on, is in
[security §6](../../../docs/admin/security.md#6-the-apps-are-not-os-code-signed).

On macOS, signing turns on the hardened runtime and `entitlements.plist`, which gives
WKWebView back the JIT the hardened runtime takes away. Nothing else is in that file, and
nothing else should be.

### The updater

It needs no key of its own: the release key signs the update payloads too
([security §5](../../../docs/admin/security.md#5-releases-signed-and-verified)).
On Linux it updates the AppImage; it cannot replace a file `apt` or `dnf` owns.

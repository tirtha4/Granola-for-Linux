# Granola on Linux

[Granola](https://www.granola.ai) only ships for macOS and Windows. It is an Electron app though, so the macOS `.dmg` already holds all of the app's JavaScript, which runs anywhere. It is just attached to a macOS runtime. This repo swaps in the Linux runtime and fixes what breaks. You get a real Linux app. No Wine, no VM, no emulation.

![Granola running on Linux](docs/screenshot.png)

## Run it

1. Download the `.dmg` from [granola.ai/download](https://www.granola.ai/download)
2. Install what you need: `sudo apt install g++-11 nodejs npm python3 curl make`
3. Run `./granola-linux.sh "Granola - AI Notepad.dmg"`
4. Open Granola from your app menu and sign in

That is it. The script installs to `~/Applications/granola`, adds a desktop entry, registers the `granola://` sign-in handler, and tests the build before it tells you it worked. Run `./uninstall.sh` to undo it.

Set `INSTALL_DIR=` to install somewhere else. You need x86-64 and g++ 11 or newer. Tested on Pop!\_OS (Ubuntu 20.04 base, glibc 2.32) with Granola 7.452.1 and Electron 42.7.0.

## Ubuntu 24.04 and newer: AppArmor

Ubuntu 24.04+ restricts unprivileged user namespaces, so Electron's sandbox aborts at launch with "The SUID sandbox helper binary was found, but is not configured correctly". VS Code, Slack and Chrome ship an AppArmor profile for this; Granola needs one too. `granola-linux.sh` detects the restriction and prints the command. Run it once (it needs `sudo`); the profile survives reinstalls and updates because the install path does not change:

```bash
sudo tee /etc/apparmor.d/granola >/dev/null <<'EOF'
abi <abi/4.0>,
include <tunables/global>

profile granola /home/YOU/Applications/granola/electron flags=(unconfined) {
  userns,
  include if exists <local/granola>
}
EOF
sudo apparmor_parser -r /etc/apparmor.d/granola
```

Replace `/home/YOU` with your home directory (or your `INSTALL_DIR`).

Trade-off: VS Code's profile points at a root-owned binary under `/usr/share`. This one points at a file in your home directory, which any process running as you can replace, so the profile lifts the user-namespace restriction for whatever sits at that path. It is still far safer than `--no-sandbox` (the app renders remote web content). A root-owned install (for example under `/opt`) avoids the trade-off but then every update needs root, which the automatic updater does not do.

## What works

| | |
|---|---|
| ✅ | Notes, editor, sync, AI features, and search. The core app. |
| ✅ | Sign-in with Google, Microsoft, or SSO |
| ✅ | Encrypted local database that survives restarts |
| ✅ | Microphone recording |
| ⚠️ | System audio capture is limited. The macOS build uses Core Audio to hear the other side of a call. On Linux the app falls back to a browser style capture path. |
| ❌ | Apple Calendar (EventKit). Google and Microsoft calendars still work, since those run on the server. |
| ❌ | Global hotkeys |
| ⚠️ | The app's own auto-update. `granola-update.sh` does it instead, see [Automatic updates](#automatic-updates). |

## Automatic updates

Run `./granola-update.sh --install-timer` once. It installs a systemd user timer that runs `granola-update.sh` every hour from 19:00 to 23:00. The first of those runs that finds Granola up to date, or installs the update, marks the day as done, so updates happen at most once a day, and only in the evening. A run missed while the computer was off is not caught up at boot, and the script does nothing before 19:00, even when systemd catches up a run missed during suspend.

When Granola's update feed has a newer version, the script downloads the `.dmg` to `~/.cache/granola-linux/`, builds it with `granola-linux.sh` into `~/Applications/granola-next`, then swaps it in place of `~/Applications/granola`. If Granola is open, the new build waits in `granola-next` and the next hourly run installs it once Granola is closed. The previous version is kept in `~/Applications/granola-prev`; to roll back, quit Granola and swap the two folders. A failed build leaves the installed version untouched. A desktop notification tells you when an update is installed, when one waits for Granola to close, and when a run fails.

- `./granola-update.sh --check` prints the installed and latest versions and changes nothing.
- `./granola-update.sh --force` runs now, even before 19:00 or if today's update is already done.
- `journalctl --user -u granola-update` shows the logs, `systemctl --user list-timers granola-update.timer` the next run.
- `./granola-update.sh --uninstall-timer` removes the timer. `./uninstall.sh` removes it too.

The timer runs the script from this folder, so keep the clone where it was when you installed the timer, or run `--install-timer` again after moving it.

## Build it yourself

If you would rather not run the script, the conversion takes six steps:

1. Extract the `.dmg` with a modern `7zz`. The `p7zip` in most distros cannot read its LZFSE compression.
2. Read the Electron version out of `Electron Framework.framework/.../Info.plist`, then download that exact Linux build.
3. Unzip the Linux runtime into your install folder and delete `resources/default_app.asar`.
4. Copy `app.asar`, `app.asar.unpacked`, and `icons/` from the bundle into the runtime's `resources/`. Skip every Mac binary, since they all sit behind `darwin` checks.
5. Patch the platform string inside `app.asar` so it reports `Windows`. Granola's API returns a 500 error for `platform=linux`, so sign-in fails without this.
6. Rebuild `better-sqlite3-multiple-ciphers` from the C++ source inside `app.asar.unpacked` using g++ 11 or newer. Granola's version adds an `updateHook()` that no public build has.

Four of those six fail with errors that do not point at the real cause. `granola-linux.sh` has the exact commands, with comments explaining each one.

## Notes

- Nothing here gets around licensing or sign-in. You use your own account and the app talks to Granola's real servers. The only patch is a platform label that their API refuses to accept.
- Granola's code belongs to Granola. Do not commit `app.asar` or the `.dmg`. The `.gitignore` covers both.
- Running the script again is safe. It wipes and rebuilds the install folder and leaves your notes in `~/.config/Granola` alone.
- `./uninstall.sh --purge` also removes the local notes cache and login.

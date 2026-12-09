# Fedore Kiosk Mode Based On SELinux

---

## Boot to Browser Lifecycle

When the machine powers on, control passes through 4 isolated layers before
the browser appears on screen:

```mermaid
flowchart TD
    Boot(["systemd / Boot"])
    SDDM["SDDM Display Manager"]
    SDDM_Cfg[("/etc/sddm.conf.d/*")]
    Kiosk["gnome-kiosk (Wayland)<br/>Single-window fullscreen; no desktop shell"]
    Script["gnome-kiosk-script<br/>Wipes /tmp/kiosk-chromium-profile"]
    Idle(["D-Bus IdleMonitor Watcher<br/>Runs in background"])
    Chrome["Chromium (XWayland)"]
    Policy{{"/etc/chromium/policies/managed/<br/>kiosk-policy.json"}}

    Boot --> SDDM
    SDDM_Cfg -.->|Reads| SDDM
    SDDM -->|gnome-kiosk-script-wayland.desktop| Kiosk
    Kiosk --> Script
    Script -.->|Spawns| Idle
    Script --> Chrome
    Policy -.->|Enforces| Chrome
```

The reason why I chose to use **Chromium** over **Firefox** is that somehow Chromium didn't **crash**
while I was trying to load it with a minimal Wayland compositor ; apart from the convenience
and familiarity it provides to normal users.

The crash happened when Firefox loaded in full-screen mode & `esc` was pressed or The `X` button
on middle top of screen was clicked on and it wanted to go to normal mode.

---

## Layer by Layer Breakdown

## Bootloader Layer (GRUB2 Instant Boot)

To eliminate boot delays and keep the boot menu out of sight during startup—including after
an unexpected power loss GRUB2 is configured for an immediate boot with a zero-second timeout.

### How It Works

* **Source Configuration (`/etc/default/grub`):** Stores the human-readable GRUB2 defaults.
Setting `GRUB_TIMEOUT=0` tells GRUB2 to boot the default Fedora kernel entry immediately
with no countdown, and `GRUB_TIMEOUT_STYLE=hidden` suppresses menu rendering.

* **Unclean Shutdown Behavior:** By default on single-OS installs, Fedora's `menu_auto_hide`
feature hides the menu after clean reboots but reveals it if the previous shutdown was unclean
(such as a power cut).
Explicitly forcing `GRUB_TIMEOUT=0` keeps the kiosk booting straight into SDDM even after a hard power loss.

Add or update these lines in `/etc/default/grub`:

```ini
GRUB_TIMEOUT=0
GRUB_TIMEOUT_STYLE=hidden
```

### Security & Recovery Note

`GRUB_TIMEOUT=0` removes the visible pause and discourages casual tampering,
but does not prevent someone from editing kernel boot parameters if they manage
to interrupt GRUB at firmware handoff (`Esc`/`F8`/`Shift`).
For full physical lockdown, we must set a GRUB superuser password (`grub2-setpassword`) &
a BIOS/UEFI firmware password together.

### Display Manager & Autologin

**Simple Desktop Display Manager (SDDM)** manages the graphical login lifecycle
and hands off the display seat to the user's Wayland session.

* **Configuration Precedence:** SDDM merges settings from `/usr/lib/sddm/sddm.conf.d/`,
`/etc/sddm.conf.d/` (in alphabetical order), and finally `/etc/sddm.conf`.
Placing the configuration in `/etc/sddm.conf.d/99-autologin.conf` ensures it overrides
KDE Plasma's default `kde_settings.conf`, provided no conflicting `[Autologin]` block exists in `/etc/sddm.conf`.  
Although if didn't work and you have KDE installed as a DE apart from our kiosk's DE
you could go to the `System Settings` and find `Login Screen` , click on `behaviour` or `configure Auto Login`
and from there setup your Autologin.

* **Session Resolution:** Setting `Session=gnome-kiosk-script-wayland` instructs
SDDM to look up `/usr/share/wayland-sessions/gnome-kiosk-script-wayland.desktop`.

* **Boot Loop Prevention (`Relogin=false`):** With `Relogin=false`, SDDM automatically
logs in the `kiosk` user only on initial boot. If an administrator terminates the `kiosk` session manually,
SDDM falls back to the login greeter instead of immediately logging `kiosk` back in.

### Wayland Compositor (`gnome-kiosk`)

Rather than loading a full desktop environment (like `GNOME` or `KDE`),
the session runs **`gnome-kiosk`**, a minimal **Mutter-based Wayland compositor**.

* **Window Enforcement:** `gnome-kiosk` strips away the top bar, dock, workspace switcher,
and window decorations. Any application window launched inside it is automatically maximized
to fill 100% of the display.

* **TTY Switching & Admin Escape:** By default, kiosk compositors can restrict virtual terminal switching.
A `systemd` user drop-in enables `--enable-vt-switch`, allowing administrators to press `Ctrl+Alt+F3` or `Ctrl+Alt+fn+F3`
to drop into `TTY3`, authenticate as an admin user, and manage the system
(e.g., running `sudo loginctl terminate-user kiosk` to get back to SDDM).

* **XWayland Bridge (`--ozone-platform=x11`):** Running Chromium natively on Wayland inside
`gnome-kiosk` can trigger a fatal `xdg_toplevel` protocol error (`Error 71`)
when pressing `Esc` (as the browser requests to exit full-screen while the compositor immediately forces it back)
(It's Probably what has happened to Firefox)
as well as **GPU/shared-memory** crashes during aggressive zoom operations. Forcing Chromium through XWayland
via `--ozone-platform=x11` and `--disable-dev-shm-usage` isolates window-state requests and stabilizes rendering.

### Application Layer (Chromium & Enterprise Policies)

Because `gnome-kiosk` already locks down the desktop environment, Chromium runs in **standard windowed mode**
rather than `--kiosk` mode. This preserves native **Back, Forward, Reload, and Home** buttons while locking down
browser capabilities via read-only enterprise policies.

* **Managed Policies (`/etc/chromium/policies/managed/kiosk-policy.json`):**
Owned by `root:root` (`0644`), this file is read by Chromium at startup and **cannot** be modified by the `kiosk` user.

  * **Navigation & Startup:** 
  `HomepageLocation`, `NewTabPageLocation`, `RestoreOnStartup` (`4`),
  and `ShowHomeButton` (`true`) ensure that startup, the Home button,
  and any new tab (`Ctrl+T` / `+`) all point directly to the designated kiosk homepage.

  * **Security Lockdown:** `DeveloperToolsAvailability` (`2`) disables DevTools/F12,
  `DownloadRestrictions` (`3`) blocks all file downloads,
  `IncognitoModeAvailability` (`1`) disables incognito windows,
  and `URLBlocklist` prevents access to internal configuration pages
  (`chrome://settings`, `chrome://flags`, `chrome://extensions`, `chrome://downloads`).

### Ephemeral State & Inactivity Reset

To ensure no personal data (cookies, logins, form history, or cached pages) persists between users,
the kiosk uses a **dual-layer wiping strategy** is implemented by `/home/kiosk/.local/bin/gnome-kiosk-script`.

1. **Clean Exit Policy (`ClearBrowsingDataOnExitList`):** 
When Chromium closes gracefully (e.g., via `SIGTERM` or clicking close),
Chromium clears history, cookies, cache, autofill, and site settings before exiting.

2. **Unclean Exit / Crash Resilience (`rm -rf`):** 
Chromium is launched with `--user-data-dir=/tmp/kiosk-chromium-profile`.
The `while true` watchdog loop deletes this entire directory (`rm -rf /tmp/kiosk-chromium-profile`)
before every launch. Even if the browser crashes or the machine loses power,
the next session starts from a completely blank profile.

3. **Inactivity Watchdog (`Mutter.IdleMonitor`):** A background subshell inside
`gnome-kiosk-script` polls Mutter's D-Bus interface (`org.gnome.Mutter.IdleMonitor.GetIdletime`)
every 10 seconds:
   * Once user input is detected (`idle_ms < 15000`), an `active` flag is set to `1`. 

   * If the user walks away and idle time reaches `IDLE_LIMIT_MS` (e.g., `300000` ms / 5 minutes)
   (This timer is set for a very short period of time and it should be set for the duration of each class period),
   the script sends `pkill -TERM` to Chromium and resets `active=0`.

   * The main loop catches the exit, deletes `/tmp/kiosk-chromium-profile`,
   and relaunches a fresh Chromium instance within 1 second. Because `active` resets to `0`,
   the browser does not loop-restart while the kiosk sits idle.

---

## System File & Directory Structure

| Path | Owner / Perms | Role in System |
| :--- | :--- | :--- |
| `/etc/default/grub` | GRUB2 source settings (`GRUB_TIMEOUT=0`, `GRUB_TIMEOUT_STYLE=hidden`) | Bootloader |
| `/etc/sddm.conf.d/99-autologin.conf` | `root:root` (`644`) | Configures SDDM to autologin `kiosk` into `gnome-kiosk-script-wayland` with `Relogin=false`. |
| `/usr/share/wayland-sessions/gnome-kiosk-script-wayland.desktop` | `root:root` (`644`) | Desktop entry that tells SDDM how to start the `gnome-kiosk` script session. |
| `/etc/chromium/policies/managed/kiosk-policy.json` | `root:root` (`644`) | Read-only enterprise policy locking down Chromium UI, URLs, downloads, and exit data clearing. |
| `/home/kiosk/.local/bin/gnome-kiosk-script` | `kiosk:kiosk` (`755`) | Main session entrypoint: runs the `IdleMonitor` watchdog, wipes `/tmp` profile, and loops Chromium. |
| `/tmp/kiosk-chromium-profile/` | `kiosk:kiosk` (`700`) | Ephemeral runtime profile directory; destroyed and recreated on every browser restart. |

---

## Security & Administrative Model

* **Least Privilege:** The `kiosk` account has no `sudo` privileges
and cannot modify `/etc/chromium/policies/managed/`, `/etc/sddm.conf.d/`, or system binaries.

* **SELinux Integrity:** Files under `/home/kiosk` maintain standard SELinux contexts
(`restorecon -Rv /home/kiosk`), and `kiosk` is mapped to the confined `xguest_u` user
(`semanage login -l`) with only `xguest_connect_network` enabled. Always test a full reboot
in permissive mode before enforcing, because the Wayland session and D-Bus calls must still function.

* **Administrative Access:** Administrators press `Ctrl+Alt+F3` to switch to TTY3,
log in with an admin account, and perform updates, inspect logs (`journalctl -u sddm -b`),
or log out of the kiosk (`sudo loginctl terminate-user kiosk`).

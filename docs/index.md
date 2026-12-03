# Fedora Hardened Web Kiosk

A production-ready Fedora Linux web kiosk that boots directly into a locked-down,
privacy-focused Chromium session with native navigation controls and
automatic session wiping.

## Overview

Instead of relying on Chromium's restrictive `--kiosk` flag
(which strips away browser navigation buttons), this architecture pairs
**`gnome-kiosk`** with **Chromium managed enterprise policies**.
The compositor handles full-screen isolation while Chromium retains native
**Back, Forward, Reload, and Home** controls—blocking DevTools, downloads, settings,
and administrative escape paths at the policy level.

Every user session runs from an ephemeral profile in `/tmp` that is destroyed and
recreated on exit, crash, or after 5 minutes of inactivity.

## Key Features

- **Instant Boot & Autologin:** GRUB2 (`GRUB_TIMEOUT=0`) boots straight into SDDM,
automatically launching the unprivileged `kiosk` user (`UID 1002`) into
`gnome-kiosk-script-wayland`.

- **Policy-Locked Chromium:** System-wide JSON policies
(`/etc/chromium/policies/managed/`) enforce the homepage and new-tab URL,
disable DevTools and downloads, and block internal browser pages
(`chrome://settings`, `chrome://flags`, etc.).

- **Wayland Stability:** Runs Chromium via XWayland (`--ozone-platform=x11`) with
`--disable-dev-shm-usage` to prevent Wayland `Esc` full-screen protocol crashes
and zoom buffer exhaustion.

- **Zero-Persistence Privacy:** Combines `ClearBrowsingDataOnExitList` with
a `while true` watchdog loop that wipes `/tmp/kiosk-chromium-profile`
before every relaunch.

- **Idle Auto-Reset:** Queries GNOME Mutter's `IdleMonitor` over
D-Bus (`gdbus`) to gracefully close and reset the browser after
5 minutes of inactivity.

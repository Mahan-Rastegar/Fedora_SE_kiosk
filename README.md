# Fedora Hardened Web Kiosk

A production-ready Fedora Linux web kiosk that boots directly into a locked-down,
privacy-focused Chromium session with native navigation controls and
automatic session wiping.

## Overview

Instead of relying on Chromium's restrictive `--kiosk` flag
(which strips away browser navigation buttons), this architecture pairs
**`gnome-kiosk`** with **Chromium managed enterprise policies**.
The compositor handles full-screen isolation while Chromium retains native
**Back, Forward, Reload, and Home** controls blocking DevTools, downloads, settings,
and administrative escape paths at the policy level.

Every user session runs from an ephemeral profile in `/tmp` that is destroyed and
recreated on exit, crash, or after 5 minutes of inactivity.

## Features

- **Instant Boot & Autologin**

- **Policy-Locked Chromium**

- **Wayland Stability**

- **Zero-Persistence Privacy**

- **Idle Auto-Reset**

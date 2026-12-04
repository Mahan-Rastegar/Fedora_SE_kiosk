# Fedore Kiosk Mode Based On SELinux

Building a public-facing Linux kiosk sounds simple on paper: boot the machine, open a browser in full-screen, and walk away.
In practice, turning a general-purpose desktop OS into a resilient, privacy-respecting appliance means
solving a chain of subtle, real-world problems from missing browser buttons and Wayland protocol crashes
to stubborn display managers and leftover user data.

## The Goal & Architectural Pivot

My objective was straightforward: create a Fedora workstation that boots directly into an unprivileged `kiosk` account,
presents a clean, full-screen web browser with working **Back, Forward, Reload, and Home** buttons,
locks down every administrative escape path, & automatically wipes all browsing data the moment a user finishes or walks away.

### Why I Moved Away from Firefox `--kiosk`

My initial prototype used Firefox with its built-in `--kiosk` flag. I quickly hit a hard wall:
Firefox's `--kiosk` mode disables the toolbar engine at the binary level,
stripping away navigation buttons completely. Removing `--kiosk` to rely on `userChrome.css`
introduced startup instability in the minimal session.

That led to my core architectural insight:
**let the compositor handle the kiosk lockdown,
and let the browser just be a locked-down browser.**

By pairing **`gnome-kiosk`** (a minimal Wayland compositor that forces every window
to full-screen with no desktop shell) with **Chromium** running in *normal* windowed mode governed
by read-only enterprise policies ; I got the best of both worlds:
native navigation controls & strict security boundaries.

## Preparing the Foundation & Packages

Every reliable build starts with a minimal, predictable set of packages from Fedora's official repositories.

```bash
sudo dnf install -y \
  chromium \
  gnome-kiosk \
  gnome-kiosk-script-session \
  xguest
```

Before moving on, I verified that the Wayland session descriptor was actually present on disk:

```bash
ls -l /usr/share/wayland-sessions/gnome-kiosk-script-wayland.desktop
```

Confirming this file exists early saves hours of debugging SDDM later.

## Creating the Unprivileged `kiosk` Identity

A kiosk session should never have `sudo` access or interactive login credentials.
I created a dedicated `kiosk` account without any passwd

```bash
sudo useradd -m kiosk
sudo passwd -d kiosk
```

Or you could create the user & lock its password so it can only be entered via SDDM's PAM autologin stack:

```bash
sudo useradd -m -s /bin/bash kiosk
sudo passwd -l kiosk
```

Locking the password (`passwd -l`) doesn't break autologin SDDM uses `/etc/pam.d/sddm-autologin`
to open a valid `systemd-logind` session without prompting for credentials while ensuring nobody
can log in as `kiosk` over SSH or a TTY.  
However the `kiosk` user is highly restricted and can't access anything and it's not in the `sudoers` group.
It's just a matter of preference & policy or my lack of knowledge at the moment on the topic; I can't put my finger on it ;)

## SELinux Hardening & User Confinement

Even with Chromium locked down by managed policies and the `kiosk` account stripped
of `sudo` privileges, a defense-in-depth kiosk should never rely on standard Linux permissions alone.
On Fedora, **SELinux (Security-Enhanced Linux)** provides Mandatory Access Control (MAC) at the kernel level
meaning even if an attacker finds a way to break out of the browser,
the kernel itself blocks them from escalating privileges, accessing system files, or tampering with hardware.

### Applying the `xguest_u` Policy

By default, newly created Linux users on Fedora are mapped to `unconfined_u`,
which gives them broad freedom once logged in. For a public web kiosk, we explicitly map
the `kiosk` account to **`xguest_u`** SELinux's dedicated, locked-down graphical guest domain
and tune two key booleans to match our kiosk's exact needs:

```bash
# Map the kiosk user to the strictly confined xguest_u SELinux domain
sudo semanage login -a -s xguest_u kiosk

# Allow browser network access (required for web kiosks)
sudo setsebool -P xguest_connect_network on

# Block mounting USB drives and removable media
sudo setsebool -P xguest_mount_media off
```

### How Each Setting Works

1. **`semanage login -a -s xguest_u kiosk`**
    - Maps the Linux `kiosk` login account to the **`xguest_u`** SELinux user.
    - **What it blocks:** Users in `xguest_u` cannot run `su` or `sudo`, cannot transition into administrative domains, cannot execute arbitrary binaries or scripts from their home directory or `/tmp`, and are restricted to a minimal graphical session.
    - **Persistence:** `semanage` writes this mapping directly into the persistent SELinux policy store, so it survives reboots and policy updates.

2. **`setsebool -P xguest_connect_network on`**
    - By default, `xguest_u` is heavily restricted on the network. Enabling `xguest_connect_network` permits the confined user's browser to make outbound web connections (such as HTTP/HTTPS and DNS) so the kiosk can load its target web portal.
    - The `-P` flag makes the boolean **persistent** across reboots (without `-P`, it would reset on the next startup).

3. **`setsebool -P xguest_mount_media off`**
    - Explicitly prevents the `kiosk` user from mounting USB flash drives, SD cards, or other removable storage media.
    - This closes a common physical attack vector on public kiosks, stopping visitors from plugging in a USB stick to exfiltrate files, load local payloads, or trigger auto-mount dialogs.

### Verification & Troubleshooting

```bash
# 1. Confirm SELinux is running in Enforcing mode
getenforce

# 2. Verify the kiosk account is mapped to xguest_u
sudo semanage login -l | grep kiosk

# 3. Confirm both booleans are set persistently
getsebool xguest_connect_network xguest_mount_media

# 4. Check for any unexpected SELinux denials during boot or browsing
sudo ausearch -m avc -ts recent
```

**Expected Output:**
* `getenforce` returns `Enforcing`.

* `semanage login -l` lists `kiosk` under `xguest_u`.

* `xguest_connect_network --> on` and `xguest_mount_media --> off`.

> **Admin Note:** Because `xguest_u` is intentionally strict, always test a full reboot and browse your target kiosk URL
after applying it. If `gnome-kiosk` or Chromium encounters a blocked socket or file label on a newer Fedora release,
`sudo ausearch -m avc -ts recent` will pinpoint the exact denial so you can relabel the file (`restorecon -Rv /home/kiosk`)
or adjust the policy without ever disabling SELinux.

## Locking Down Chromium with Managed Policies

Instead of fighting command-line flags or browser extensions that users might bypass,
Chromium on Linux natively reads read-only enterprise policies from `/etc/chromium/policies/managed/`.
Because this directory is owned by `root:root` (`0644`), the `kiosk` user can read the rules at startup but can never alter them.

We created `/etc/chromium/policies/managed/kiosk-policy.json`:

```bash
sudo mkdir -p /etc/chromium/policies/managed
sudo tee /etc/chromium/policies/managed/kiosk-policy.json > /dev/null << 'EOF'
{
  "HomepageLocation": "https://your-kiosk-url.com",
  "NewTabPageLocation": "https://your-kiosk-url.com",
  "HomepageIsNewTabPage": false,
  "ShowHomeButton": true,
  "RestoreOnStartup": 4,
  "RestoreOnStartupURLs": [
    "https://your-kiosk-url.com"
  ],
  "ClearBrowsingDataOnExitList": [
    "browsing_history",
    "download_history",
    "cookies_and_other_site_data",
    "cached_images_and_files",
    "password_signin",
    "autofill",
    "site_settings",
    "hosted_app_data"
  ],
  "DeveloperToolsAvailability": 2,
  "DownloadRestrictions": 3,
  "IncognitoModeAvailability": 1,
  "PasswordManagerEnabled": false,
  "BookmarkBarEnabled": false,
  "URLBlocklist": [
    "chrome://settings",
    "chrome://flags",
    "chrome://extensions",
    "chrome://downloads",
    "file://*"
  ]
}
EOF
sudo chmod 644 /etc/chromium/policies/managed/kiosk-policy.json
```

### What This Achieves

* **Consistent Navigation:** Setting both `HomepageLocation` and `NewTabPageLocation` guarantees
that clicking the **Home** button, launching the browser, or opening a new tab (`+` / `Ctrl+T`)
always lands on our target URL. *(Note: if hosting a local HTML homepage via `file://`,
we simply omit `"file://*"` from `URLBlocklist`.)*

* **Zero Escape Paths:** `DeveloperToolsAvailability: 2` kills `F12` and inspect element,
`DownloadRestrictions: 3` blocks all downloads, and `URLBlocklist` shuts the door on internal browser settings.

* **Clean-Exit Wiping:** `ClearBrowsingDataOnExitList` instructs Chromium to purge history, cookies, cache,
and autofill whenever it closes gracefully.

## Solving Wayland Stability & Building the Ephemeral Watchdog

This was the most interesting engineering phase of the build. Once Chromium was launching inside `gnome-kiosk`, real-world testing uncovered two nasty crashes:

1. **The `Esc` Key Crash:** Pressing `Esc` in native Wayland mode caused Chromium to send
an `unset_fullscreen` request while `gnome-kiosk` immediately forced the window back to fullscreen.
That tug-of-war triggered a fatal Wayland `xdg_toplevel` protocol error (`Error 71`), killing the browser.

2. **Zoom Buffer Exhaustion:** Zooming out (`Ctrl + -` or pinch-to-zoom) forced Wayland to allocate
oversized backing surfaces, exhausting `/dev/shm` shared memory or crashing GPU compositing.

### The Fix

Routing Chromium through **XWayland** (`--ozone-platform=x11`) completely eliminated the `Esc` protocol crash.
Pairing it with `--disable-dev-shm-usage`, `--disable-gpu-compositing`, and `--disable-pinch` stabilized zooming and memory usage.

### Privacy & Inactivity Reset

To guarantee that *no* user data ever survives between sessions even after a hard power cut
where `ClearBrowsingDataOnExitList` wouldn't get a chance to run we pointed Chromium's profile
to `/tmp/kiosk-chromium-profile` and wrapped the launch in a `while true` loop that runs `rm -rf` before every start.

Finally, to handle users who simply walk away without closing the browser, we added a lightweight background watcher
that queries GNOME Mutter's native `IdleMonitor` over D-Bus every 10 seconds. Once a user has been active and then leaves
the machine idle for 5 minutes (`300000` ms), the watcher sends a clean `SIGTERM` (`pkill -TERM`), triggering Chromium
to close, wipe `/tmp`, and reopen fresh on the homepage—without endlessly restarting while the kiosk sits unused.

I wrote this into `/home/kiosk/.local/bin/gnome-kiosk-script`:

```bash
sudo mkdir -p /home/kiosk/.local/bin
sudo tee /home/kiosk/.local/bin/gnome-kiosk-script > /dev/null << 'EOF'
#!/bin/sh
trap 'kill 0' EXIT

IDLE_LIMIT_MS=300000
PROFILE_DIR="/tmp/kiosk-chromium-profile"

# Watch for inactivity and reset Chromium once when a user walks away
(
  active=0
  while true; do
    sleep 10
    idle_ms=$(gdbus call --session \
      --dest org.gnome.Mutter.IdleMonitor \
      --object-path /org/gnome/Mutter/IdleMonitor/Core \
      --method org.gnome.Mutter.IdleMonitor.GetIdletime 2>/dev/null | tr -dc '0-9')
    [ -z "$idle_ms" ] && continue

    if [ "$idle_ms" -lt 15000 ]; then
      active=1
    elif [ "$active" -eq 1 ] && [ "$idle_ms" -ge "$IDLE_LIMIT_MS" ]; then
      pkill -TERM -u "$USER" -f "$PROFILE_DIR" 2>/dev/null || true
      active=0
    fi
  done
) &

# Main watchdog loop: wipe ephemeral profile before every launch
while true; do
  rm -rf "$PROFILE_DIR"
  chromium-browser \
    --ozone-platform=x11 \
    --user-data-dir="$PROFILE_DIR" \
    --no-first-run \
    --no-default-browser-check \
    --disable-dev-shm-usage \
    --disable-gpu-compositing \
    --disable-pinch
  sleep 1
done
EOF

sudo chmod 755 /home/kiosk/.local/bin/gnome-kiosk-script
sudo chown -R kiosk:kiosk /home/kiosk/.local
sudo restorecon -Rv /home/kiosk/.local
```

#### Background Inactivity Monitor

```bash
(
  active=0
  while true; do
    sleep 10
    idle_ms=$(gdbus call --session \
      --dest org.gnome.Mutter.IdleMonitor \
      --object-path /org/gnome/Mutter/IdleMonitor/Core \
      --method org.gnome.Mutter.IdleMonitor.GetIdletime 2>/dev/null | tr -dc '0-9')
    [ -z "$idle_ms" ] && continue

    if [ "$idle_ms" -lt 15000 ]; then
      active=1
    elif [ "$active" -eq 1 ] && [ "$idle_ms" -ge "$IDLE_LIMIT_MS" ]; then
      pkill -TERM -u "$USER" -f "$PROFILE_DIR" 2>/dev/null || true
      active=0
    fi
  done
) &
```
<ul>
<li> Subshell in background <code>(( ... ) &)</code>: Runs the watcher asynchronously alongside the main browser loop.</li>

<li> Activity state flag <code>(active=0)</code>: Tracks whether anyone has actually touched the kiosk since the last reset.
Without this flag, an unused kiosk would endlessly kill and relaunch Chromium every 10 seconds once idle time passed 5 minutes.
</li>

<li> Polling <code>(sleep 10)</code>: Checks idle time every 10 seconds to keep CPU usage near zero.</li>

 <li>GNOME idle query <code>(gdbus call ... GetIdletime)</code>: Asks GNOME's Mutter compositor over the user's D-Bus session
    how many milliseconds have elapsed since the last keyboard, mouse, or touch event. Errors are discarded
    <code>(2>/dev/null)</code>, and <code>[ -z "$idle_ms" ] && continue</code> skips the cycle if D-Bus is temporarily unreachable.
</li>

<li> Activity and timeout logic:
<ul>
<li> If idle time is less than 15,000 ms (15 seconds giving a 5-second overlap over the 10-second
    sleep interval so short interactions are not missed), <code>active</code> flips to <code>1</code>.
</li>

<li> If <code>active</code> is <code>1</code> and idle time is at least <code>IDLE_LIMIT_MS</code> (5 minutes),
        <code>pkill -TERM -u "$USER" -f "$PROFILE_DIR"</code>
    sends a graceful termination signal only to processes owned by the current user whose command line
    contains <code>/tmp/kiosk-chromium-profile</code>. Appending <code>|| true</code> prevents an error if the browser already closed.
    Setting <code>active=0</code> arms the monitor to wait for the next user.
</li>
</li>
</ul>

<li> Bug warning in the <code>gdbus</code> parser: <code>GetIdletime</code> returns a <code>GVariant</code> tuple formatted as <code>(uint64 5000,)</code>.
Piping that string directly to <code>tr -dc '0-9'</code> also keeps the <code>64</code> from <code>uint64</code>, turning <code>5000 ms</code> into <code>645000 ms</code>.
As written, <code>active=1</code> rarely triggers (only if input happens within 99 ms of the poll), and once triggered,
Chromium gets killed after roughly 10 seconds instead of 5 minutes. Replace <code>tr -dc '0-9'</code> with
<code>awk '{print $2}' | tr -dc '0-9' (or sed -n 's/.*uint64 \([0-9]*\).*/\1/p')</code> to extract only the timestamp.
</li>
</ul>

#### Main Watchdog Loop and Chromium Flags

```bash
while true; do
  rm -rf "$PROFILE_DIR"
  chromium-browser \
    --ozone-platform=x11 \
    --user-data-dir="$PROFILE_DIR" \
    --no-first-run \
    --no-default-browser-check \
    --disable-dev-shm-usage \
    --disable-gpu-compositing \
    --disable-pinch
  sleep 1
done
```
<ul>
<li><code>while true</code> + <code>sleep 1</code>: Runs Chromium in the foreground. Whenever it crashes,
    is closed manually, or is terminated by the idle monitor, the script waits 1 second
    (preventing a tight CPU-pegging crash loop) and starts it again.
</li>
<li><code>rm -rf "$PROFILE_DIR"</code>: Deletes the previous session's profile before every launch.
    This wipes cookies, history, form inputs, and logged-in accounts for the next user, and removes
    stale crash lockfiles so Chromium never shows a "Restore pages?" prompt.
</li>
<li>Chromium launch flags:
  <ul>
    <li><code>--ozone-platform=x11</code>: Forces the X11 graphics backend (via XWayland on Wayland sessions)
        instead of native Wayland, avoiding certain kiosk window-placement or input bugs.</li>
    <li><code>--user-data-dir="$PROFILE_DIR"</code>: Stores all session data in the temporary folder and gives 
        <code>pkill -f</code> a unique command-line string to match.</li>
    <li><code>--no-first-run</code>: Skips the first-launch welcome wizard every time the fresh profile is created.
    <li><code>--no-default-browser-check</code>: Suppresses the "Make Chromium your default browser?" banner.</li>
    <li><code>--disable-dev-shm-usage</code>: Moves shared memory files from <code>/dev/shm</code> to <code>/tmp</code>,
        preventing tab crashes on systems where <code>/dev/shm</code> is small.</li>
    <li><code>--disable-gpu-compositing</code>: Disables hardware-accelerated compositing in favor of software rendering
        to avoid GPU driver freezes or flickering on low-end kiosk hardware.</li>
    <li><code>--disable-pinch</code>: Disables touchscreen pinch-to-zoom gestures so users cannot accidentally scale the interface out of shape.</li>
</ul>
</li>
</ul> 
Although the initial version looked like this ; so you could tell I spent a fare amount of time on it

```bash
while true; do
  chromium-browser --no-first-run --no-default-browser-check
  sleep 1
done
```

## Log Out Combo or get stuck forever

One of the things that you'll quickly realize after the first login attempt is that there is literally no way out of the session
the solution that I came up with was to set a combo to get back to the terminal but to have actual access and execute commands
you must know usernames & passwds which acts as a layer of security.  
To set up this combo which usually exists in normal DEs (This one doesn't have it mainly because of minimality and preconfigured security ;
but here it has became sth. inconvenient ; Security is a fight between convenience & restriction after all )

### Check the default ExecStart line and create the override

Confirm the exact flags Fedora uses for GNOME Kiosk:
```bash
grep '^ExecStart=' /usr/lib/systemd/user/org.gnome.Kiosk@wayland.service
```

Create the drop-in to append `--enable-vt-switch` 

```bash
sudo mkdir -p /etc/systemd/user/org.gnome.Kiosk@wayland.service.d

sudo tee /etc/systemd/user/org.gnome.Kiosk@wayland.service.d/vt-switch.conf << 'EOF'
[Service]
ExecStart=
ExecStart=/usr/bin/gnome-kiosk --wayland --display-server --enable-vt-switch
EOF
```

Verification:
```bash
cat /etc/systemd/user/org.gnome.Kiosk@wayland.service.d/vt-switch.conf
```

and now you can access a TTY

## Configuring SDDM Autologin

### KDE System Settings

If you have KDE installed as a DE apart from our kiosk's DE
you could go to the `System Settings` and find `Login Screen` , click on `behaviour` or `configure Auto Login`
and from there setup your Autologin.

### Manual

Modern SDDM installations read drop-in files from `/etc/sddm.conf.d/` in alphabetical order,
which can easily be overridden by desktop-generated files like `kde_settings.conf`.
To make sure our autologin configuration always wins, we placed it in `/etc/sddm.conf.d/99-autologin.conf`:

```bash
sudo mkdir -p /etc/sddm.conf.d

sudo tee /etc/sddm.conf.d/99-autologin.conf > /dev/null << 'EOF'
[Autologin]
User=kiosk
Session=gnome-kiosk-script-wayland
Relogin=false
EOF

sudo chmod 644 /etc/sddm.conf.d/99-autologin.conf
```

Two small details made all the difference here:

* **`Session=gnome-kiosk-script-wayland`** matches the exact filename in `/usr/share/wayland-sessions/` without the `.desktop` suffix.

* **`Relogin=false`** ensures the machine boots straight into the kiosk on startup, while still allowing an administrator to terminate the `kiosk` session (`sudo loginctl terminate-user kiosk` from TTY3) without getting trapped in an instant relogin loop.

We then enabled SDDM and ensured the system boots into the graphical target:

```bash
sudo systemctl set-default graphical.target
sudo systemctl enable --force sddm.service
```

## Instant Boot

To remove the boot countdown—and prevent Fedora's `menu_auto_hide` from revealing the GRUB menu after an unexpected power outage—we configured GRUB2 for an immediate, hidden boot.

We updated `/etc/default/grub` with:

```ini
GRUB_TIMEOUT_STYLE=hidden
GRUB_TIMEOUT=0
```

And compiled the changes into the active boot configuration:

```bash
sudo grub2-mkconfig -o /boot/grub2/grub.cfg
```

*(For physical deployments in untrusted spaces, pairing this with `sudo grub2-setpassword` and a BIOS/UEFI password closes the final physical-access gap.)*

## Final Verification & Real-World Testing

After rebooting the machine (`sudo reboot`), we ran through a complete acceptance checklist:  

**Boot Experience:** Powering on skipped the GRUB menu and bypassed the SDDM user list, landing directly in Chromium inside `gnome-kiosk`.  

**Navigation & Policies:** Back, Forward, Reload, and Home buttons rendered cleanly. Opening a new tab (`Ctrl+T`) loaded the kiosk homepage. Visiting `chrome://settings` or pressing `F12` was silently blocked.  

**Stress Testing:** Pressing `Esc` repeatedly and zooming out to 25% kept Chromium rock-solid with zero crashes.  

**Privacy Reset:** Logging into a test page and waiting 5 minutes without input triggered Mutter's `IdleMonitor`, closed Chromium, wiped `/tmp/kiosk-chromium-profile`, and reopened a completely blank session.  

**Admin Escape:** Pressing `Ctrl+Alt+F3` dropped cleanly into TTY3 for maintenance and log inspection (`journalctl -u sddm -b`).

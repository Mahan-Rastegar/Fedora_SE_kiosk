# Fedore Kiosk Mode Based On SELinux: Fleet Networking & Remote Management Report

---

## Network Topology & Segmentation

In a well-designed kiosk network, public-facing devices should never sit on the same flat subnet
as your IT workstations or internal servers. Instead, we separate them into isolated VLANs
and use a **pull-based (outbound-only)** management model.

With **Tactical RMM**, your Fedora kiosks **do not need SSH or any inbound ports open**.
Each kiosk initiates an encrypted outbound HTTPS (`TCP 443`) connection back to the Tactical RMM server
in the IT room. Even if someone unplugs a kiosk and plugs their own laptop into that wall jack,
they cannot reach the IT room's management network.

### Fleet Network Architecture Graph

```mermaid
flowchart TB
    subgraph PUBLIC["Public / Floor Network (VLAN 30 - Kiosks)"]
        K1["Fedora Kiosk #1<br/>tacticalagent + meshagent"]
        K2["Fedora Kiosk #2<br/>tacticalagent + meshagent"]
        K3["Fedora Kiosk #N<br/>tacticalagent + meshagent"]
    end

    subgraph FW["Core Firewall / Router"]
        RULES["Firewall Policy:<br/>Allow VLAN 30 -> RMM Server TCP 443 ONLY<br/>Block VLAN 30 -> VLAN 10 (IT Admin)<br/>Block Kiosk-to-Kiosk Traffic"]
    end

    subgraph MGMT["IT Room / Server VLAN (VLAN 20)"]
        TRMM["Tactical RMM Server<br/>Nginx Reverse Proxy (HTTPS 443)<br/>rmm. / api. / mesh."]
    end

    subgraph ITROOM["IT Admin Workstations (VLAN 10)"]
        ADMIN["IT Technician Browser<br/>Web Dashboard + 2FA"]
    end

    K1 -->|"Outbound HTTPS (443)"| FW
    K2 -->|"Outbound HTTPS (443)"| FW
    K3 -->|"Outbound HTTPS (443)"| FW
    FW -->|"Allowed 443 Only"| TRMM
    ADMIN -->|"HTTPS (443) Web Console"| TRMM
```

---

## How Tactical RMM Works Underneath

**Tactical RMM** is an open-source remote monitoring and management platform built
with **Django**, **Vue.js**, and **Golang**, tightly integrated with **MeshCentral**
for live remote desktop and terminal access.

Rather than exposing a dozen messy ports, Tactical RMM routes everything cleanly through
**Nginx** on standard HTTPS port `443` using **three subdomains**:

1. **`rmm.yourdomain.local`** — Serves the Vue.js graphical web console that 
IT technicians open in their browser.

2. **`api.yourdomain.local`** — Handles the Django REST API, WebSockets (Daphne),
and the **NATS** messaging bus that pushes live commands and scripts to the Fedora kiosks.

3. **`mesh.yourdomain.local`** — Runs **MeshCentral**, which powers the browser-based remote terminal,
file browser, and "Take Control" remote desktop.

### Tactical RMM Internal Data Flow Graph

```mermaid
flowchart LR
    ADMIN["IT Room Browser"] -->|"HTTPS 443"| NGINX["Nginx Reverse Proxy"]
    KIOSK["Fedora Kiosk<br/>(tacticalagent + meshagent)"] -->|"Outbound HTTPS 443<br/>& WebSockets"| NGINX

    subgraph SERVER["Tactical RMM Server Stack"]
        NGINX -->|"rmm.*"| VUE["Vue.js Web UI"]
        NGINX -->|"api.*"| DJANGO["Django API + Daphne"]
        NGINX -->|"api.* (NATS)"| NATS["NATS Message Bus"]
        NGINX -->|"mesh.*"| MESH["MeshCentral Server"]
        DJANGO <--> PG[("PostgreSQL DB")]
        DJANGO <--> REDIS[("Redis + Celery<br/>Task Scheduler")]
        NATS <--> DJANGO
    end
```

> **Official Deep Dive:** Read the full architectural breakdown in the official Tactical RMM documentation: [How It All Works](https://docs.tacticalrmm.com/howitallworks/).

---

## Step-by-Step Deployment Guide

### Prepare the IT Room Server & DNS

Tactical RMM runs comfortably on a dedicated Linux virtual machine
(Debian or Ubuntu Server LTS) inside the IT room.

* **Recommended Hardware on the Docs:** 4 vCPUs, 8 GB RAM, 40+ GB SSD storage (scales easily to hundreds of kiosks).

* **Static IP:** Assign a fixed IP address on the Server VLAN (for example, `10.20.0.10`).

* **DNS Records:** Create three `A` records pointing to that server IP on the internal DNS server
(or public DNS if managing kiosks across remote branches):
  * `rmm.yourdomain.com` $\rightarrow$ `10.20.0.10`

  * `api.yourdomain.com` $\rightarrow$ `10.20.0.10`

  * `mesh.yourdomain.com` $\rightarrow$ `10.20.0.10`

### Install Tactical RMM

Tactical RMM provides an automated installation script that sets up Nginx,
PostgreSQL, Redis, NATS, Django, Vue, and MeshCentral together with TLS certificates.

Follow the official server installation guide here:
* **Official Server Install Docs:** [https://docs.tacticalrmm.com/install_server/](https://docs.tacticalrmm.com/install_server/)

Once the installer finishes, open `https://rmm.yourdomain.com` from your IT room workstation,
log in with the administrator account, and immediately enable **Two-Factor Authentication (2FA)**.

### Configure Firewall Rules (Port Matrix)

Because all agent traffic is outbound-initiated over HTTPS, the firewall rules stay remarkably clean and easy to audit:

| Source | Destination | Port / Protocol | Purpose |
| :--- | :--- | :--- | :--- |
| **Kiosk VLAN (VLAN 30)** | Tactical RMM Server | `TCP 443` | Agent check-ins, NATS commands, MeshCentral relay |
| **Kiosk VLAN (VLAN 30)** | Internal DNS / NTP | `UDP 53`, `UDP 123` | Domain resolution and accurate clock sync (required for TLS) |
| **Kiosk VLAN (VLAN 30)** | IT Admin VLAN (VLAN 10) | **DENY ALL** | Prevents public kiosks from reaching IT workstations |
| **IT Admin VLAN (VLAN 10)** | Tactical RMM Server | `TCP 443` | Graphical web dashboard access for technicians |
| **Tactical RMM Server** | Kiosk VLAN (VLAN 30) | **None Needed** | Kiosks maintain persistent outbound connections |

### Enroll Fedora Kiosks

Tactical RMM supports any `systemd`-based Linux distribution, including Fedora.
Each enrolled kiosk runs two lightweight background services: `tacticalagent.service`
(for monitoring, scripts, and inventory) and `meshagent.service` (for remote terminal, files, and screen access).

1. In the Tactical RMM web dashboard, create a **Client** (e.g., `Main Campus`) and a **Site** (e.g., `A001 Kiosks`).

2. Navigate to **Agents $\rightarrow$ Install Agent**, select Client, Site, **Workstation**, and **Linux** (`amd64`).

3. Download the generated `.sh` installer script (or use the 
community [LinuxRMM-Script](https://github.com/Brandon-Roff/LinuxRMM-Script)
if compiling from source without a code-signing sponsorship).

4. Copy the script to your pilot Fedora kiosk (via TTY3 or your provisioning workflow) and run it as root:

   ```bash
   chmod +x rmm-kiosk-install.sh
   sudo ./rmm-kiosk-install.sh

   ```
5. Verify both services are running cleanly:

   ```bash
   sudo systemctl status tacticalagent meshagent
   ```

Within 60 seconds, the Fedora kiosk will appear online in the Tactical RMM dashboard.

> **Official Agent Docs:** [https://docs.tacticalrmm.com/install_agent/](https://docs.tacticalrmm.com/install_agent/)

---

## Managing the Kiosk Fleet from the IT Room

Once the Fedora kiosks are enrolled, you can manage the entire fleet
from a single browser tab without ever leaving the IT room.

### Remote Administration Workflow

```mermaid
sequenceDiagram
    participant IT as IT Technician (Web UI)
    participant RMM as Tactical RMM (API + NATS)
    participant K as Fedora Kiosk (tacticalagent)

    IT->>RMM: Click "Run Script" (e.g., Update Homepage URL)
    RMM->>K: Push signed Bash script over NATS (HTTPS 443)
    K->>K: Execute script as root & reload Chromium
    K-->>RMM: Return stdout, stderr, and exit code
    RMM-->>IT: Display live output & green status badge
```

### Everyday Tasks You Can Automate

* **Fleet-Wide OS Updates:** Create a recurring **Automated Task** that runs `dnf upgrade -y`
at 3:00 AM every Sunday, followed by a clean reboot if a new kernel was installed.

* **Instant URL or Policy Changes:** Need to change the kiosk homepage across 40 machines?
Push a 5-line Bash script via Tactical RMM to update `/etc/chromium/policies/managed/kiosk-policy.json`
and run `pkill -TERM chromium-browser`. Every kiosk refreshes to the new URL in seconds.

* **Health Checks & Alerts:** Set up automated checks for disk usage, CPU temperature,
or `sddm.service` status. If a kiosk goes offline for more than 5 minutes, Tactical RMM
can automatically send an email, Slack, or Discord alert to the IT room.

* **Live Remote Terminal & File Browser:** Right-click any kiosk $\rightarrow$ **Remote Terminal**
to drop straight into a root shell, inspect `journalctl -u sddm -b`, or check SELinux denials
(`ausearch -m avc -ts recent`) without walking to the device.

* **Remote Screen Control (Wayland Note):** MeshCentral's "Take Control" feature works natively over X11,
while pure Wayland compositors like `gnome-kiosk` restrict background screen capture by design for security.
For Fedora `gnome-kiosk` machines, **Remote Terminal**, **File Browser**, and **Script Execution** work 100% natively out of the box.

---

## Security & SELinux Considerations

Because an RMM platform has root-level access to every enrolled device, securing the RMM server itself is critical:

1. **Enforce 2FA & Separate Accounts:** Do not share a single admin login.
Create individual accounts for each IT technician with role-based permissions.

2. **Restrict Dashboard Access:** Configure Nginx or the firewall so `rmm.yourdomain.com` (the admin UI) is
only reachable from the IT Admin VLAN or VPN, while `api.` and `mesh.` remain reachable by the Kiosk VLAN.

3. **SELinux Compatibility:** Because `tacticalagent` and `meshagent` run as `systemd` system services under
`root`, they operate outside the confined `user_u` SELinux user domain assigned to the `kiosk` account.
The kiosk user remains strictly locked down while IT retains full remote management capabilities.

---

## Official Documentation & Useful Links

* **Tactical RMM Main Documentation:** [https://docs.tacticalrmm.com/](https://docs.tacticalrmm.com/)

* **How It All Works (Architecture):** [https://docs.tacticalrmm.com/howitallworks/](https://docs.tacticalrmm.com/howitallworks/)

* **Server Installation Guide:** [https://docs.tacticalrmm.com/install_server/](https://docs.tacticalrmm.com/install_server/)

* **Agent Installation Guide (Linux/Windows/macOS):** [https://docs.tacticalrmm.com/install_agent/](https://docs.tacticalrmm.com/install_agent/)

* **Official GitHub Repository:** [https://github.com/amidaware/tacticalrmm](https://github.com/amidaware/tacticalrmm)

* **Community Scripts Library:** [https://github.com/amidaware/community-scripts](https://github.com/amidaware/community-scripts)

* **Tactical RMM Live Demo:** Accessible directly from the [Official Documentation homepage](https://docs.tacticalrmm.com/) to preview the graphical dashboard before installing.

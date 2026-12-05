# Fedore Kiosk Mode Based On SELinux: Fleet Networking & Remote Management Report

Building one hardened Fedora kiosk is a solid engineering milestone.
Managing ten, fifty, or two hundred of them across a building keeping Fedora patched,
updating Chromium URLs, auditing SELinux, and rebooting frozen displays without walking
to every machine requires a clean, repeatable fleet management architecture.

Rather than installing heavy third-party RMM (initially I had tactical RMM in my mind ; after
more research I've realized the agents are not open-source and it's just the panel; that's
when I switched to the industry standard Ansible) agents that can break after Fedora kernel updates
or require paid Linux licensing, I use the **enterprise Linux standard**:
**Ansible** for agentless automation, paired with **Semaphore UI** as a lightweight, 100% free,
open-source graphical web panel in your IT room.

---

## Network Topology & Segmentation

Public-facing kiosks should never share a flat network with IT workstations or internal servers.
I isolate the kiosks onto their own VLAN and enforce strict firewall boundaries.

Unlike pull-based RMM agents, **Ansible is agentless and push-based over SSH (`TCP 22`)**.
The management server in the IT room initiates encrypted SSH connections *out* to the kiosks.
The kiosks themselves cannot initiate connections back into the IT room or talk to each other.

### Fleet Network Architecture Graph

```mermaid
flowchart TB
    subgraph ITROOM["IT Admin Workstations (VLAN 10)"]
        ADMIN["IT Technician Browser<br/>Semaphore UI Web Panel + 2FA"]
    end

    subgraph MGMT["IT Room / Management Server VLAN (VLAN 20)"]
        SEM["Ansible + Semaphore UI Server<br/>Web UI (HTTPS 443)<br/>Ansible Engine (SSH Client)"]
    end

    subgraph FW["Core Firewall / Router"]
        RULES["Firewall Policy:<br/>Allow VLAN 20 -> VLAN 30 TCP 22 (SSH) ONLY<br/>Block VLAN 30 -> VLAN 10 & VLAN 20<br/>Block Kiosk-to-Kiosk Traffic (Client Isolation)"]
    end

    subgraph PUBLIC["Public / Floor Network (VLAN 30 - Kiosks)"]
        K1["Fedora Kiosk #1<br/>sshd (key-only) + xguest_u"]
        K2["Fedora Kiosk #2<br/>sshd (key-only) + xguest_u"]
        K3["Fedora Kiosk #N<br/>sshd (key-only) + xguest_u"]
    end

    ADMIN -->|"HTTPS (443) Web Dashboard"| SEM
    SEM -->|"SSH (TCP 22) Push Playbooks"| FW
    FW -->|"Allowed from Management IP Only"| K1
    FW -->|"Allowed from Management IP Only"| K2
    FW -->|"Allowed from Management IP Only"| K3
```

---

## How Ansible + Semaphore UI Works

This stack splits responsibilities cleanly into 2 open-source tools:

1. **Ansible (The Engine):** Runs on the IT room server and connects to every Fedora kiosk over
standard OpenSSH using an SSH key pair. You write human-readable YAML files called **playbooks**
(for example, "update Chromium homepage" or "run `dnf upgrade`"). Because Ansible is **idempotent**,
running the same playbook twice safely leaves every kiosk in the exact desired state without
duplicating configs.

2. **Semaphore UI (The Graphical Panel):** Sits on top of Ansible as a fast, modern web dashboard.
Instead of typing terminal commands, IT technicians log into Semaphore UI in their browser to:
    - Run one-click playbooks against one kiosk or the entire fleet.
    - Schedule automatic overnight patching and reboots.
    - Store SSH keys and `sudo` secrets safely in an encrypted vault.
    - View live console output and full audit logs of who changed what and when.

### Internal Data Flow Graph

```mermaid
flowchart LR
    ADMIN["IT Room Browser"] -->|"HTTPS 443"| PROXY["Nginx / Caddy Reverse Proxy"]
    PROXY --> SEM["Semaphore UI Web Server"]

    subgraph SERVER["IT Management Server (VLAN 20)"]
        SEM <--> DB[("PostgreSQL / BoltDB<br/>Logs, Schedules & Encrypted Keys")]
        SEM -->|"Pulls Playbooks"| GIT["Git Repository<br/>(Playbooks & Inventories)"]
        SEM -->|"Executes"| ANS["Ansible CLI Engine"]
    end

    ANS -->|"Encrypted SSH (TCP 22)<br/>Key-Based Auth"| KIOSK["Fedora Kiosk Fleet<br/>(ansible-mgmt user -> sudo)"]
```

---

## Step-by-Step Deployment

### Prepare the IT Room Management Server & DNS

Semaphore UI and Ansible are remarkably lightweight compared to traditional RMM servers.

- **Recommended Hardware:** 2 vCPUs, 2-4 GB RAM, 20+ GB SSD storage (easily manages hundreds of Fedora kiosks
and it can be scaled easily).

- **Static IP:** Assign a fixed IP on your Management VLAN (for example, `10.20.0.10`).

- **Internal DNS Record:** Create a clean internal record pointing to the server:
    - `ansible.yourdomain.local` -> `10.20.0.10`

### Install Ansible & Semaphore UI

Deploy Semaphore UI via Docker Compose or as a native Linux package on Fedora/Ubuntu/Debian.

1. Follow the official installation guide:
    - **Semaphore UI Installation Docs:** <https://docs.semaphoreui.com/administration-guide/installation/>
    - **Ansible Installation Docs:** <https://docs.ansible.com/ansible/latest/installation_guide/index.html>

2. Place Semaphore UI behind a reverse proxy (Nginx or Caddy)
with HTTPS enabled so logins and credentials stay encrypted.

3. Log in at `https://ansible.yourdomain.local`, create individual technician accounts,
and enable **Two-Factor Authentication (2FA)**.

### Configure Firewall Rules (Port Matrix)

Because Ansible pushes changes from one known server IP,
the firewall rules are tight and easy to audit:

| Source | Destination | Port / Protocol | Purpose |
| :--- | :--- | :--- | :--- |
| **IT Admin VLAN (VLAN 10)** | Management Server (`10.20.0.10`) | `TCP 443` | Access Semaphore UI web dashboard |
| **Management Server (`10.20.0.10`)** | Kiosk VLAN (VLAN 30) | `TCP 22` | Ansible SSH management & playbook execution |
| **Kiosk VLAN (VLAN 30)** | Internal DNS / NTP | `UDP 53`, `UDP 123` | Domain resolution and clock sync |
| **Kiosk VLAN (VLAN 30)** | Web Portal / Internet | `TCP 443` | Kiosk browser web traffic only |
| **Kiosk VLAN (VLAN 30)** | VLAN 10 & VLAN 20 | **DENY ALL** | Prevents kiosks from reaching IT room or management server |

### Prepare Fedora Kiosks for Ansible

Keep the `kiosk` account strictly locked down and confined to `xguest_u`.
Create a **separate, dedicated management account** (for example, `ansible-mgmt`)
on each Fedora kiosk exclusively for Ansible:

1. **Create the management user and grant passwordless `sudo`:**

   ```bash
   sudo useradd -m -s /bin/bash ansible-mgmt
   sudo passwd -l ansible-mgmt
   echo "ansible-mgmt ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/ansible-mgmt
   sudo chmod 440 /etc/sudoers.d/ansible-mgmt
   ```

2. **Install the Semaphore UI SSH public key:**

   ```bash
   sudo mkdir -p /home/ansible-mgmt/.ssh
   sudo tee /home/ansible-mgmt/.ssh/authorized_keys > /dev/null << 'EOF'
   ssh-ed25519 AAAA...your-semaphore-public-key... semaphore-it-room
   EOF
   sudo chmod 700 /home/ansible-mgmt/.ssh
   sudo chmod 600 /home/ansible-mgmt/.ssh/authorized_keys
   sudo chown -R ansible-mgmt:ansible-mgmt /home/ansible-mgmt/.ssh
   sudo restorecon -Rv /home/ansible-mgmt/.ssh
   ```

3. **Harden OpenSSH on each kiosk (`/etc/ssh/sshd_config.d/99-kiosk-hardening.conf`):**

   ```ini
   PasswordAuthentication no
   PermitRootLogin no
   AllowUsers ansible-mgmt
   ```

   Enable and restart SSH, and restrict firewalld on the kiosk
   so **only** your management server IP can reach port 22:

   ```bash
   sudo systemctl enable --now sshd
   sudo firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="10.20.0.10/32" service name="ssh" accept'
   sudo firewall-cmd --permanent --remove-service=ssh
   sudo firewall-cmd --reload
   ```

### Connect Inventory & Playbooks in Semaphore UI

1. **Key Store:** Add your `ansible-mgmt` SSH private key to Semaphore UI's encrypted Key Store.

2. **Repository:** Point Semaphore UI to the Git repository (GitHub, GitLab, or a local Gitea instance)
   containing kiosk playbooks.

3. **Inventory:** Define your kiosk fleet (grouped by location, such as `[lobby_kiosks]` and `[library_kiosks]`):

   ```ini
   [lobby_kiosks]
   kiosk-01 ansible_host=10.30.0.11
   kiosk-02 ansible_host=10.30.0.12

   [lobby_kiosks:vars]
   ansible_user=ansible-mgmt
   ```

4. **Task Templates:** Create one-click templates in Semaphore UI for
   common playbooks (Patching, URL Update, Health Check, Reboot).

---

## Managing Your Kiosk Fleet from the IT Room

Once connected, your IT team manages the entire fleet from a single browser tab.

### Remote Administration Workflow

```mermaid
sequenceDiagram
    participant IT as IT Technician (Browser)
    participant SEM as Semaphore UI + Ansible
    participant K as Fedora Kiosk Fleet (sshd)

    IT->>SEM: Click "Run" on "Update Kiosk Homepage" Template
    SEM->>K: Connect over SSH (TCP 22) as ansible-mgmt
    K->>K: Update /etc/chromium/policies/managed/kiosk-policy.json
    K->>K: Send SIGTERM to Chromium (watchdog relaunches fresh)
    K-->>SEM: Return OK/Changed status per kiosk
    SEM-->>IT: Display live output, green summary & audit log
```

### Everyday Tasks that Can be Automated

- **Scheduled Overnight Patching:** Create a Semaphore UI schedule that runs
a `dnf upgrade -y` playbook every Sunday at 3:00 AM and automatically reboots
kiosks if a kernel update was installed.

- **Instant Homepage or Policy Updates:** Edit the URL variable in Semaphore UI
and click **Run**. Ansible updates `/etc/chromium/policies/managed/kiosk-policy.json`
across every kiosk and restarts Chromium cleanly in seconds.

- **Zero-Drift Configuration:** If a kiosk is ever re-imaged or replaced, run the
baseline kiosk playbook against the new IP and it will automatically apply SDDM,
Chromium policies, the watchdog script, and SELinux `xguest_u` confinement
identically to the rest of the fleet.

- **Fleet-Wide SELinux & Health Audits:** Run an ad-hoc playbook to collect `getenforce`,
disk usage, uptime, and recent `ausearch -m avc` denials across all machines in one report.

### Optional Graphical Troubleshooting Layer

Ansible + Semaphore UI handles 95% of day-to-day fleet management.
If IT room also wants live per-device graphical inspection:

- **Cockpit (Built into Fedora):** Enable `cockpit.socket` restricted to your Management
VLAN (`TCP 9090`). It uses zero idle RAM and provides a native Red Hat web interface
for systemd logs, SELinux troubleshooting, and a browser terminal.

- **MeshCentral (100% Free Open-Source):** If you need live remote screen viewing
or file transfers across a mixed fleet, self-host **MeshCentral** alongside
Semaphore UI strictly for remote desktop access.

---

## Security & SELinux Compatibility

- **Clean Separation of Privileges:** The `kiosk` user remains permanently mapped
to SELinux `xguest_u` with no `sudo`, no SSH access, and no USB mounting. Meanwhile,
`ansible-mgmt` logs in exclusively via SSH key from `10.20.0.10` to perform administrative tasks.

- **No Persistent Agent Attack Surface:** Because Ansible is agentless, there is no
third-party daemon running as `root` on your kiosks 24/7.

- **Full Audit Trail:** Every playbook run in Semaphore UI is logged with the technician's username,
timestamp, Git commit hash, and exact terminal output.

---

## Official Documentation & Useful Links

- **Semaphore UI Documentation:** <https://docs.semaphoreui.com/>
- **Semaphore UI GitHub Repository:** <https://github.com/semaphoreui/semaphore>
- **Ansible Official Documentation:** <https://docs.ansible.com/>
- **Fedora Cockpit Guide:** <https://docs.fedoraproject.org/en-US/quick-docs/getting-started-with-cockpit/>
- **MeshCentral (Optional Remote Desktop):** <https://meshcentral.com/>

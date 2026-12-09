#!/usr/bin/env bash

set -Eeuo pipefail
umask 022

# Defaults (aligned with setup.sh)

KIOSK_USER="kiosk"
ADOPT_EXISTING_USER="false"
HOMEPAGE_URL=""
LOCAL_HOMEPAGE_DIR=""
LOCAL_HOMEPAGE_PORT="8765"
LOCAL_HOMEPAGE_SERVICE="/etc/systemd/system/kiosk-local-homepage.service"
LOCAL_HOMEPAGE_HELPER="/usr/local/libexec/kiosk-local-homepage-server"
LOCAL_HOMEPAGE_PYTHON="/usr/local/libexec/kiosk-local-homepage-server.py"
IDLE_TIMEOUT_SEC="300"
RELOGIN="false"
OZONE_PLATFORM="x11"
KIOSK_MODE="false"
RESTRICT_URLS="false"
ALLOW_URLS=()
CONFIGURE_TMPFS_HOME="true"
TMPFS_HOME_SIZE="512M"
CONFIGURE_GRUB="true"
CONFIGURE_SELINUX="true"
SELINUX_MODE="enforcing"
MGMT_USER="ansible-mgmt"
MGMT_PUBKEY=""
MGMT_CIDR=""
EXTRA_SSH_USERS=()
LOG_FILE="/var/log/fedora-kiosk-repair.log"

REPAIR_PACKAGES="false"
DRY_RUN="false"

KIOSK_HOME=""
WRAPPER_BIN="/usr/local/bin/gnome-kiosk-script"
HOME_INIT_BIN="/usr/local/sbin/kiosk-home-init"
HOME_INIT_SERVICE="/etc/systemd/system/kiosk-home-init.service"
LEGACY_TMPFILES_CONF="/etc/tmpfiles.d/kiosk-home.conf"
SSH_DENY_DROPIN="/etc/ssh/sshd_config.d/01-kiosk-deny.conf"
SSH_HARDEN_DROPIN="/etc/ssh/sshd_config.d/02-kiosk-hardening.conf"
LEGACY_SSH_DENY_DROPIN="/etc/ssh/sshd_config.d/99-kiosk-deny.conf"
LEGACY_SSH_HARDEN_DROPIN="/etc/ssh/sshd_config.d/99-kiosk-hardening.conf"
FW_STATE_FILE="/var/lib/fedora-kiosk/mgmt-firewall.rule"
SELINUX_NEEDS_REBOOT="false"
LOG_READY="false"

# Logging & Error Handling

_log() {
  local level="$1"
  shift
  local msg="$*"
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  printf '[%s] %-5s %s\n' "$ts" "$level" "$msg" >&2
  if [[ "$LOG_READY" == "true" && "$DRY_RUN" != "true" ]]; then
    printf '[%s] %-5s %s\n' "$ts" "$level" "$msg" >>"$LOG_FILE"
  fi
}

log_info() { _log INFO "$@"; }
log_ok() { _log OK "$@"; }
log_warn() { _log WARN "$@"; }
log_err() { _log ERR "$@"; }

die() {
  log_err "$@"
  exit 1
}

on_err() {
  local rc="$1"
  local line="$2"
  local cmd="$3"
  log_err "Repair aborted (exit ${rc}) at line ${line}: ${cmd}"
  exit "$rc"
}

trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR

# Core Helpers

usage() {
  cat <<'EOF'
Usage: sudo ./repair.sh --url <URL> [OPTIONS]
       sudo ./repair.sh --local-homepage-dir <dir> [OPTIONS]

Intended to be run via sudo on provisioned Fedora kiosk machines to heal
broken configs, drifted files, stopped/failed services, tmpfs home mounts,
SELinux labels/logins/booleans, and SSH/firewall rules.

Homepage Options (provide --url, --local-homepage-dir, or both):
  --url <URL>                     Homepage/New Tab URL (http://, https://, or file://)
  --local-homepage-dir <dir>      Serve a static site over loopback HTTP (requires index.html/htm; use /opt, /srv, or /var/www)
  --local-homepage-port <port>    Loopback HTTP TCP port, 1024-65535 (default: 8765)

Kiosk Options:
  --user <name>                   Kiosk username (default: kiosk)
  --idle <seconds>                Idle timeout before session wipe (default: 300, min: 30)
  --ozone-platform <mode>         Chromium backend: wayland, x11, or auto (default: x11)
  --kiosk-mode                    Launch Chromium with --kiosk (chromeless fullscreen)
  --restrict-urls                 Block all URLs ("*") except homepage origin & --allow-url entries
  --allow-url <pattern>           Additional Chromium URLAllowlist pattern (repeatable; implies --restrict-urls)
  --relogin                       Enable SDDM Relogin=true (restarts the session on logout)
  --no-relogin                    Disable SDDM Relogin (Relogin=false; default)
  --tmpfs-size <size>             tmpfs size for kiosk $HOME (default: 512M)
  --skip-tmpfs-home               Keep kiosk $HOME on disk (removes prior tmpfs fstab entry)
  --selinux-mode <mode>           SELinux mode: enforcing or permissive (default: enforcing)
  --skip-selinux                  Skip SELinux confinement/port labels (may block local homepage access)
  --skip-grub                     Skip GRUB2 instant-boot changes

Remote Management Options (Ansible / Semaphore UI):
  --mgmt-user <name>              Ansible SSH management user (default: ansible-mgmt)
  --mgmt-pubkey <key|path>        SSH public key string or .pub file path (enables SSH setup)
  --mgmt-cidr <cidr>              Restrict SSH port 22 in firewalld to IPv4/IPv6 IP or CIDR
  --allow-ssh-user <name>         Additional SSH username to include in AllowUsers (repeatable)

Repair Options:
  --adopt-existing-user           Allow --user to be an existing account that has a password
  --reinstall-packages            Reinstall/verify required packages via dnf
  --dry-run                       Log intended actions without modifying system files or services
  --log-file <path>               Log file path (default: /var/log/fedora-kiosk-repair.log)
  -h, --help                      Show this help message
EOF
}

write_file_atomic() {
  local dest="$1"
  local mode="$2"
  local owner="$3"

  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[dry-run] Would write ${dest} (mode=${mode}, owner=${owner})"
    cat >/dev/null
    return 0
  fi

  local dir tmp
  dir="$(dirname "$dest")"
  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.tmp.XXXXXX")"

  if ! cat >"$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! chmod "$mode" "$tmp" || ! chown "$owner" "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! mv -f -- "$tmp" "$dest"; then
    rm -f -- "$tmp"
    return 1
  fi
}

run_cmd() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[dry-run] $*"
    return 0
  fi
  "$@"
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/}"
  s="${s//$'\n'/}"
  printf '%s' "$s"
}

set_kv_line() {
  local file="$1"
  local key="$2"
  local value="$3"
  local mode owner updated

  mode="$(stat -c '%a' "$file")"
  owner="$(stat -c '%u:%g' "$file")"
  updated="$(awk -v k="$key" -v v="$value" '
    BEGIN { replaced = 0 }
    index($0, k "=") == 1 {
      if (!replaced) {
        print k "=" v
        replaced = 1
      }
      next
    }
    { print }
    END {
      if (!replaced) {
        print k "=" v
      }
    }
  ' "$file")"

  write_file_atomic "$file" "$mode" "$owner" <<<"$updated"
}

backup_once() {
  local file="$1"
  local bak="${file}.kiosk-orig"

  if [[ "$DRY_RUN" == "true" ]]; then
    if [[ -f "$file" && ! -f "$bak" ]]; then
      log_info "[dry-run] Would back up ${file} -> ${bak}"
    fi
    return 0
  fi

  if [[ -f "$file" && ! -f "$bak" ]]; then
    cp -p -- "$file" "$bak"
    log_info "Backed up ${file} -> ${bak}"
  fi
}

upsert_fstab_entry() {
  local fstab_file="$1"
  local mountpoint="$2"
  local entry="$3"
  local updated

  updated="$(awk -v mp="$mountpoint" -v line="$entry" '
    BEGIN { replaced = 0 }
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
    $2 == mp {
      if (!replaced) {
        print line
        replaced = 1
      }
      next
    }
    { print }
    END {
      if (!replaced) {
        print line
      }
    }
  ' "$fstab_file")"

  write_file_atomic "$fstab_file" 0644 root:root <<<"$updated"
}

remove_fstab_tmpfs_entry() {
  local fstab_file="$1"
  local mountpoint="$2"
  local updated

  updated="$(awk -v mp="$mountpoint" '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
    $2 == mp && $3 == "tmpfs" { next }
    { print }
  ' "$fstab_file")"

  write_file_atomic "$fstab_file" 0644 root:root <<<"$updated"
}

validate_cidr() {
  local cidr="$1"
  local addr prefix o1 o2 o3 o4

  if [[ "$cidr" == */* ]]; then
    addr="${cidr%/*}"
    prefix="${cidr#*/}"
    [[ -n "$addr" && -n "$prefix" && "$cidr" == "${addr}/${prefix}" ]] || return 1
    [[ "$prefix" =~ ^[0-9]{1,3}$ ]] || return 1
  else
    addr="$cidr"
    prefix=""
  fi

  if [[ "$addr" == *:* ]]; then
    [[ "$addr" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$addr" != *:::* ]] || return 1
    local without_double="${addr/::/}"
    [[ "$without_double" != *::* ]] || return 1
    [[ ! "$addr" =~ ^:[^:] && ! "$addr" =~ [^:]:$ ]] || return 1

    local IFS=':'
    local -a groups=()
    read -ra groups <<<"$addr"
    local g count=0
    for g in "${groups[@]}"; do
      if [[ -n "$g" ]]; then
        [[ ${#g} -le 4 ]] || return 1
        count=$((count + 1))
      fi
    done
    if [[ "$addr" == *::* ]]; then
      [[ $count -lt 8 ]] || return 1
    else
      [[ $count -eq 8 ]] || return 1
    fi

    if [[ -n "$prefix" ]]; then
      ((10#$prefix >= 0 && 10#$prefix <= 128)) || return 1
    fi
    return 0
  fi

  [[ "$addr" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  o1="${BASH_REMATCH[1]}"
  o2="${BASH_REMATCH[2]}"
  o3="${BASH_REMATCH[3]}"
  o4="${BASH_REMATCH[4]}"
  ((10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255)) || return 1

  if [[ -n "$prefix" ]]; then
    ((10#$prefix >= 0 && 10#$prefix <= 32)) || return 1
  fi
  return 0
}

validate_regular_login_account() {
  local username="$1" role="$2" entry uid shell uid_min
  if ! entry="$(getent passwd "$username")"; then
    return 0
  fi

  uid="$(cut -d: -f3 <<<"$entry")"
  shell="$(cut -d: -f7 <<<"$entry")"
  [[ "$uid" =~ ^[0-9]+$ ]] || die "Unable to determine UID for ${role} account '${username}'."
  while [[ ${#uid} -gt 1 && "$uid" == 0* ]]; do uid="${uid:1}"; done
  [[ "$uid" != "0" ]] || die "${role} account '${username}' resolves to UID 0; privileged accounts cannot be used."

  uid_min="$(awk '$1 == "UID_MIN" && $2 ~ /^[0-9]+$/ { print $2; exit }' /etc/login.defs 2>/dev/null || true)"
  uid_min="${uid_min:-1000}"
  while [[ ${#uid_min} -gt 1 && "$uid_min" == 0* ]]; do uid_min="${uid_min:1}"; done
  ((10#$uid >= 10#$uid_min)) ||
    die "${role} account '${username}' is a system account (UID ${uid}); use a regular login account."

  case "$shell" in
    */nologin|*/false)
      die "${role} account '${username}' has a non-login shell (${shell})."
      ;;
  esac
}

account_has_password() {
  local status
  status="$(passwd -S "$1" 2>/dev/null | awk '{ print $2; exit }')"
  [[ "$status" == "PS" ]]
}

extract_url_origin() {
  local url="$1"
  if [[ "$url" =~ ^(https?://[^/?#]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf '%s' "$url"
  fi
}

# Argument Parsing & Preflight

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --url)
      [[ $# -ge 2 ]] || die "--url requires a value"
      HOMEPAGE_URL="$2"
      shift 2
      ;;
    --local-homepage-dir)
      [[ $# -ge 2 ]] || die "--local-homepage-dir requires a value"
      LOCAL_HOMEPAGE_DIR="$2"
      shift 2
      ;;
    --local-homepage-port)
      [[ $# -ge 2 ]] || die "--local-homepage-port requires a value"
      LOCAL_HOMEPAGE_PORT="$2"
      shift 2
      ;;
    --user)
      [[ $# -ge 2 ]] || die "--user requires a value"
      KIOSK_USER="$2"
      shift 2
      ;;
    --idle)
      [[ $# -ge 2 ]] || die "--idle requires a value"
      IDLE_TIMEOUT_SEC="$2"
      shift 2
      ;;
    --ozone-platform)
      [[ $# -ge 2 ]] || die "--ozone-platform requires a value"
      OZONE_PLATFORM="$2"
      shift 2
      ;;
    --kiosk-mode)
      KIOSK_MODE="true"
      shift
      ;;
    --restrict-urls)
      RESTRICT_URLS="true"
      shift
      ;;
    --allow-url)
      [[ $# -ge 2 ]] || die "--allow-url requires a value"
      RESTRICT_URLS="true"
      ALLOW_URLS+=("$2")
      shift 2
      ;;
    --relogin)
      RELOGIN="true"
      shift
      ;;
    --no-relogin)
      RELOGIN="false"
      shift
      ;;
    --tmpfs-size)
      [[ $# -ge 2 ]] || die "--tmpfs-size requires a value"
      TMPFS_HOME_SIZE="$2"
      shift 2
      ;;
    --skip-tmpfs-home)
      CONFIGURE_TMPFS_HOME="false"
      shift
      ;;
    --selinux-mode)
      [[ $# -ge 2 ]] || die "--selinux-mode requires a value"
      SELINUX_MODE="$2"
      shift 2
      ;;
    --skip-selinux)
      CONFIGURE_SELINUX="false"
      shift
      ;;
    --skip-grub)
      CONFIGURE_GRUB="false"
      shift
      ;;
    --mgmt-user)
      [[ $# -ge 2 ]] || die "--mgmt-user requires a value"
      MGMT_USER="$2"
      shift 2
      ;;
    --mgmt-pubkey)
      [[ $# -ge 2 ]] || die "--mgmt-pubkey requires a value"
      MGMT_PUBKEY="$2"
      shift 2
      ;;
    --mgmt-cidr)
      [[ $# -ge 2 ]] || die "--mgmt-cidr requires a value"
      MGMT_CIDR="$2"
      shift 2
      ;;
    --allow-ssh-user)
      [[ $# -ge 2 ]] || die "--allow-ssh-user requires a value"
      EXTRA_SSH_USERS+=("$2")
      shift 2
      ;;
    --adopt-existing-user)
      ADOPT_EXISTING_USER="true"
      shift
      ;;
    --reinstall-packages)
      REPAIR_PACKAGES="true"
      shift
      ;;
    --dry-run)
      DRY_RUN="true"
      shift
      ;;
    --log-file)
      [[ $# -ge 2 ]] || die "--log-file requires a value"
      LOG_FILE="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      log_err "Unknown option: $1"
      usage >&2
      exit 2
      ;;
    esac
  done
}

preflight() {
  [[ $EUID -eq 0 ]] || die "Must be run via sudo or as root."

  if [[ "$DRY_RUN" != "true" ]]; then
    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE"
    chmod 0640 "$LOG_FILE"
    LOG_READY="true"
  fi

  if [[ -n "$LOCAL_HOMEPAGE_DIR" ]]; then
    [[ "$LOCAL_HOMEPAGE_PORT" =~ ^[0-9]{1,5}$ ]] ||
      die "Invalid --local-homepage-port '${LOCAL_HOMEPAGE_PORT}' (expected decimal integer 1024-65535)."
    LOCAL_HOMEPAGE_PORT=$((10#${LOCAL_HOMEPAGE_PORT}))
    ((LOCAL_HOMEPAGE_PORT >= 1024 && LOCAL_HOMEPAGE_PORT <= 65535)) ||
      die "Invalid --local-homepage-port '${LOCAL_HOMEPAGE_PORT}' (expected decimal integer 1024-65535)."

    [[ "$LOCAL_HOMEPAGE_DIR" != *[[:cntrl:]]* ]] ||
      die "Local homepage directory must not contain control characters."
    [[ -d "$LOCAL_HOMEPAGE_DIR" ]] ||
      die "Local homepage directory does not exist: ${LOCAL_HOMEPAGE_DIR}"
    LOCAL_HOMEPAGE_DIR="$(realpath -e -- "$LOCAL_HOMEPAGE_DIR")"
    [[ "$LOCAL_HOMEPAGE_DIR" != "/" ]] ||
      die "Refusing to serve the filesystem root as a local homepage directory."
    case "${LOCAL_HOMEPAGE_DIR}/" in
    /etc/* | /proc/* | /sys/* | /dev/* | /root/* | /home/* | /run/* | /tmp/* | /var/tmp/* | /var/home/*)
      die "Refusing to serve a private/system/temporary directory (${LOCAL_HOMEPAGE_DIR}); use a persistent site directory such as /opt/kiosk-site, /srv/kiosk-site, or /var/www/kiosk-site."
      ;;
    esac
    [[ -f "${LOCAL_HOMEPAGE_DIR}/index.html" || -f "${LOCAL_HOMEPAGE_DIR}/index.htm" ]] ||
      die "Local homepage directory must contain index.html or index.htm: ${LOCAL_HOMEPAGE_DIR}"
    local index_file resolved_index
    for index_file in "${LOCAL_HOMEPAGE_DIR}/index.html" "${LOCAL_HOMEPAGE_DIR}/index.htm"; do
      [[ -f "$index_file" ]] || continue
      resolved_index="$(realpath -e -- "$index_file")"
      case "${resolved_index}/" in
      "${LOCAL_HOMEPAGE_DIR}/"*) ;;
      *) die "Homepage index '${index_file}' resolves outside the site root (${resolved_index}); replace that symlink with a file inside the site directory." ;;
      esac
    done

    if [[ -z "$HOMEPAGE_URL" ]]; then
      HOMEPAGE_URL="http://127.0.0.1:${LOCAL_HOMEPAGE_PORT}/"
    fi
  fi

  if [[ -z "$HOMEPAGE_URL" ]]; then
    usage >&2
    die "Missing required --url or --local-homepage-dir argument."
  fi

  [[ "$HOMEPAGE_URL" != *[[:cntrl:]]* ]] ||
    die "Homepage URL must not contain control characters."
  [[ "$HOMEPAGE_URL" =~ ^(https?|file):// ]] ||
    die "URL must start with http://, https://, or file:// (got: ${HOMEPAGE_URL})"

  local allow_pattern
  for allow_pattern in "${ALLOW_URLS[@]}"; do
    [[ -n "$allow_pattern" && "$allow_pattern" != *[[:cntrl:]]* ]] ||
      die "--allow-url patterns must be non-empty and must not contain control characters."
  done

  [[ "$KIOSK_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
    die "Invalid --user name: ${KIOSK_USER}"

  [[ "$MGMT_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
    die "Invalid --mgmt-user name: ${MGMT_USER}"

  validate_regular_login_account "$KIOSK_USER" "Kiosk"
  [[ -z "${SUDO_USER:-}" || "$KIOSK_USER" != "$SUDO_USER" ]] ||
    die "--user cannot be the invoking sudo user ('${SUDO_USER}'); its password would be removed."
  if [[ "$ADOPT_EXISTING_USER" != "true" ]] && account_has_password "$KIOSK_USER"; then
    die "Account '${KIOSK_USER}' has a password. Repair would delete it and remove the account from wheel. Pass --adopt-existing-user only for an account dedicated to the kiosk."
  fi

  [[ "$KIOSK_USER" != "$MGMT_USER" ]] ||
    die "--user and --mgmt-user must be distinct accounts."

  [[ "$IDLE_TIMEOUT_SEC" =~ ^[0-9]+$ && "$IDLE_TIMEOUT_SEC" -ge 30 ]] ||
    die "--idle must be an integer >= 30 (got: ${IDLE_TIMEOUT_SEC})"

  case "$OZONE_PLATFORM" in
  wayland | x11 | auto) ;;
  *) die "Invalid --ozone-platform '${OZONE_PLATFORM}' (expected: wayland, x11, or auto)." ;;
  esac

  case "$SELINUX_MODE" in
  enforcing | permissive) ;;
  *) die "Invalid --selinux-mode '${SELINUX_MODE}' (expected: enforcing or permissive)." ;;
  esac

  [[ "$TMPFS_HOME_SIZE" =~ ^[1-9][0-9]*[KkMmGg%]?$ ]] ||
    die "Invalid --tmpfs-size value: ${TMPFS_HOME_SIZE} (expected e.g. 512M, 1G, 25%)"

  if [[ -n "$MGMT_CIDR" && -z "$MGMT_PUBKEY" ]]; then
    die "--mgmt-cidr requires --mgmt-pubkey so SSH management is explicitly configured."
  fi

  if [[ ${#EXTRA_SSH_USERS[@]} -gt 0 && -z "$MGMT_PUBKEY" ]]; then
    die "--allow-ssh-user requires --mgmt-pubkey so SSH management is explicitly configured."
  fi

  if [[ -n "$MGMT_PUBKEY" && -n "${SUDO_USER:-}" && "$MGMT_USER" == "$SUDO_USER" ]]; then
    die "--mgmt-user cannot be the invoking sudo user ('${SUDO_USER}')."
  fi

  local extra_u
  for extra_u in "${EXTRA_SSH_USERS[@]}"; do
    [[ "$extra_u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
      die "Invalid --allow-ssh-user name: ${extra_u}"
    [[ "$extra_u" != "$KIOSK_USER" ]] ||
      die "--allow-ssh-user cannot include the passwordless kiosk user '${KIOSK_USER}'."
  done

  if [[ -n "$MGMT_CIDR" ]]; then
    validate_cidr "$MGMT_CIDR" ||
      die "Invalid --mgmt-cidr value: ${MGMT_CIDR}"
  fi

  if [[ -n "$LOCAL_HOMEPAGE_DIR" && "$CONFIGURE_SELINUX" != "true" ]]; then
    log_warn "SELinux configuration is skipped; under enforcing xguest confinement, Chromium may be unable to connect to local homepage TCP port ${LOCAL_HOMEPAGE_PORT}."
  fi

  if [[ -n "$MGMT_PUBKEY" ]]; then
    if [[ -f "$MGMT_PUBKEY" ]]; then
      # Strip CR from CRLF files, but keep internal newlines so multi-key files
      # are rejected instead of silently being concatenated into one line.
      MGMT_PUBKEY="$(tr -d '\r' <"$MGMT_PUBKEY")"
    fi
    [[ "$MGMT_PUBKEY" != *[[:cntrl:]]* ]] ||
      die "SSH public key must be exactly one line and must not contain control characters."
    [[ "$MGMT_PUBKEY" =~ ^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]]+[^[:cntrl:]]*)?$ ]] ||
      die "Invalid SSH public key supplied to --mgmt-pubkey."
  fi

  log_info "Repair target: user=${KIOSK_USER} url=${HOMEPAGE_URL} dry_run=${DRY_RUN}"
}

# Repair Steps

repair_packages() {
  local pkgs=(
    chromium
    gnome-kiosk
    gnome-kiosk-script-session
    sddm
    dejavu-sans-fonts
    mesa-dri-drivers
    glib2
    procps-ng
    util-linux
    jq
    policycoreutils
    policycoreutils-python-utils
    selinux-policy-targeted
  )

  if [[ "$OZONE_PLATFORM" == "x11" || "$OZONE_PLATFORM" == "auto" ]]; then
    pkgs+=(xorg-x11-server-Xwayland)
  fi
  if [[ -n "$LOCAL_HOMEPAGE_DIR" ]]; then
    pkgs+=(python3)
  fi
  if [[ -n "$MGMT_PUBKEY" ]]; then
    pkgs+=(openssh-server sudo python3)
    [[ -n "$MGMT_CIDR" ]] && pkgs+=(firewalld)
  fi

  local missing=() p
  for p in "${pkgs[@]}"; do
    if ! rpm -q "$p" &>/dev/null; then
      missing+=("$p")
    fi
  done

  if [[ "$REPAIR_PACKAGES" == "true" ]]; then
    log_info "Reinstalling required packages..."
    if [[ "$DRY_RUN" == "true" ]]; then
      log_info "[dry-run] dnf install -y --setopt=install_weak_deps=False ${pkgs[*]}"
    else
      dnf install -y --setopt=install_weak_deps=False "${pkgs[@]}" >>"$LOG_FILE" 2>&1
    fi
  elif [[ ${#missing[@]} -gt 0 ]]; then
    log_warn "Missing packages detected (${missing[*]}). Installing..."
    if [[ "$DRY_RUN" == "true" ]]; then
      log_info "[dry-run] dnf install -y --setopt=install_weak_deps=False ${missing[*]}"
    else
      dnf install -y --setopt=install_weak_deps=False "${missing[@]}" >>"$LOG_FILE" 2>&1
    fi
  else
    log_ok "All required RPM packages are present."
  fi
}

repair_kiosk_user() {
  log_info "Repairing kiosk account '${KIOSK_USER}'..."

  if ! id "$KIOSK_USER" &>/dev/null; then
    run_cmd useradd -m -s /bin/bash "$KIOSK_USER"
  fi

  if [[ "$DRY_RUN" != "true" ]]; then
    passwd -d "$KIOSK_USER" >>"$LOG_FILE" 2>&1
    gpasswd -d "$KIOSK_USER" wheel &>/dev/null || true
    if command -v authselect &>/dev/null; then
      authselect enable-feature without-nullok >>"$LOG_FILE" 2>&1 || true
    fi
    KIOSK_HOME="$(getent passwd "$KIOSK_USER" | cut -d: -f6)"
  else
    log_info "[dry-run] Would ensure passwordless NP account, remove wheel, enable without-nullok"
    KIOSK_HOME="/home/${KIOSK_USER}"
  fi

  [[ -n "$KIOSK_HOME" && "$KIOSK_HOME" != "/" && "$KIOSK_HOME" != "/home" ]] ||
    die "Refusing unsafe kiosk home directory: ${KIOSK_HOME}"

  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[dry-run] Kiosk account '${KIOSK_USER}' would be repaired (${KIOSK_HOME})."
  else
    log_ok "Kiosk user '${KIOSK_USER}' repaired (${KIOSK_HOME})."
  fi
}

repair_tmpfs_home() {
  local current_fstype current_target

  if [[ -n "$LOCAL_HOMEPAGE_DIR" ]]; then
    local home_real
    home_real="$(realpath -m -- "$KIOSK_HOME")"
    case "${LOCAL_HOMEPAGE_DIR}/" in
    "${home_real}/"*)
      die "Local homepage directory '${LOCAL_HOMEPAGE_DIR}' is inside kiosk home '${home_real}'. Store the site outside the kiosk home (for example under /opt or /srv) so it is not hidden by tmpfs or private-home isolation."
      ;;
    esac
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    if [[ "$CONFIGURE_TMPFS_HOME" == "true" ]]; then
      log_info "[dry-run] Would ensure ${KIOSK_HOME} is a ${TMPFS_HOME_SIZE} tmpfs mount owned by ${KIOSK_USER}."
    else
      log_info "[dry-run] Would remove any tmpfs fstab entry for ${KIOSK_HOME} and unmount it if currently mounted."
    fi
    return 0
  fi

  current_fstype="$(findmnt -n -o FSTYPE --target "$KIOSK_HOME" 2>/dev/null || true)"
  current_target="$(findmnt -n -o TARGET --target "$KIOSK_HOME" 2>/dev/null || true)"

  if [[ "$CONFIGURE_TMPFS_HOME" != "true" ]]; then
    log_info "Ensuring ${KIOSK_HOME} stays on disk (--skip-tmpfs-home)..."
    if awk -v mp="$KIOSK_HOME" '!/^[[:space:]]*#/ && $2 == mp && $3 == "tmpfs" {found=1} END {exit !found}' /etc/fstab; then
      backup_once /etc/fstab
      remove_fstab_tmpfs_entry /etc/fstab "$KIOSK_HOME"
      run_cmd systemctl daemon-reload
    fi
    if [[ "$current_fstype" == "tmpfs" && "$current_target" == "$KIOSK_HOME" ]]; then
      run_cmd umount "$KIOSK_HOME" || log_warn "Could not unmount busy tmpfs on ${KIOSK_HOME}; reboot to switch back."
    fi
    return 0
  fi

  local uid gid fstab_entry mount_opts
  uid="$(id -u "$KIOSK_USER")"
  gid="$(id -g "$KIOSK_USER")"

  fstab_entry="tmpfs ${KIOSK_HOME} tmpfs defaults,nosuid,nodev,size=${TMPFS_HOME_SIZE},uid=${uid},gid=${gid},mode=0700 0 0"
  mount_opts="nosuid,nodev,size=${TMPFS_HOME_SIZE},uid=${uid},gid=${gid},mode=0700"

  backup_once /etc/fstab
  upsert_fstab_entry /etc/fstab "$KIOSK_HOME" "$fstab_entry"
  run_cmd systemctl daemon-reload

  if [[ "$current_fstype" == "tmpfs" && "$current_target" == "$KIOSK_HOME" ]]; then
    run_cmd mount -o "remount,${mount_opts}" "$KIOSK_HOME"
  else
    run_cmd mount "$KIOSK_HOME"
  fi
  log_ok "tmpfs home verified/repaired on ${KIOSK_HOME}."
}

repair_local_homepage() {
  if [[ -z "$LOCAL_HOMEPAGE_DIR" ]]; then
    return 0
  fi
  if [[ "$CONFIGURE_SELINUX" == "true" && "$SELINUX_NEEDS_REBOOT" == "true" ]]; then
    if [[ "$DRY_RUN" == "true" ]]; then
      log_info "[dry-run] Would stop and disable any existing kiosk-local-homepage.service until SELinux is enabled."
    elif systemctl cat kiosk-local-homepage.service >/dev/null 2>&1; then
      if systemctl is-active --quiet kiosk-local-homepage.service; then
        systemctl stop kiosk-local-homepage.service >>"$LOG_FILE" 2>&1 ||
          die "Could not stop kiosk-local-homepage.service while SELinux is disabled."
      fi
      if systemctl is-enabled --quiet kiosk-local-homepage.service; then
        systemctl disable kiosk-local-homepage.service >>"$LOG_FILE" 2>&1 ||
          die "Could not disable kiosk-local-homepage.service before SELinux is re-enabled."
      fi
    fi
    log_warn "Deferring local homepage server deployment until SELinux is enabled; reboot and rerun repair.sh to label TCP port ${LOCAL_HOMEPAGE_PORT} and start the service."
    return 0
  fi

  log_info "Repairing local loopback HTTP server (${LOCAL_HOMEPAGE_DIR} -> 127.0.0.1:${LOCAL_HOMEPAGE_PORT})..."

  local kiosk_group dir_shell
  if id "$KIOSK_USER" &>/dev/null; then
    kiosk_group="$(id -gn "$KIOSK_USER")"
  elif [[ "$DRY_RUN" == "true" ]]; then
    kiosk_group="$KIOSK_USER"
  else
    die "Kiosk user '${KIOSK_USER}' does not exist; cannot run local homepage server."
  fi

  if [[ "$DRY_RUN" != "true" ]]; then
    if ! runuser -u "$KIOSK_USER" -- test -r "$LOCAL_HOMEPAGE_DIR" ||
      ! runuser -u "$KIOSK_USER" -- test -x "$LOCAL_HOMEPAGE_DIR"; then
      die "Kiosk user '${KIOSK_USER}' cannot read/traverse ${LOCAL_HOMEPAGE_DIR}; fix directory permissions first."
    fi
    if [[ -f "${LOCAL_HOMEPAGE_DIR}/index.html" ]] &&
      ! runuser -u "$KIOSK_USER" -- test -r "${LOCAL_HOMEPAGE_DIR}/index.html"; then
      die "Kiosk user '${KIOSK_USER}' cannot read ${LOCAL_HOMEPAGE_DIR}/index.html."
    fi
    if [[ -f "${LOCAL_HOMEPAGE_DIR}/index.htm" ]] &&
      ! runuser -u "$KIOSK_USER" -- test -r "${LOCAL_HOMEPAGE_DIR}/index.htm"; then
      die "Kiosk user '${KIOSK_USER}' cannot read ${LOCAL_HOMEPAGE_DIR}/index.htm."
    fi
  fi

  write_file_atomic "$LOCAL_HOMEPAGE_PYTHON" 0644 root:root <<'PYEOF'
#!/usr/bin/env python3
import http.server
import os
import sys
from urllib.parse import unquote, urlsplit

if len(sys.argv) != 3:
    raise SystemExit("usage: kiosk-local-homepage-server.py PORT DIRECTORY")

port = int(sys.argv[1], 10)
root = os.path.realpath(sys.argv[2])
if not os.path.isdir(root):
    raise SystemExit(f"homepage directory does not exist: {root}")


class KioskStaticHandler(http.server.SimpleHTTPRequestHandler):
    def list_directory(self, path):
        self.send_error(403, "Directory listing is disabled")
        return None

    def translate_path(self, path):
        decoded_path = unquote(urlsplit(path).path)
        if "\x00" in decoded_path:
            return os.path.join(root, ".kiosk-path-outside-root")

        parts = []
        for part in decoded_path.split("/"):
            if part in ("", "."):
                continue
            if part == ".." or part.startswith("."):
                # Do not expose .git, .env, editor metadata, or other dotfiles.
                return os.path.join(root, ".kiosk-path-outside-root")
            parts.append(part)

        candidate = os.path.realpath(os.path.join(root, *parts))
        try:
            inside_root = os.path.commonpath((root, candidate)) == root
        except ValueError:
            inside_root = False
        if not inside_root:
            return os.path.join(root, ".kiosk-path-outside-root")

        # SimpleHTTPRequestHandler normally appends index.html/index.htm after
        # translate_path() returns. Resolve those files here too, so an index
        # symlink cannot escape the document root.
        if os.path.isdir(candidate):
            for index_name in ("index.html", "index.htm"):
                index_path = os.path.realpath(os.path.join(candidate, index_name))
                try:
                    index_inside_root = os.path.commonpath((root, index_path)) == root
                except ValueError:
                    index_inside_root = False
                if os.path.isfile(index_path):
                    if not index_inside_root:
                        return os.path.join(root, ".kiosk-path-outside-root")
                    return index_path
        return candidate


server = http.server.ThreadingHTTPServer(("127.0.0.1", port), KioskStaticHandler)
server.daemon_threads = True
server.serve_forever()
PYEOF

  printf -v dir_shell '%q' "$LOCAL_HOMEPAGE_DIR"
  write_file_atomic "$LOCAL_HOMEPAGE_HELPER" 0755 root:root <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
exec /usr/bin/python3 "${LOCAL_HOMEPAGE_PYTHON}" ${LOCAL_HOMEPAGE_PORT} ${dir_shell}
EOF

  write_file_atomic "$LOCAL_HOMEPAGE_SERVICE" 0644 root:root <<EOF
[Unit]
Description=Unprivileged loopback HTTP server for kiosk homepage
After=local-fs.target

[Service]
Type=simple
User=${KIOSK_USER}
Group=${kiosk_group}
ExecStart=${LOCAL_HOMEPAGE_HELPER}
Restart=on-failure
RestartSec=2
UMask=0027
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_INET AF_UNIX

[Install]
WantedBy=multi-user.target
EOF

  if [[ "$CONFIGURE_SELINUX" == "true" && "$SELINUX_NEEDS_REBOOT" != "true" ]]; then
    run_cmd restorecon -RF "$LOCAL_HOMEPAGE_DIR" "$LOCAL_HOMEPAGE_HELPER" "$LOCAL_HOMEPAGE_PYTHON" "$LOCAL_HOMEPAGE_SERVICE" || true
  fi

  run_cmd systemctl daemon-reload
  run_cmd systemctl enable kiosk-local-homepage.service
  run_cmd systemctl restart kiosk-local-homepage.service
  if [[ "$DRY_RUN" != "true" ]]; then
    systemctl is-active --quiet kiosk-local-homepage.service ||
      die "kiosk-local-homepage.service did not become active; inspect journalctl -u kiosk-local-homepage.service."
    local health_ok=false attempt
    for attempt in {1..10}; do
      if python3 - "$LOCAL_HOMEPAGE_PORT" <<'PYHEALTH' >/dev/null 2>&1
import sys
import urllib.request

url = f"http://127.0.0.1:{int(sys.argv[1], 10)}/"
with urllib.request.urlopen(url, timeout=2) as response:
    if response.status != 200:
        raise SystemExit(f"unexpected HTTP status: {response.status}")
PYHEALTH
      then
        health_ok=true
        break
      fi
      sleep 1
    done
    [[ "$health_ok" == "true" ]] ||
      die "Local homepage HTTP health check failed at http://127.0.0.1:${LOCAL_HOMEPAGE_PORT}/. Inspect journalctl -u kiosk-local-homepage.service."
    log_ok "kiosk-local-homepage.service is active and returned HTTP 200 as ${KIOSK_USER}."
  else
    log_info "[dry-run] Local homepage service would run as ${KIOSK_USER} and serve ${LOCAL_HOMEPAGE_DIR}."
  fi
}

repair_chromium_policy() {
  log_info "Repairing Chromium managed policy..."

  local policy_file="/etc/chromium/policies/managed/kiosk-policy.json"
  local safe_url blocklist_json allowlist_section=""

  safe_url="$(json_escape "$HOMEPAGE_URL")"

  if [[ "$RESTRICT_URLS" == "true" ]]; then
    blocklist_json='    "*"'
    local -a allow_entries=()
    local default_origin entry esc_entry i
    default_origin="$(extract_url_origin "$HOMEPAGE_URL")"
    allow_entries+=("$default_origin")
    for entry in "${ALLOW_URLS[@]}"; do
      if [[ "$entry" != "$default_origin" ]]; then
        allow_entries+=("$entry")
      fi
    done

    allowlist_section=$',\n  "URLAllowlist": ['
    for i in "${!allow_entries[@]}"; do
      esc_entry="$(json_escape "${allow_entries[$i]}")"
      if [[ "$i" -gt 0 ]]; then
        allowlist_section+=","
      fi
      allowlist_section+=$'\n    "'"${esc_entry}"'"'
    done
    allowlist_section+=$'\n  ]'
  else
    blocklist_json=$'    "chrome://settings",\n    "chrome://flags",\n    "chrome://extensions",\n    "chrome://downloads"'
    if [[ "$HOMEPAGE_URL" != file://* ]]; then
      blocklist_json+=$',\n    "file://*"'
    fi
  fi

  write_file_atomic "$policy_file" 0644 root:root <<EOF
{
  "HomepageLocation": "${safe_url}",
  "NewTabPageLocation": "${safe_url}",
  "HomepageIsNewTabPage": false,
  "ShowHomeButton": true,
  "RestoreOnStartup": 4,
  "RestoreOnStartupURLs": [
    "${safe_url}"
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
${blocklist_json}
  ]${allowlist_section}
}
EOF

  if [[ "$DRY_RUN" != "true" ]] && command -v jq &>/dev/null; then
    jq empty "$policy_file" || die "Repaired Chromium policy failed JSON validation."
  fi
  log_ok "Chromium policy repaired."
}

repair_wrapper_and_home_init() {
  log_info "Repairing kiosk wrapper and kiosk-home-init service..."

  local idle_ms=$((IDLE_TIMEOUT_SEC * 1000))
  local ozone_flag kiosk_flag=""

  if [[ "$OZONE_PLATFORM" == "auto" ]]; then
    ozone_flag="--ozone-platform-hint=auto"
  else
    ozone_flag="--ozone-platform=${OZONE_PLATFORM}"
  fi

  if [[ "$KIOSK_MODE" == "true" ]]; then
    kiosk_flag=$' \\\n    --kiosk'
  fi

  write_file_atomic "$WRAPPER_BIN" 0755 root:root <<EOF
#!/bin/sh
# Ephemeral Chromium watchdog and idle-reset wrapper.
# The browser profile is wiped on every restart, and the browser is restarted
# after ${IDLE_TIMEOUT_SEC} seconds without input.

IDLE_LIMIT_MS=${idle_ms}
PROFILE_DIR="/tmp/kiosk-chromium-profile"
PIDFILE="\${XDG_RUNTIME_DIR:-/tmp}/kiosk-chromium.pid"
IDLE_MONITOR_PID=""
CHROMIUM_PID=""

stop_browser() {
  # Signal only the process group recorded for the current browser.
  [ -n "\$1" ] || return 0
  kill -s TERM -- "-\$1" 2>/dev/null || true
  sleep 3
  kill -s KILL -- "-\$1" 2>/dev/null || true
}

cleanup() {
  if [ -n "\$IDLE_MONITOR_PID" ]; then
    kill "\$IDLE_MONITOR_PID" 2>/dev/null || true
    wait "\$IDLE_MONITOR_PID" 2>/dev/null || true
  fi
  if [ -n "\$CHROMIUM_PID" ]; then
    kill -s TERM -- "-\$CHROMIUM_PID" 2>/dev/null || true
    sleep 1
    kill -s KILL -- "-\$CHROMIUM_PID" 2>/dev/null || true
  fi
  rm -f "\$PIDFILE"
}

trap cleanup EXIT
trap 'exit 0' HUP INT TERM

# Poll the Mutter IdleMonitor; restart the browser once after activity stops.
(
  active=0
  while true; do
    sleep "\${IDLE_POLL_SEC:-10}"
    idle_ms=\$(gdbus call --session \\
      --dest org.gnome.Mutter.IdleMonitor \\
      --object-path /org/gnome/Mutter/IdleMonitor/Core \\
      --method org.gnome.Mutter.IdleMonitor.GetIdletime 2>/dev/null \\
      | sed -n 's/.* \\([0-9][0-9]*\\).*/\\1/p')
    [ -z "\$idle_ms" ] && continue

    if [ "\$idle_ms" -lt 15000 ]; then
      active=1
    elif [ "\$active" -eq 1 ] && [ "\$idle_ms" -ge "\$IDLE_LIMIT_MS" ]; then
      # The watchdog below starts a fresh browser as soon as this one exits,
      # so the PID is read once and only that process group is signalled.
      stop_browser "\$(cat "\$PIDFILE" 2>/dev/null)"
      active=0
    fi
  done
) &
IDLE_MONITOR_PID=\$!

while true; do
  rm -rf "\$PROFILE_DIR"
  setsid chromium-browser \\
    ${ozone_flag}${kiosk_flag} \\
    --user-data-dir="\$PROFILE_DIR" \\
    --no-first-run \\
    --no-default-browser-check \\
    --disable-dev-shm-usage \\
    --disable-gpu-compositing \\
    --disable-pinch &
  CHROMIUM_PID=\$!
  echo "\$CHROMIUM_PID" >"\$PIDFILE"
  wait "\$CHROMIUM_PID" || true
  CHROMIUM_PID=""
  sleep 1
done
EOF

  if [[ -f "$LEGACY_TMPFILES_CONF" ]]; then
    run_cmd rm -f "$LEGACY_TMPFILES_CONF"
  fi

  write_file_atomic "$HOME_INIT_BIN" 0755 root:root <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail

KIOSK_USER="${KIOSK_USER}"
KIOSK_GROUP="\$(id -gn "\$KIOSK_USER")"
KIOSK_HOME="${KIOSK_HOME}"
WRAPPER_BIN="${WRAPPER_BIN}"

[[ -d "\$KIOSK_HOME" && ! -L "\$KIOSK_HOME" ]] || exit 1

# The kiosk user can write to its own home on a persistent disk, so remove
# anything that is not a plain directory before root touches these paths.
# Otherwise a planted symlink would redirect the ownership change below.
for rel in .local .local/bin .local/share .local/state .config .cache; do
  path="\${KIOSK_HOME}/\${rel}"
  if [[ -L "\$path" || ( -e "\$path" && ! -d "\$path" ) ]]; then
    rm -rf --one-file-system -- "\$path"
  fi
done

# Root-owned so the session cannot replace the symlink below.
install -d -m 0755 -o root -g root "\${KIOSK_HOME}/.local" "\${KIOSK_HOME}/.local/bin"

# The remaining directories are created as the kiosk user, so no
# root-privileged operation ever follows a path the user controls.
runuser -u "\$KIOSK_USER" -- install -d -m 0700 \\
  "\${KIOSK_HOME}/.local/share" \\
  "\${KIOSK_HOME}/.local/state" \\
  "\${KIOSK_HOME}/.config" \\
  "\${KIOSK_HOME}/.cache"

ln -sfn "\$WRAPPER_BIN" "\${KIOSK_HOME}/.local/bin/gnome-kiosk-script"

if command -v selinuxenabled &>/dev/null && selinuxenabled; then
  restorecon -RF "\$KIOSK_HOME" || true
fi
EOF

  write_file_atomic "$HOME_INIT_SERVICE" 0644 root:root <<EOF
[Unit]
Description=Prepare ephemeral Fedora kiosk home directory
RequiresMountsFor=${KIOSK_HOME}
After=local-fs.target
Before=display-manager.service sddm.service

[Service]
Type=oneshot
ExecStart=${HOME_INIT_BIN}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target graphical.target
EOF

  run_cmd systemctl daemon-reload
  run_cmd systemctl enable kiosk-home-init.service
  run_cmd systemctl restart kiosk-home-init.service
  log_ok "Wrapper and kiosk-home-init.service repaired."
}

repair_sddm() {
  log_info "Repairing SDDM autologin configuration..."
  local autologin_file="/etc/sddm.conf.d/99-autologin.conf"

  write_file_atomic "$autologin_file" 0644 root:root <<EOF
[Autologin]
User=${KIOSK_USER}
Session=gnome-kiosk-script-wayland
Relogin=${RELOGIN}
EOF

  run_cmd systemctl set-default graphical.target
  run_cmd systemctl enable --force sddm.service
  log_ok "SDDM autologin repaired."
}

ensure_local_homepage_selinux_port() {
  [[ -n "$LOCAL_HOMEPAGE_DIR" ]] || return 0

  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[dry-run] Would ensure TCP port ${LOCAL_HOMEPAGE_PORT} is labeled http_port_t for SELinux-constrained kiosk access."
    return 0
  fi

  command -v semanage >/dev/null 2>&1 ||
    die "semanage is required to label the local homepage TCP port; install policycoreutils-python-utils."

  local current_type
  current_type="$(semanage port -l | awk -v port="$LOCAL_HOMEPAGE_PORT" '
    $2 == "tcp" {
      for (i = 3; i <= NF; i++) {
        token = $i
        gsub(/,/, "", token)
        split(token, range, "-")
        low = range[1] + 0
        high = (range[2] == "" ? low : range[2] + 0)
        if ((port + 0) >= low && (port + 0) <= high) {
          print $1
          exit
        }
      }
    }
  ')"

  if [[ "$current_type" == "http_port_t" ]]; then
    log_ok "SELinux TCP port ${LOCAL_HOMEPAGE_PORT} already has http_port_t label."
    return 0
  fi

  case "$current_type" in
  "")
    semanage port -a -t http_port_t -p tcp "$LOCAL_HOMEPAGE_PORT" >>"$LOG_FILE" 2>&1 ||
      die "Could not assign SELinux type http_port_t to TCP port ${LOCAL_HOMEPAGE_PORT}."
    ;;
  unreserved_port_t | reserved_port_t | ephemeral_port_t | port_t)
    semanage port -m -t http_port_t -p tcp "$LOCAL_HOMEPAGE_PORT" >>"$LOG_FILE" 2>&1 ||
      die "Could not change generic SELinux port type '${current_type}' to http_port_t for TCP port ${LOCAL_HOMEPAGE_PORT}."
    ;;
  *)
    die "TCP port ${LOCAL_HOMEPAGE_PORT} is already assigned SELinux type '${current_type}'. Choose another port, or have an administrator assess changing that port's type to http_port_t."
    ;;
  esac
  log_ok "SELinux TCP port ${LOCAL_HOMEPAGE_PORT} labeled http_port_t."
}

repair_vt_switch() {
  local dropin_dir="/etc/systemd/user/org.gnome.Kiosk@wayland.service.d"

  log_info "Enabling virtual terminal switching for administrator access..."
  # ExecStart must be cleared before it can be redefined in a drop-in.
  write_file_atomic "${dropin_dir}/vt-switch.conf" 0644 root:root <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/bin/gnome-kiosk --enable-vt-switch
EOF
  log_ok "gnome-kiosk drop-in written (Ctrl+Alt+F3 reaches TTY3)."
}

repair_selinux() {
  if [[ "$CONFIGURE_SELINUX" != "true" ]]; then
    log_warn "Skipping SELinux repair (--skip-selinux)."
    return 0
  fi

  log_info "Repairing SELinux confinement (xguest_u, mode=${SELINUX_MODE})..."
  local selinux_cfg="/etc/selinux/config"
  local mode="Disabled"

  if command -v getenforce &>/dev/null; then
    mode="$(getenforce)"
  fi

  if [[ -f "$selinux_cfg" ]]; then
    backup_once "$selinux_cfg"
    set_kv_line "$selinux_cfg" "SELINUX" "$SELINUX_MODE"
    set_kv_line "$selinux_cfg" "SELINUXTYPE" "targeted"
  fi

  if [[ "$mode" == "Disabled" ]]; then
    SELINUX_NEEDS_REBOOT="true"
    run_cmd touch /.autorelabel
    log_warn "SELinux is disabled; /.autorelabel created. Reboot and re-run repair.sh."
    return 0
  fi

  ensure_local_homepage_selinux_port

  if [[ "$SELINUX_MODE" == "enforcing" && "$mode" != "Enforcing" ]]; then
    run_cmd setenforce 1
  elif [[ "$SELINUX_MODE" == "permissive" && "$mode" != "Permissive" ]]; then
    run_cmd setenforce 0
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[dry-run] Would map ${KIOSK_USER} to xguest_u, configure SELinux booleans, and label required files/ports."
  else
    command -v semanage >/dev/null 2>&1 ||
      die "semanage is required for SELinux repair; install policycoreutils-python-utils."
    semanage user -l | awk 'NR>2 && $1 == "xguest_u" { found=1 } END { exit !found }' ||
      die "SELinux user 'xguest_u' not available in policy."

    if semanage login -l | awk -v u="$KIOSK_USER" 'NR>2 && $1 == u { found=1 } END { exit !found }'; then
      semanage login -m -s xguest_u -r s0 "$KIOSK_USER" >>"$LOG_FILE" 2>&1
    else
      semanage login -a -s xguest_u -r s0 "$KIOSK_USER" >>"$LOG_FILE" 2>&1
    fi

    local desired_booleans=(
      "xguest_connect_network=on"
      "xguest_mount_media=off"
      "xguest_exec_content=off"
      "xguest_use_bluetooth=off"
      "selinuxuser_execheap=off"
      "selinuxuser_execstack=off"
      "selinuxuser_execmod=off"
    )
    local active_booleans=() pair bname
    for pair in "${desired_booleans[@]}"; do
      bname="${pair%%=*}"
      if getsebool "$bname" &>/dev/null; then
        active_booleans+=("$pair")
      fi
    done
    if [[ ${#active_booleans[@]} -gt 0 ]]; then
      setsebool -P "${active_booleans[@]}" >>"$LOG_FILE" 2>&1
    fi

    restorecon -RF \
      "$KIOSK_HOME" \
      "$WRAPPER_BIN" \
      "$HOME_INIT_BIN" \
      "$HOME_INIT_SERVICE" \
      /etc/fstab \
      /etc/chromium/policies/managed \
      /etc/sddm.conf.d >>"$LOG_FILE" 2>&1 || true
    if [[ -n "$LOCAL_HOMEPAGE_DIR" ]]; then
      restorecon -RF "$LOCAL_HOMEPAGE_DIR" "$LOCAL_HOMEPAGE_HELPER" "$LOCAL_HOMEPAGE_PYTHON" "$LOCAL_HOMEPAGE_SERVICE" >>"$LOG_FILE" 2>&1 || true
    fi
  fi

  log_ok "SELinux confinement and labels repaired."
}

repair_ssh_and_mgmt() {
  log_info "Repairing SSH deny drop-in for '${KIOSK_USER}'..."

  if [[ -f "$LEGACY_SSH_DENY_DROPIN" ]]; then
    run_cmd rm -f "$LEGACY_SSH_DENY_DROPIN"
  fi

  write_file_atomic "$SSH_DENY_DROPIN" 0644 root:root <<EOF
DenyUsers ${KIOSK_USER}
PermitEmptyPasswords no
EOF

  if [[ -n "$MGMT_PUBKEY" ]]; then
    log_info "Repairing SSH management user '${MGMT_USER}' and sshd hardening..."
    if ! id "$MGMT_USER" &>/dev/null; then
      run_cmd useradd -m -s /bin/bash "$MGMT_USER"
    fi
    run_cmd passwd -l "$MGMT_USER"

    local mgmt_home mgmt_group ssh_dir auth_keys
    if [[ "$DRY_RUN" == "true" ]]; then
      mgmt_home="/home/${MGMT_USER}"
      mgmt_group="$MGMT_USER"
    else
      mgmt_home="$(getent passwd "$MGMT_USER" | cut -d: -f6)"
      mgmt_group="$(id -gn "$MGMT_USER")"
      [[ -n "$mgmt_home" && -n "$mgmt_group" ]] ||
        die "Could not determine home directory or primary group for '${MGMT_USER}'."
    fi
    ssh_dir="${mgmt_home}/.ssh"
    auth_keys="${ssh_dir}/authorized_keys"

    run_cmd install -d -m 0700 -o "$MGMT_USER" -g "$mgmt_group" "$ssh_dir"
    write_file_atomic "$auth_keys" 0600 "${MGMT_USER}:${mgmt_group}" <<<"$MGMT_PUBKEY"

    local sudoers_dest="/etc/sudoers.d/90-${MGMT_USER}"
    printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$MGMT_USER" | write_file_atomic "$sudoers_dest" 0440 root:root
    if [[ "$DRY_RUN" != "true" ]] && command -v visudo &>/dev/null; then
      visudo -cf "$sudoers_dest" >>"$LOG_FILE" 2>&1 || die "Invalid sudoers file: ${sudoers_dest}"
    fi

    if [[ -f "$LEGACY_SSH_HARDEN_DROPIN" ]]; then
      run_cmd rm -f "$LEGACY_SSH_HARDEN_DROPIN"
    fi

    local allow_users_line="${MGMT_USER}" extra_u
    for extra_u in "${EXTRA_SSH_USERS[@]}"; do
      if [[ " ${allow_users_line} " != *" ${extra_u} "* ]]; then
        allow_users_line+=" ${extra_u}"
      fi
    done

    write_file_atomic "$SSH_HARDEN_DROPIN" 0644 root:root <<EOF
PermitRootLogin no
PasswordAuthentication no
PermitEmptyPasswords no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AllowUsers ${allow_users_line}
EOF
  fi

  if [[ "$DRY_RUN" != "true" ]] && command -v sshd &>/dev/null; then
    if [[ -n "$MGMT_PUBKEY" ]] && ! compgen -G '/etc/ssh/ssh_host_*_key' >/dev/null; then
      ssh-keygen -A >>"$LOG_FILE" 2>&1
    fi

    if compgen -G '/etc/ssh/ssh_host_*_key' >/dev/null; then
      sshd -t >>"$LOG_FILE" 2>&1 || die "sshd_config validation failed after repair."
      if [[ -n "$MGMT_PUBKEY" ]]; then
        systemctl enable --now sshd.service >>"$LOG_FILE" 2>&1
        systemctl reload sshd.service >>"$LOG_FILE" 2>&1
      elif systemctl is-active --quiet sshd.service; then
        systemctl reload sshd.service >>"$LOG_FILE" 2>&1
      fi
    elif [[ -n "$MGMT_PUBKEY" ]]; then
      die "SSH host keys are missing; ssh-keygen -A did not create them."
    fi
  elif [[ "$DRY_RUN" == "true" && -n "$MGMT_PUBKEY" ]]; then
    log_info "[dry-run] Would validate sshd, generate host keys if needed, and enable/start/reload sshd.service."
  fi

  if [[ -n "$MGMT_CIDR" ]]; then
    if [[ "$DRY_RUN" == "true" ]]; then
      log_info "[dry-run] Would restrict firewalld SSH access to ${MGMT_CIDR}, remove the previously recorded rule if stale, and reload firewalld."
    else
      systemctl enable --now firewalld.service >>"$LOG_FILE" 2>&1
      local zone family new_rule prev_zone prev_rule
      zone="$(firewall-cmd --get-default-zone)"
      if [[ "$MGMT_CIDR" == *:* ]]; then
        family="ipv6"
      else
        family="ipv4"
      fi
      new_rule="rule family=\"${family}\" source address=\"${MGMT_CIDR}\" service name=\"ssh\" accept"

      if [[ -f "$FW_STATE_FILE" ]]; then
        prev_zone="$(sed -n '1p' "$FW_STATE_FILE")"
        prev_rule="$(sed -n '2p' "$FW_STATE_FILE")"
        [[ -n "$prev_zone" && -n "$prev_rule" ]] ||
          die "Existing firewalld state file ${FW_STATE_FILE} is incomplete; inspect it before changing SSH firewall rules."
        if [[ "$prev_zone" != "$zone" || "$prev_rule" != "$new_rule" ]]; then
          [[ "$prev_zone" =~ ^[A-Za-z0-9_-]+$ ]] ||
            die "Invalid previous firewalld zone '${prev_zone}' in ${FW_STATE_FILE}; refusing to discard stale-rule state."
          firewall-cmd --get-zones | tr ' ' '\n' | grep -Fxq -- "$prev_zone" ||
            die "Previously managed firewalld zone '${prev_zone}' no longer exists; inspect ${FW_STATE_FILE} and remove any stale rule manually."
          if firewall-cmd --permanent --zone="$prev_zone" --query-rich-rule="$prev_rule" >/dev/null 2>&1; then
            firewall-cmd --permanent --zone="$prev_zone" --remove-rich-rule="$prev_rule" >>"$LOG_FILE" 2>&1 ||
              die "Could not remove stale SSH rule from firewalld zone '${prev_zone}'."
            log_info "Removed stale SSH rich rule from zone '${prev_zone}'."
          fi
        fi
      fi

      if firewall-cmd --permanent --zone="$zone" --query-service=ssh >/dev/null 2>&1; then
        firewall-cmd --permanent --zone="$zone" --remove-service=ssh >>"$LOG_FILE" 2>&1 ||
          die "Could not remove the unrestricted SSH service allowance from zone '${zone}'."
      fi
      if firewall-cmd --permanent --zone="$zone" --query-port=22/tcp >/dev/null 2>&1; then
        firewall-cmd --permanent --zone="$zone" --remove-port=22/tcp >>"$LOG_FILE" 2>&1 ||
          die "Could not remove the unrestricted tcp/22 port allowance from zone '${zone}'."
      fi
      if ! firewall-cmd --permanent --zone="$zone" --query-rich-rule="$new_rule" >/dev/null 2>&1; then
        firewall-cmd --permanent --zone="$zone" --add-rich-rule="$new_rule" >>"$LOG_FILE" 2>&1
      fi
      firewall-cmd --reload >>"$LOG_FILE" 2>&1
      write_file_atomic "$FW_STATE_FILE" 0640 root:root <<EOF
${zone}
${new_rule}
EOF
    fi
  fi

  log_ok "SSH and management configuration repaired."
}

repair_grub() {
  if [[ "$CONFIGURE_GRUB" != "true" ]]; then
    return 0
  fi
  local grub_default="/etc/default/grub"
  [[ -f "$grub_default" ]] || return 0

  log_info "Repairing GRUB2 timeout settings..."
  backup_once "$grub_default"
  set_kv_line "$grub_default" "GRUB_TIMEOUT" "0"
  set_kv_line "$grub_default" "GRUB_TIMEOUT_STYLE" "hidden"
  run_cmd grub2-mkconfig -o /boot/grub2/grub.cfg
  log_ok "GRUB2 repaired."
}

main() {
  parse_args "$@"
  preflight
  repair_packages
  repair_kiosk_user
  repair_tmpfs_home
  repair_chromium_policy
  repair_wrapper_and_home_init
  repair_sddm
  repair_vt_switch
  repair_selinux
  repair_local_homepage
  repair_ssh_and_mgmt
  repair_grub
  if [[ "$DRY_RUN" == "true" ]]; then
    log_ok "Dry-run completed. No system files, services, users, firewall rules, or SELinux settings were modified."
  else
    log_ok "Repair completed. Review ${LOG_FILE} and reboot if kernel/SELinux/tmpfs changes require it."
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

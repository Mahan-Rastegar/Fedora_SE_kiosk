#!/usr/bin/env bash

set -Eeuo pipefail
umask 022

# Defaults

KIOSK_USER="kiosk"
HOMEPAGE_URL=""
IDLE_TIMEOUT_SEC="300"
RELOGIN="true"
OZONE_PLATFORM="wayland"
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
LOG_FILE="/var/log/fedora-kiosk-setup.log"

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
  if [[ "$LOG_READY" == "true" ]]; then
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
  log_err "Aborted (exit ${rc}) at line ${line}: ${cmd}"
  exit "$rc"
}

trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR

# Core Helpers

usage() {
  cat <<'EOF'
Usage: sudo ./setup.sh --url <URL> [OPTIONS]

Required:
  --url <URL>                     Homepage/New Tab URL (http://, https://, or file://)

Kiosk Options:
  --user <name>                   Kiosk username (default: kiosk)
  --idle <seconds>                Idle timeout before session wipe (default: 300, min: 30)
  --ozone-platform <mode>         Chromium backend: wayland, x11, or auto (default: wayland)
  --kiosk-mode                    Launch Chromium with --kiosk (chromeless fullscreen)
  --restrict-urls                 Block all URLs ("*") except homepage origin & --allow-url entries
  --allow-url <pattern>           Additional Chromium URLAllowlist pattern (repeatable; implies --restrict-urls)
  --relogin                       Enable SDDM Relogin=true (default)
  --no-relogin                    Disable SDDM Relogin (Relogin=false)
  --tmpfs-size <size>             tmpfs size for kiosk $HOME (default: 512M)
  --skip-tmpfs-home               Keep kiosk $HOME on disk (removes prior tmpfs fstab entry)
  --selinux-mode <mode>           SELinux mode: enforcing or permissive (default: enforcing)
  --skip-selinux                  Skip SELinux xguest_u confinement and booleans
  --skip-grub                     Skip GRUB2 instant-boot changes

Remote Management Options (Ansible / Semaphore UI):
  --mgmt-user <name>              Ansible SSH management user (default: ansible-mgmt)
  --mgmt-pubkey <key|path>        SSH public key string or .pub file path (enables SSH setup)
  --mgmt-cidr <cidr>              Restrict SSH port 22 in firewalld to IPv4/IPv6 IP or CIDR

General:
  --log-file <path>               Log file path (default: /var/log/fedora-kiosk-setup.log)
  -h, --help                      Show this help message

Tip: On a new Fedora release, validate once with --selinux-mode permissive and inspect
     'ausearch -m avc -ts recent' after boot before rolling out enforcing mode fleet-wide.

Example:
  sudo ./setup.sh \
    --url "https://portal.example.org" \
    --idle 300 \
    --restrict-urls \
    --allow-url "https://login.example.org" \
    --tmpfs-size 512M \
    --mgmt-pubkey /root/ansible-mgmt.pub \
    --mgmt-cidr 10.20.0.10/32
EOF
}

write_file_atomic() {
  local dest="$1"
  local mode="$2"
  local owner="$3"
  local dir tmp

  dir="$(dirname "$dest")"
  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.tmp.XXXXXX")"
  cat >"$tmp"
  chmod "$mode" "$tmp"
  chown "$owner" "$tmp"
  mv -f "$tmp" "$dest"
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
  if [[ -f "$file" && ! -f "$bak" ]]; then
    cp -p "$file" "$bak"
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
    [[ "$prefix" =~ ^[0-9]+$ ]] || return 1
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
      [[ $count -le 7 ]] || return 1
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

extract_url_port() {
  local url="$1"
  local rest authority port=""

  [[ "$url" =~ ^https?:// ]] || return 0
  rest="${url#*://}"
  authority="${rest%%/*}"
  authority="${authority%%\?*}"
  authority="${authority%%#*}"
  authority="${authority##*@}"

  if [[ "$authority" =~ ^\[[^]]+\]:([0-9]+)$ ]]; then
    port="${BASH_REMATCH[1]}"
  elif [[ "$authority" =~ ^[^:]+:([0-9]+)$ ]]; then
    port="${BASH_REMATCH[1]}"
  fi
  printf '%s' "$port"
}

extract_url_origin() {
  local url="$1"
  if [[ "$url" =~ ^(https?://[^/?#]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf '%s' "$url"
  fi
}

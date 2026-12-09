#!/usr/bin/env bash

set -Eeuo pipefail
umask 022

# Defaults

KIOSK_USER="kiosk"
HOMEPAGE_URL=""
LOCAL_HOMEPAGE_DIR=""
LOCAL_HOMEPAGE_PORT="8765"
LOCAL_HOMEPAGE_SERVICE="/etc/systemd/system/kiosk-local-homepage.service"
LOCAL_HOMEPAGE_BIN="/usr/local/libexec/kiosk-local-homepage.py"
LOCAL_HOMEPAGE_USER="kiosk-web"
DISABLE_LOCAL_HOMEPAGE="false"
IDLE_TIMEOUT_SEC="300"
RELOGIN="false"
OZONE_PLATFORM="x11"
KIOSK_MODE="false"
RESTRICT_URLS="false"
ADOPT_EXISTING_USER="false"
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

Homepage Options (provide --url, --local-homepage-dir, or both):
  --url <URL>                     Homepage/New Tab URL (http://, https://, or file://)
  --local-homepage-dir <dir>      Serve local directory over http://127.0.0.1:<port>/ (avoids file:// CORS)
  --local-homepage-port <port>    Local HTTP server port for --local-homepage-dir (default: 8765)
  --disable-local-homepage        Stop and remove a previously configured local homepage server

Kiosk Options:
  --user <name>                   Kiosk username (default: kiosk)
  --adopt-existing-user           Allow --user to be an existing account that has a password
                                  (its password is removed; never use a personal account)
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
  --skip-selinux                  Skip SELinux xguest_u confinement and booleans
  --skip-grub                     Skip GRUB2 instant-boot changes

Remote Management Options (Ansible / Semaphore UI):
  --mgmt-user <name>              Ansible SSH management user (default: ansible-mgmt)
  --mgmt-pubkey <key|path>        SSH public key string or .pub file path (enables SSH setup)
  --mgmt-cidr <cidr>              Restrict SSH port 22 in firewalld to IPv4/IPv6 IP or CIDR
  --allow-ssh-user <name>         Additional SSH username to include in AllowUsers (repeatable)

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

validate_ipv4_address() {
  local addr="$1" octet value
  [[ "$addr" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for octet in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
    # Reject zero-padded octets rather than passing ambiguous IPv4 text to
    # firewalld or other parsers that may interpret it differently.
    [[ "$octet" == "0" || "$octet" != 0* ]] || return 1
    value="$octet"
    ((10#$value <= 255)) || return 1
  done
}

validate_ipv6_address() {
  local addr="$1" ipv4_tail prefix_part octet a b c d high low
  local without_double group count=0
  local IFS=':'
  local -a groups=()

  [[ "$addr" == *:* && "$addr" != *%* ]] || return 1

  # IPv4-embedded IPv6 forms (for example ::ffff:192.0.2.1) count
  # the IPv4 tail as two 16-bit groups.
  if [[ "$addr" == *.* ]]; then
    ipv4_tail="${addr##*:}"
    validate_ipv4_address "$ipv4_tail" || return 1
    prefix_part="${addr%:*}"
    [[ "$prefix_part" != "$addr" ]] || return 1
    IFS=. read -r a b c d <<<"$ipv4_tail"
    a=$((10#$a)); b=$((10#$b)); c=$((10#$c)); d=$((10#$d))
    high=$((a * 256 + b))
    low=$((c * 256 + d))
    printf -v high '%x' "$high"
    printf -v low '%x' "$low"
    addr="${prefix_part}:${high}:${low}"
  fi

  [[ "$addr" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
  [[ "$addr" != *:::* ]] || return 1
  without_double="${addr/::/}"
  [[ "$without_double" != *::* ]] || return 1
  [[ ! "$addr" =~ ^:[^:] && ! "$addr" =~ [^:]:$ ]] || return 1

  read -ra groups <<<"$addr"
  for group in "${groups[@]}"; do
    if [[ -n "$group" ]]; then
      [[ ${#group} -le 4 ]] || return 1
      count=$((count + 1))
    fi
  done
  if [[ "$addr" == *::* ]]; then
    # Compression must replace at least one of the eight groups.
    [[ $count -le 7 ]] || return 1
  else
    [[ $count -eq 8 ]] || return 1
  fi
}

validate_ssh_public_key() {
  local key="$1"
  # Exactly one line: embedded newlines would be written to authorized_keys
  # as additional entries, and other control characters have no place in a key.
  [[ "$key" != *[[:cntrl:]]* ]] || return 1
  [[ "$key" =~ ^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]]+[^[:cntrl:]]*)?$ ]]
}

validate_cidr() {
  local cidr="$1" addr prefix="" prefix_value

  if [[ "$cidr" == */* ]]; then
    addr="${cidr%/*}"
    prefix="${cidr#*/}"
    [[ -n "$addr" && -n "$prefix" && "$cidr" == "${addr}/${prefix}" ]] || return 1
    [[ "$prefix" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
  else
    addr="$cidr"
  fi

  if [[ "$addr" == *:* ]]; then
    validate_ipv6_address "$addr" || return 1
    if [[ -n "$prefix" ]]; then
      prefix_value="$prefix"
      while [[ ${#prefix_value} -gt 1 && "$prefix_value" == 0* ]]; do prefix_value="${prefix_value:1}"; done
      ((10#$prefix_value <= 128)) || return 1
    fi
    return 0
  fi

  validate_ipv4_address "$addr" || return 1
  if [[ -n "$prefix" ]]; then
    [[ ${#prefix} -le 3 ]] || return 1
    prefix_value="$prefix"
    while [[ ${#prefix_value} -gt 1 && "$prefix_value" == 0* ]]; do prefix_value="${prefix_value:1}"; done
    ((10#$prefix_value <= 32)) || return 1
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

# Argument Parsing & Validation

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
    --disable-local-homepage)
      DISABLE_LOCAL_HOMEPAGE="true"
      shift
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
    --adopt-existing-user)
      ADOPT_EXISTING_USER="true"
      shift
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
  [[ $EUID -eq 0 ]] || die "Must be run as root."

  mkdir -p "$(dirname "$LOG_FILE")"
  touch "$LOG_FILE"
  chmod 0640 "$LOG_FILE"
  LOG_READY="true"

  if [[ -n "$LOCAL_HOMEPAGE_DIR" ]]; then
    [[ "$LOCAL_HOMEPAGE_DIR" != *$'\n'* && "$LOCAL_HOMEPAGE_DIR" != *$'\r'* ]] ||
      die "Local homepage directory path must not contain newline or carriage-return characters."
    [[ "$LOCAL_HOMEPAGE_PORT" =~ ^[0-9]+$ ]] ||
      die "Invalid --local-homepage-port '${LOCAL_HOMEPAGE_PORT}' (expected integer 1024-65535)."
    # Strip leading zeroes before arithmetic so values such as 08765 are
    # interpreted as decimal rather than as invalid octal literals.
    while [[ ${#LOCAL_HOMEPAGE_PORT} -gt 1 && "$LOCAL_HOMEPAGE_PORT" == 0* ]]; do
      LOCAL_HOMEPAGE_PORT="${LOCAL_HOMEPAGE_PORT:1}"
    done
    [[ ${#LOCAL_HOMEPAGE_PORT} -le 5 ]] &&
      ((LOCAL_HOMEPAGE_PORT >= 1024 && LOCAL_HOMEPAGE_PORT <= 65535)) ||
      die "Invalid --local-homepage-port '${LOCAL_HOMEPAGE_PORT}' (expected integer 1024-65535)."
    [[ -d "$LOCAL_HOMEPAGE_DIR" ]] ||
      die "Local homepage directory does not exist: ${LOCAL_HOMEPAGE_DIR}"
    LOCAL_HOMEPAGE_DIR="$(realpath -e -- "$LOCAL_HOMEPAGE_DIR")"
    case "${LOCAL_HOMEPAGE_DIR}/" in
      /etc/*|/usr/*|/root/*|/boot/*|/dev/*|/proc/*|/sys/*|/run/*|/home/*|/tmp/*|/var/tmp/*)
        die "Refusing a system, user-home, or temporary directory as local homepage root: ${LOCAL_HOMEPAGE_DIR}. Use a dedicated directory such as /opt/kiosk-site or /var/www/kiosk."
        ;;
      /var/*)
        [[ "$LOCAL_HOMEPAGE_DIR" == "/var/www" || "$LOCAL_HOMEPAGE_DIR" == /var/www/* ]] ||
          die "Local homepage directories under /var must be beneath /var/www; use /opt/kiosk-site otherwise."
        ;;
    esac
    [[ "$LOCAL_HOMEPAGE_DIR" != "/" && "$LOCAL_HOMEPAGE_DIR" != "/etc" && "$LOCAL_HOMEPAGE_DIR" != "/usr" && "$LOCAL_HOMEPAGE_DIR" != "/root" && "$LOCAL_HOMEPAGE_DIR" != "/boot" && "$LOCAL_HOMEPAGE_DIR" != "/dev" && "$LOCAL_HOMEPAGE_DIR" != "/proc" && "$LOCAL_HOMEPAGE_DIR" != "/sys" && "$LOCAL_HOMEPAGE_DIR" != "/run" && "$LOCAL_HOMEPAGE_DIR" != "/home" && "$LOCAL_HOMEPAGE_DIR" != "/tmp" && "$LOCAL_HOMEPAGE_DIR" != "/var" ]] ||
      die "Refusing broad/system directory as local homepage root: ${LOCAL_HOMEPAGE_DIR}. Use a dedicated directory such as /opt/kiosk-site."
    [[ -f "${LOCAL_HOMEPAGE_DIR}/index.html" || -f "${LOCAL_HOMEPAGE_DIR}/index.htm" ]] ||
      die "Local homepage directory must contain index.html or index.htm: ${LOCAL_HOMEPAGE_DIR}"
    local homepage_index_target
    for homepage_index_target in "${LOCAL_HOMEPAGE_DIR}/index.html" "${LOCAL_HOMEPAGE_DIR}/index.htm"; do
      if [[ -f "$homepage_index_target" ]]; then
        homepage_index_target="$(realpath -e -- "$homepage_index_target")"
        case "$homepage_index_target" in
          "${LOCAL_HOMEPAGE_DIR}/"*) ;;
          *) die "Homepage index file resolves outside the configured directory: ${homepage_index_target}" ;;
        esac
      fi
    done
    local kiosk_home_guess
    if getent passwd "$KIOSK_USER" >/dev/null; then
      kiosk_home_guess="$(getent passwd "$KIOSK_USER" | cut -d: -f6)"
    else
      kiosk_home_guess="/home/${KIOSK_USER}"
    fi
    kiosk_home_guess="$(realpath -m -- "$kiosk_home_guess")"
    case "${LOCAL_HOMEPAGE_DIR}/" in
      "${kiosk_home_guess}/"*)
        die "Local homepage directory must not be inside the kiosk home (${kiosk_home_guess}), which may be mounted as tmpfs."
        ;;
    esac
    if [[ -z "$HOMEPAGE_URL" ]]; then
      HOMEPAGE_URL="http://127.0.0.1:${LOCAL_HOMEPAGE_PORT}/"
    fi
  fi

  if [[ "$DISABLE_LOCAL_HOMEPAGE" == "true" && -n "$LOCAL_HOMEPAGE_DIR" ]]; then
    die "--disable-local-homepage cannot be combined with --local-homepage-dir."
  fi

  if [[ -z "$HOMEPAGE_URL" ]]; then
    usage >&2
    die "Missing required --url or --local-homepage-dir argument."
  fi

  [[ "$HOMEPAGE_URL" =~ ^(https?|file):// ]] ||
    die "URL must start with http://, https://, or file:// (got: ${HOMEPAGE_URL})"

  [[ "$KIOSK_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
    die "Invalid --user name: ${KIOSK_USER}"

  [[ "$MGMT_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
    die "Invalid --mgmt-user name: ${MGMT_USER}"

  [[ "$KIOSK_USER" != "$MGMT_USER" ]] ||
    die "--user and --mgmt-user must be distinct accounts."
  if [[ -n "$LOCAL_HOMEPAGE_DIR" ]]; then
    [[ "$KIOSK_USER" != "$LOCAL_HOMEPAGE_USER" && "$MGMT_USER" != "$LOCAL_HOMEPAGE_USER" ]] ||
      die "Kiosk and management accounts must be distinct from the local homepage service account '${LOCAL_HOMEPAGE_USER}'."
  fi
  validate_regular_login_account "$KIOSK_USER" "Kiosk"
  [[ -z "${SUDO_USER:-}" || "$KIOSK_USER" != "$SUDO_USER" ]] ||
    die "--user cannot be the invoking sudo user ('${SUDO_USER}'); its password would be removed."
  if [[ "$ADOPT_EXISTING_USER" != "true" ]] && account_has_password "$KIOSK_USER"; then
    die "Account '${KIOSK_USER}' already exists and has a password. The kiosk setup would delete that password and remove the account from wheel. Choose a new --user name, or pass --adopt-existing-user if this account is dedicated to the kiosk."
  fi
  validate_regular_login_account "$MGMT_USER" "Management"

  [[ "$IDLE_TIMEOUT_SEC" =~ ^[0-9]+$ ]] ||
    die "--idle must be an integer >= 30 (got: ${IDLE_TIMEOUT_SEC})"
  while [[ ${#IDLE_TIMEOUT_SEC} -gt 1 && "$IDLE_TIMEOUT_SEC" == 0* ]]; do
    IDLE_TIMEOUT_SEC="${IDLE_TIMEOUT_SEC:1}"
  done
  [[ ${#IDLE_TIMEOUT_SEC} -le 9 ]] && ((IDLE_TIMEOUT_SEC >= 30)) ||
    die "--idle must be an integer >= 30 and no more than 9 digits (got: ${IDLE_TIMEOUT_SEC})"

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
    die "--mgmt-user cannot be the invoking sudo user ('${SUDO_USER}'); it would lock its password and overwrite its authorized_keys."
  fi

  local extra_u
  for extra_u in "${EXTRA_SSH_USERS[@]}"; do
    [[ "$extra_u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
      die "Invalid --allow-ssh-user name: ${extra_u}"
    [[ "$extra_u" != "$KIOSK_USER" ]] ||
      die "--allow-ssh-user cannot include the passwordless kiosk user '${KIOSK_USER}'."
    [[ "$extra_u" != "root" ]] ||
      die "--allow-ssh-user cannot include root because PermitRootLogin is disabled."
    validate_regular_login_account "$extra_u" "Additional SSH"
  done

  if [[ -n "$MGMT_CIDR" ]]; then
    validate_cidr "$MGMT_CIDR" ||
      die "Invalid --mgmt-cidr value: ${MGMT_CIDR} (expected IPv4/IPv6 address or CIDR)"
  fi

  if [[ -n "$MGMT_PUBKEY" ]]; then
    if [[ -f "$MGMT_PUBKEY" ]]; then
      # Strip CR from CRLF files but keep internal newlines, so a file with
      # several keys is rejected instead of being merged into one corrupt line.
      MGMT_PUBKEY="$(tr -d '\r' <"$MGMT_PUBKEY")"
    fi
    validate_ssh_public_key "$MGMT_PUBKEY" ||
      die "SSH public key must be a single valid public key line (--mgmt-pubkey)."
  fi

  if [[ -f /etc/os-release ]]; then
    source /etc/os-release
    if [[ "${ID:-}" != "fedora" ]]; then
      log_warn "Detected '${PRETTY_NAME:-unknown}'; script is designed for Fedora Linux for now ;)."
    else
      log_info "Target OS: ${PRETTY_NAME}"
    fi
  fi

  if [[ "$KIOSK_USER" == "xguest" ]] && rpm -q xguest &>/dev/null; then
    log_warn "xguest RPM is installed and --user=xguest; its pam_namespace hooks may conflict with this script. Prefer a dedicated user (e.g. --user kiosk) mapped to xguest_u."
  fi

  if [[ "$CONFIGURE_SELINUX" == "true" ]]; then
    local url_port
    url_port="$(extract_url_port "$HOMEPAGE_URL")"
    if [[ -n "$url_port" && "$url_port" != "80" && "$url_port" != "443" ]]; then
      if [[ -z "$LOCAL_HOMEPAGE_DIR" || "$url_port" != "$LOCAL_HOMEPAGE_PORT" ]]; then
        log_warn "Homepage URL uses custom TCP port ${url_port}. SELinux xguest_connect_network=on may require this port to be labeled http_port_t."
      fi
    fi
  fi

  log_info "Config: user=${KIOSK_USER} idle=${IDLE_TIMEOUT_SEC}s ozone=${OZONE_PLATFORM} kiosk_mode=${KIOSK_MODE} restrict_urls=${RESTRICT_URLS} relogin=${RELOGIN} tmpfs_home=${CONFIGURE_TMPFS_HOME}(${TMPFS_HOME_SIZE}) selinux=${CONFIGURE_SELINUX}(${SELINUX_MODE}) grub=${CONFIGURE_GRUB} mgmt=$([[ -n "$MGMT_PUBKEY" ]] && echo "$MGMT_USER" || echo disabled)"
}

# Provisioning Steps

install_packages() {
  log_info "Installing required packages..."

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
    if [[ -n "$MGMT_CIDR" ]]; then
      pkgs+=(firewalld)
    fi
  fi

  dnf install -y --setopt=install_weak_deps=False "${pkgs[@]}" >>"$LOG_FILE" 2>&1

  local session_desktop="/usr/share/wayland-sessions/gnome-kiosk-script-wayland.desktop"
  [[ -f "$session_desktop" ]] || die "Expected Wayland session file not found: ${session_desktop}"
  log_ok "Packages installed."
}

configure_kiosk_user() {
  log_info "Configuring passwordless kiosk account '${KIOSK_USER}'..."

  if ! id "$KIOSK_USER" &>/dev/null; then
    useradd -m -s /bin/bash "$KIOSK_USER"
  fi

  passwd -d "$KIOSK_USER" >>"$LOG_FILE" 2>&1
  gpasswd -d "$KIOSK_USER" wheel &>/dev/null || true

  if command -v authselect &>/dev/null; then
    authselect enable-feature without-nullok >>"$LOG_FILE" 2>&1
  else
    log_warn "authselect not found; ensure PAM disallows nullok on local TTY logins."
  fi

  KIOSK_HOME="$(getent passwd "$KIOSK_USER" | cut -d: -f6)"
  [[ -n "$KIOSK_HOME" && -d "$KIOSK_HOME" ]] || die "Home directory missing for '${KIOSK_USER}'."
  [[ "$KIOSK_HOME" != "/" && "$KIOSK_HOME" != "/home" ]] ||
    die "Refusing unsafe kiosk home directory: ${KIOSK_HOME}"
  if [[ -n "$LOCAL_HOMEPAGE_DIR" ]]; then
    local kiosk_home_real
    kiosk_home_real="$(realpath -m -- "$KIOSK_HOME")"
    case "${LOCAL_HOMEPAGE_DIR}/" in
      "${kiosk_home_real}/"*)
        die "Local homepage directory must be outside the kiosk home (${kiosk_home_real}) because that home may be mounted as tmpfs."
        ;;
    esac
  fi

  log_ok "Passwordless kiosk user ready (${KIOSK_HOME})."
}

configure_tmpfs_home() {
  local current_fstype current_target
  current_fstype="$(findmnt -n -o FSTYPE --target "$KIOSK_HOME" 2>/dev/null || true)"
  current_target="$(findmnt -n -o TARGET --target "$KIOSK_HOME" 2>/dev/null || true)"

  if [[ "$CONFIGURE_TMPFS_HOME" != "true" ]]; then
    log_info "tmpfs home disabled (--skip-tmpfs-home); ensuring ${KIOSK_HOME} stays on disk..."
    if awk -v mp="$KIOSK_HOME" '!/^[[:space:]]*#/ && $2 == mp && $3 == "tmpfs" {found=1} END {exit !found}' /etc/fstab; then
      backup_once /etc/fstab
      remove_fstab_tmpfs_entry /etc/fstab "$KIOSK_HOME"
      systemctl daemon-reload >>"$LOG_FILE" 2>&1
      log_info "Removed previous tmpfs entry for ${KIOSK_HOME} from /etc/fstab."
    fi
    if [[ "$current_fstype" == "tmpfs" && "$current_target" == "$KIOSK_HOME" ]]; then
      if umount "$KIOSK_HOME" >>"$LOG_FILE" 2>&1; then
        log_ok "Unmounted tmpfs from ${KIOSK_HOME}."
      else
        log_warn "Could not unmount busy tmpfs on ${KIOSK_HOME}; reboot to switch back to on-disk home."
      fi
    fi
    return 0
  fi

  log_info "Configuring RAM-backed tmpfs on ${KIOSK_HOME} (replaces pam_namespace)..."

  local uid gid fstab_entry
  uid="$(id -u "$KIOSK_USER")"
  gid="$(id -g "$KIOSK_USER")"
  fstab_entry="tmpfs ${KIOSK_HOME} tmpfs defaults,nosuid,nodev,size=${TMPFS_HOME_SIZE},uid=${uid},gid=${gid},mode=0700 0 0"

  backup_once /etc/fstab
  upsert_fstab_entry /etc/fstab "$KIOSK_HOME" "$fstab_entry"

  systemctl daemon-reload >>"$LOG_FILE" 2>&1

  local mount_opts="nosuid,nodev,size=${TMPFS_HOME_SIZE},uid=${uid},gid=${gid},mode=0700"
  if [[ "$current_fstype" == "tmpfs" && "$current_target" == "$KIOSK_HOME" ]]; then
    mount -o "remount,${mount_opts}" "$KIOSK_HOME" >>"$LOG_FILE" 2>&1
  else
    mount "$KIOSK_HOME" >>"$LOG_FILE" 2>&1
  fi

  log_ok "Mounted tmpfs (${TMPFS_HOME_SIZE}) on ${KIOSK_HOME}."
}

configure_local_homepage() {
  if [[ "$DISABLE_LOCAL_HOMEPAGE" == "true" ]]; then
    log_info "Disabling previously configured local homepage service..."
    systemctl disable --now kiosk-local-homepage.service >>"$LOG_FILE" 2>&1 || true
    rm -f "$LOCAL_HOMEPAGE_SERVICE" "$LOCAL_HOMEPAGE_BIN"
    systemctl daemon-reload >>"$LOG_FILE" 2>&1
    log_ok "Local homepage service and helper removed."
    return 0
  fi

  if [[ -z "$LOCAL_HOMEPAGE_DIR" ]]; then
    return 0
  fi

  log_info "Configuring restricted local HTTP server for '${LOCAL_HOMEPAGE_DIR}' on 127.0.0.1:${LOCAL_HOMEPAGE_PORT}..."

  if [[ "$CONFIGURE_SELINUX" != "true" ]] && command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce)" == "Enforcing" ]]; then
    log_warn "SELinux changes were skipped. Confirm TCP port ${LOCAL_HOMEPAGE_PORT} is already labeled http_port_t before relying on xguest_u loopback access."
  fi

  if ! id "$LOCAL_HOMEPAGE_USER" &>/dev/null; then
    useradd --system --user-group --no-create-home --home-dir /nonexistent \
      --shell /sbin/nologin "$LOCAL_HOMEPAGE_USER"
  else
    local web_uid web_gid web_groups web_shell web_uid_min
    web_uid="$(id -u "$LOCAL_HOMEPAGE_USER")"
    web_gid="$(id -g "$LOCAL_HOMEPAGE_USER")"
    web_groups="$(id -G "$LOCAL_HOMEPAGE_USER")"
    web_shell="$(getent passwd "$LOCAL_HOMEPAGE_USER" | cut -d: -f7)"
    web_uid_min="$(awk '$1 == "UID_MIN" && $2 ~ /^[0-9]+$/ { print $2; exit }' /etc/login.defs 2>/dev/null || true)"
    web_uid_min="${web_uid_min:-1000}"
    [[ "$web_uid" =~ ^[0-9]+$ ]] && ((web_uid > 0 && web_uid < web_uid_min)) ||
      die "Existing ${LOCAL_HOMEPAGE_USER} account is not a system account."
    [[ "$web_gid" =~ ^[0-9]+$ && "$web_gid" != "0" && "$web_groups" == "$web_gid" ]] ||
      die "Existing ${LOCAL_HOMEPAGE_USER} account must have a non-root primary group and no supplementary groups."
    case "$web_shell" in */nologin|*/false) ;; *) die "Existing ${LOCAL_HOMEPAGE_USER} account must have a non-login shell." ;; esac
  fi

  runuser -u "$LOCAL_HOMEPAGE_USER" -- test -r "$LOCAL_HOMEPAGE_DIR" -a -x "$LOCAL_HOMEPAGE_DIR" ||
    die "Local homepage service account '${LOCAL_HOMEPAGE_USER}' cannot read/traverse ${LOCAL_HOMEPAGE_DIR}; make the site readable by this unprivileged account."
  runuser -u "$LOCAL_HOMEPAGE_USER" -- test -r "${LOCAL_HOMEPAGE_DIR}/index.html" 2>/dev/null ||
    runuser -u "$LOCAL_HOMEPAGE_USER" -- test -r "${LOCAL_HOMEPAGE_DIR}/index.htm" 2>/dev/null ||
    die "Neither index.html nor index.htm is readable by ${LOCAL_HOMEPAGE_USER}."

  local homepage_dir_b64
  homepage_dir_b64="$(python3 -c 'import base64,os,sys; print(base64.b64encode(os.fsencode(sys.argv[1])).decode("ascii"))' "$LOCAL_HOMEPAGE_DIR")"

  write_file_atomic "$LOCAL_HOMEPAGE_BIN" 0755 root:root <<PYEOF
#!/usr/bin/python3
"""Read-only, loopback-only static file server for the kiosk homepage."""
import base64
import http.server
import mimetypes
import os
import pathlib
import shutil
import urllib.parse

ROOT = pathlib.Path(os.fsdecode(base64.b64decode("${homepage_dir_b64}"))).resolve(strict=True)
PORT = ${LOCAL_HOMEPAGE_PORT}

class SafeHomepageHandler(http.server.BaseHTTPRequestHandler):
    server_version = "KioskHomepage/1.0"

    def _target(self):
        try:
            path = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path, errors="strict")
        except (UnicodeDecodeError, ValueError):
            raise PermissionError
        if "\x00" in path or chr(92) in path:
            raise PermissionError
        parts = [part for part in path.split("/") if part not in ("", ".")]
        if any(part == ".." or part.startswith(".") for part in parts):
            raise PermissionError
        candidate = ROOT.joinpath(*parts).resolve(strict=True)
        try:
            candidate.relative_to(ROOT)
        except ValueError:
            raise PermissionError
        if candidate.is_dir():
            for name in ("index.html", "index.htm"):
                try:
                    index = (candidate / name).resolve(strict=True)
                except FileNotFoundError:
                    continue
                try:
                    index.relative_to(ROOT)
                except ValueError:
                    continue
                if index.is_file():
                    return index
            raise FileNotFoundError
        if not candidate.is_file():
            raise FileNotFoundError
        return candidate

    def _serve(self, head_only=False):
        try:
            target = self._target()
            stream = target.open("rb")
        except PermissionError:
            self.send_error(404)
            return
        except (FileNotFoundError, OSError):
            self.send_error(404)
            return
        with stream:
            stat = target.stat()
            content_type = mimetypes.guess_type(str(target))[0] or "application/octet-stream"
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(stat.st_size))
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            if not head_only:
                shutil.copyfileobj(stream, self.wfile)

    def do_GET(self):
        self._serve()

    def do_HEAD(self):
        self._serve(head_only=True)

    def log_message(self, fmt, *args):
        print("%s - %s" % (self.address_string(), fmt % args))

class LoopbackHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

if __name__ == "__main__":
    LoopbackHTTPServer(("127.0.0.1", PORT), SafeHomepageHandler).serve_forever()
PYEOF

  write_file_atomic "$LOCAL_HOMEPAGE_SERVICE" 0644 root:root <<EOF
[Unit]
Description=Restricted loopback HTTP server for kiosk homepage
After=local-fs.target

[Service]
Type=simple
User=${LOCAL_HOMEPAGE_USER}
Group=$(id -gn "$LOCAL_HOMEPAGE_USER")
WorkingDirectory=/
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=/usr/bin/python3 ${LOCAL_HOMEPAGE_BIN}
Restart=on-failure
RestartSec=2
UMask=0027
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=read-only
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF

  if [[ "$CONFIGURE_SELINUX" == "true" && "$SELINUX_NEEDS_REBOOT" != "true" ]]; then
    restorecon -RF "$LOCAL_HOMEPAGE_DIR" "$LOCAL_HOMEPAGE_BIN" "$LOCAL_HOMEPAGE_SERVICE" >>"$LOG_FILE" 2>&1 || true
  fi

  systemctl daemon-reload >>"$LOG_FILE" 2>&1
  if [[ "$SELINUX_NEEDS_REBOOT" == "true" ]]; then
    log_warn "Local homepage unit prepared but not enabled or started. Reboot for SELinux relabel, then re-run setup.sh to label the TCP port and enable the service."
  else
    systemctl enable kiosk-local-homepage.service >>"$LOG_FILE" 2>&1
    # Restart even when the unit was already active so changes to the site,
    # port, or generated helper take effect immediately.
    systemctl restart kiosk-local-homepage.service >>"$LOG_FILE" 2>&1
    python3 - "$LOCAL_HOMEPAGE_PORT" <<'PYEOF'
import sys
import time
import urllib.error
import urllib.request
url = "http://127.0.0.1:%s/" % sys.argv[1]
last_error = None
for _ in range(10):
    try:
        with urllib.request.urlopen(url, timeout=2) as response:
            if response.status == 200:
                break
            last_error = "unexpected HTTP status %s" % response.status
    except Exception as exc:
        last_error = str(exc)
    time.sleep(1)
else:
    raise SystemExit("Local homepage HTTP health check failed: %s" % last_error)
PYEOF
    log_ok "Local homepage responds on http://127.0.0.1:${LOCAL_HOMEPAGE_PORT}/"
  fi
}

configure_chromium_policy() {
  log_info "Writing Chromium managed policy..."

  local policy_file="/etc/chromium/policies/managed/kiosk-policy.json"
  local safe_url blocklist_json allowlist_section=""

  safe_url="$(json_escape "$HOMEPAGE_URL")"

  if [[ "$RESTRICT_URLS" == "true" ]]; then
    blocklist_json='    "*"'
    local -a allow_entries=()
    local default_origin entry esc_entry i
    default_origin="$(extract_url_origin "$HOMEPAGE_URL")"
    allow_entries+=("$default_origin")
    if [[ -n "$LOCAL_HOMEPAGE_DIR" ]]; then
      allow_entries+=("http://127.0.0.1:${LOCAL_HOMEPAGE_PORT}/*")
    fi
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

  jq empty "$policy_file" || die "Generated Chromium policy failed JSON validation."
  log_ok "Chromium policy deployed and validated."
}

deploy_kiosk_wrapper() {
  log_info "Deploying gnome-kiosk watchdog, idle-reset wrapper, and boot-time home initializer..."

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

  sh -n "$WRAPPER_BIN" || die "Syntax check failed for ${WRAPPER_BIN}."

  if [[ -f "$LEGACY_TMPFILES_CONF" ]]; then
    rm -f "$LEGACY_TMPFILES_CONF"
    log_info "Removed legacy ${LEGACY_TMPFILES_CONF}."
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

  bash -n "$HOME_INIT_BIN" || die "Syntax check failed for ${HOME_INIT_BIN}."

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

  systemctl daemon-reload >>"$LOG_FILE" 2>&1
  systemctl enable kiosk-home-init.service >>"$LOG_FILE" 2>&1
  systemctl restart kiosk-home-init.service >>"$LOG_FILE" 2>&1
  log_ok "Wrapper and kiosk-home-init.service deployed: ${WRAPPER_BIN} -> ${KIOSK_HOME}/.local/bin/gnome-kiosk-script"
}

configure_sddm() {
  log_info "Configuring SDDM autologin..."

  local autologin_file="/etc/sddm.conf.d/99-autologin.conf"
  local conflicts

  conflicts="$(grep -rln '\[Autologin\]' /etc/sddm.conf /etc/sddm.conf.d/ 2>/dev/null |
    grep -v "^${autologin_file}$" || true)"
  if [[ -n "$conflicts" ]]; then
    log_warn "Other SDDM config(s) also define [Autologin]: $(tr '\n' ' ' <<<"$conflicts")"
  fi

  write_file_atomic "$autologin_file" 0644 root:root <<EOF
[Autologin]
User=${KIOSK_USER}
Session=gnome-kiosk-script-wayland
Relogin=${RELOGIN}
EOF

  systemctl set-default graphical.target >>"$LOG_FILE" 2>&1
  systemctl enable --force sddm.service >>"$LOG_FILE" 2>&1
  log_ok "SDDM autologin configured (Relogin=${RELOGIN})."
}

selinux_tcp_port_type() {
  local port="$1"
  semanage port -l | awk -v wanted="$port" '
    $2 == "tcp" {
      type = $1
      for (i = 3; i <= NF; i++) {
        token = $i
        gsub(/,/, "", token)
        if (token ~ /^[0-9]+-[0-9]+$/) {
          split(token, bounds, "-")
          if (wanted >= bounds[1] && wanted <= bounds[2]) {
            print type
            exit
          }
        } else if (token ~ /^[0-9]+$/ && token == wanted) {
          print type
          exit
        }
      }
    }
  '
}

configure_local_homepage_selinux_port() {
  [[ -n "$LOCAL_HOMEPAGE_DIR" ]] || return 0
  [[ "$CONFIGURE_SELINUX" == "true" && "$SELINUX_NEEDS_REBOOT" != "true" ]] || return 0

  command -v semanage >/dev/null 2>&1 ||
    die "semanage is required to label local homepage TCP port ${LOCAL_HOMEPAGE_PORT}."

  local current_type
  current_type="$(selinux_tcp_port_type "$LOCAL_HOMEPAGE_PORT")"
  if [[ "$current_type" == "http_port_t" ]]; then
    log_info "SELinux TCP port ${LOCAL_HOMEPAGE_PORT} is already labeled http_port_t."
  elif [[ -n "$current_type" ]]; then
    die "Local homepage TCP port ${LOCAL_HOMEPAGE_PORT} is already assigned to SELinux type ${current_type}; choose another port rather than changing an existing service label."
  else
    semanage port -a -t http_port_t -p tcp "$LOCAL_HOMEPAGE_PORT" >>"$LOG_FILE" 2>&1 ||
      die "Unable to label local homepage TCP port ${LOCAL_HOMEPAGE_PORT} as http_port_t."
    log_ok "SELinux TCP port ${LOCAL_HOMEPAGE_PORT} labeled http_port_t."
  fi
}

configure_vt_switch() {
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

configure_selinux() {
  if [[ "$CONFIGURE_SELINUX" != "true" ]]; then
    log_warn "SELinux configuration skipped (--skip-selinux)."
    return 0
  fi

  log_info "Configuring SELinux confinement (xguest_u, mode=${SELINUX_MODE})..."

  local selinux_cfg="/etc/selinux/config"
  local mode="Disabled"

  if command -v getenforce &>/dev/null; then
    mode="$(getenforce)"
  fi

  if [[ -f "$selinux_cfg" ]]; then
    backup_once "$selinux_cfg"
    set_kv_line "$selinux_cfg" "SELINUX" "$SELINUX_MODE"
    set_kv_line "$selinux_cfg" "SELINUXTYPE" "targeted"
  else
    log_warn "${selinux_cfg} not found; unable to persist SELinux mode."
  fi

  if [[ "$mode" == "Disabled" ]]; then
    SELINUX_NEEDS_REBOOT="true"
    touch /.autorelabel
    log_warn "SELinux is disabled in the running kernel. Scheduled /.autorelabel; reboot and re-run this script to apply xguest_u confinement."
    return 0
  fi

  if [[ "$SELINUX_MODE" == "enforcing" && "$mode" != "Enforcing" ]]; then
    setenforce 1
  elif [[ "$SELINUX_MODE" == "permissive" && "$mode" != "Permissive" ]]; then
    setenforce 0
  fi

  semanage user -l | awk 'NR>2 && $1 == "xguest_u" { found=1 } END { exit !found }' ||
    die "SELinux user 'xguest_u' is not available in the active policy."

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
  local active_booleans=()
  local pair bname

  for pair in "${desired_booleans[@]}"; do
    bname="${pair%%=*}"
    if getsebool "$bname" &>/dev/null; then
      active_booleans+=("$pair")
    else
      log_warn "SELinux boolean '${bname}' not present in policy; skipping."
    fi
  done

  if [[ ${#active_booleans[@]} -gt 0 ]]; then
    setsebool -P "${active_booleans[@]}" >>"$LOG_FILE" 2>&1
  fi

  configure_local_homepage_selinux_port

  restorecon -RF \
    "$KIOSK_HOME" \
    "$WRAPPER_BIN" \
    "$HOME_INIT_BIN" \
    "$HOME_INIT_SERVICE" \
    /etc/fstab \
    /etc/chromium/policies/managed \
    /etc/sddm.conf.d >>"$LOG_FILE" 2>&1

  if [[ "$SELINUX_MODE" == "permissive" ]]; then
    log_warn "SELinux set to PERMISSIVE staging mode with xguest_u confinement. After reboot, audit 'ausearch -m avc -ts recent' and re-run with --selinux-mode enforcing."
  else
    log_ok "SELinux enforcing with xguest_u confinement and hardened booleans applied."
  fi
}

configure_ssh_lockdown() {
  log_info "Blocking SSH login for passwordless kiosk user '${KIOSK_USER}'..."

  if [[ -f "$LEGACY_SSH_DENY_DROPIN" ]]; then
    rm -f "$LEGACY_SSH_DENY_DROPIN"
    log_info "Removed legacy ${LEGACY_SSH_DENY_DROPIN}."
  fi

  write_file_atomic "$SSH_DENY_DROPIN" 0644 root:root <<EOF
DenyUsers ${KIOSK_USER}
PermitEmptyPasswords no
EOF

  if [[ "$CONFIGURE_SELINUX" == "true" && "$SELINUX_NEEDS_REBOOT" != "true" ]]; then
    restorecon -F "$SSH_DENY_DROPIN" >>"$LOG_FILE" 2>&1 || true
  fi

  if command -v sshd &>/dev/null && compgen -G '/etc/ssh/ssh_host_*_key' >/dev/null; then
    sshd -t >>"$LOG_FILE" 2>&1 || die "sshd_config validation failed after adding ${SSH_DENY_DROPIN}."
    if systemctl is-active --quiet sshd.service; then
      systemctl reload sshd.service >>"$LOG_FILE" 2>&1
    fi
  fi

  log_ok "SSH explicitly denied for '${KIOSK_USER}' (${SSH_DENY_DROPIN})."
}

configure_remote_mgmt() {
  if [[ -z "$MGMT_PUBKEY" ]]; then
    log_info "Remote management skipped (no --mgmt-pubkey supplied)."
    return 0
  fi

  log_info "Configuring Ansible/Semaphore UI SSH management ('${MGMT_USER}')..."

  if ! id "$MGMT_USER" &>/dev/null; then
    useradd -m -s /bin/bash "$MGMT_USER"
  fi
  passwd -l "$MGMT_USER" >>"$LOG_FILE" 2>&1

  local mgmt_home ssh_dir auth_keys
  mgmt_home="$(getent passwd "$MGMT_USER" | cut -d: -f6)"
  ssh_dir="${mgmt_home}/.ssh"
  auth_keys="${ssh_dir}/authorized_keys"

  install -d -m 0700 -o "$MGMT_USER" -g "$MGMT_USER" "$ssh_dir"
  write_file_atomic "$auth_keys" 0600 "${MGMT_USER}:${MGMT_USER}" <<<"$MGMT_PUBKEY"

  local sudoers_dest="/etc/sudoers.d/90-${MGMT_USER}"
  local sudoers_tmp
  sudoers_tmp="$(mktemp "/etc/sudoers.d/.tmp.XXXXXX")"
  printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$MGMT_USER" >"$sudoers_tmp"
  chmod 0440 "$sudoers_tmp"
  chown root:root "$sudoers_tmp"
  if ! visudo -cf "$sudoers_tmp" >>"$LOG_FILE" 2>&1; then
    rm -f "$sudoers_tmp"
    die "Generated sudoers file failed visudo syntax validation."
  fi
  mv -f "$sudoers_tmp" "$sudoers_dest"

  if [[ -f "$LEGACY_SSH_HARDEN_DROPIN" ]]; then
    rm -f "$LEGACY_SSH_HARDEN_DROPIN"
    log_info "Removed legacy ${LEGACY_SSH_HARDEN_DROPIN}."
  fi

  local allow_users_line="${MGMT_USER}"
  local extra_u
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

  if ! compgen -G '/etc/ssh/ssh_host_*_key' >/dev/null; then
    ssh-keygen -A >>"$LOG_FILE" 2>&1
  fi
  sshd -t >>"$LOG_FILE" 2>&1 || die "sshd_config validation failed."

  if [[ "$CONFIGURE_SELINUX" == "true" && "$SELINUX_NEEDS_REBOOT" != "true" ]]; then
    restorecon -RF "$ssh_dir" "$sudoers_dest" "$SSH_HARDEN_DROPIN" >>"$LOG_FILE" 2>&1
  fi

  systemctl enable --now sshd.service >>"$LOG_FILE" 2>&1
  systemctl reload sshd.service >>"$LOG_FILE" 2>&1

  if [[ -n "$MGMT_CIDR" ]]; then
    log_info "Restricting SSH in firewalld to ${MGMT_CIDR}..."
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
      if [[ -n "$prev_zone" && -n "$prev_rule" && ("$prev_zone" != "$zone" || "$prev_rule" != "$new_rule") ]]; then
        firewall-cmd --permanent --zone="$prev_zone" --remove-rich-rule="$prev_rule" >>"$LOG_FILE" 2>&1 || true
        log_info "Removed stale SSH rich rule from zone '${prev_zone}'."
      fi
    fi

    firewall-cmd --permanent --zone="$zone" --remove-service=ssh >>"$LOG_FILE" 2>&1 || true
    firewall-cmd --permanent --zone="$zone" --add-rich-rule="$new_rule" >>"$LOG_FILE" 2>&1
    firewall-cmd --reload >>"$LOG_FILE" 2>&1

    write_file_atomic "$FW_STATE_FILE" 0640 root:root <<EOF
${zone}
${new_rule}
EOF
    log_ok "firewalld locked SSH to ${MGMT_CIDR} (family=${family}, zone=${zone})."
  fi

  log_ok "Ansible SSH management configured for '${MGMT_USER}'."
}

configure_grub() {
  if [[ "$CONFIGURE_GRUB" != "true" ]]; then
    log_warn "GRUB2 configuration skipped (--skip-grub)."
    return 0
  fi

  local grub_default="/etc/default/grub"
  if [[ ! -f "$grub_default" ]]; then
    log_warn "${grub_default} not found; skipping GRUB2 configuration."
    return 0
  fi

  log_info "Configuring GRUB2 instant hidden boot..."
  backup_once "$grub_default"
  set_kv_line "$grub_default" "GRUB_TIMEOUT" "0"
  set_kv_line "$grub_default" "GRUB_TIMEOUT_STYLE" "hidden"
  grub2-mkconfig -o /boot/grub2/grub.cfg >>"$LOG_FILE" 2>&1
  log_ok "GRUB2 updated."
}

# Verification

_check_sebool() {
  local name="$1"
  local expected="$2"
  getsebool "$name" 2>/dev/null | grep -q "${expected}$"
}

_check_login_seuser() {
  local user="$1"
  local seuser="$2"
  semanage login -l 2>/dev/null |
    awk -v u="$user" -v s="$seuser" 'NR>2 && $1==u && $2==s {found=1} END {exit !found}'
}

_check_kiosk_passwordless() {
  [[ "$(passwd -S "$KIOSK_USER" 2>/dev/null | awk '{print $2}')" == "NP" ]]
}

_check_without_nullok() {
  authselect current 2>/dev/null |
    awk '$1 == "-" && $2 == "without-nullok" { found=1 } END { exit !found }'
}

_check_no_wheel() {
  ! id -nG "$KIOSK_USER" 2>/dev/null | tr ' ' '\n' | grep -Fxq "wheel"
}

_check_tmpfs_mounted() {
  [[ "$(findmnt -n -o FSTYPE --target "$KIOSK_HOME" 2>/dev/null)" == "tmpfs" &&
  "$(findmnt -n -o TARGET --target "$KIOSK_HOME" 2>/dev/null)" == "$KIOSK_HOME" ]]
}

_check_fstab_tmpfs() {
  awk -v mp="$KIOSK_HOME" '!/^[[:space:]]*#/ && $2 == mp && $3 == "tmpfs" {found=1} END {exit !found}' /etc/fstab
}

_check_wrapper_perms() {
  local link_path="${KIOSK_HOME}/.local/bin/gnome-kiosk-script"
  [[ -x "$WRAPPER_BIN" &&
    "$(stat -c '%U' "$WRAPPER_BIN")" == "root" &&
    -L "$link_path" &&
    "$(readlink -f "$link_path")" == "$WRAPPER_BIN" ]]
}

_check_wrapper_label() {
  [[ "$(stat -c %C "$WRAPPER_BIN" 2>/dev/null)" == *:bin_t:* ]]
}

_check_ssh_deny() {
  grep -Fxq "DenyUsers ${KIOSK_USER}" "$SSH_DENY_DROPIN" &&
    grep -Fxq "PermitEmptyPasswords no" "$SSH_DENY_DROPIN"
}

_check_sshd_list_contains() {
  local directive="$1"
  local target="$2"
  sshd -T 2>/dev/null |
    awk -v dir="$directive" -v u="$target" '
        $1 == dir {
          for (i = 2; i <= NF; i++) {
            if ($i == u) { found = 1 }
          }
        }
        END { exit !found }
      '
}

_check_sshd_effective_deny() {
  _check_sshd_list_contains "denyusers" "$KIOSK_USER" &&
    sshd -T 2>/dev/null | grep -Fxq "permitemptypasswords no"
}

_check_sshd_effective_hardening() {
  local cfg extra_u
  cfg="$(sshd -T 2>/dev/null)" || return 1
  grep -Fxq "permitrootlogin no" <<<"$cfg" &&
    grep -Fxq "passwordauthentication no" <<<"$cfg" &&
    grep -Fxq "permitemptypasswords no" <<<"$cfg" &&
    grep -Fxq "kbdinteractiveauthentication no" <<<"$cfg" &&
    _check_sshd_list_contains "allowusers" "$MGMT_USER" ||
    return 1
  for extra_u in "${EXTRA_SSH_USERS[@]}"; do
    _check_sshd_list_contains "allowusers" "$extra_u" || return 1
  done
}

_check_selinux_http_port() {
  [[ "$(selinux_tcp_port_type "$LOCAL_HOMEPAGE_PORT")" == "http_port_t" ]]
}

_check_local_homepage_http() {
  python3 - "$LOCAL_HOMEPAGE_PORT" <<'PYEOF'
import sys
import urllib.request
try:
    with urllib.request.urlopen("http://127.0.0.1:%s/" % sys.argv[1], timeout=3) as response:
        raise SystemExit(0 if response.status == 200 else 1)
except Exception:
    raise SystemExit(1)
PYEOF
}

_check_local_homepage_service_unit() {
  [[ -f "$LOCAL_HOMEPAGE_SERVICE" && -f "$LOCAL_HOMEPAGE_BIN" &&
    "$(stat -c '%U' "$LOCAL_HOMEPAGE_SERVICE")" == "root" &&
    "$(stat -c '%U' "$LOCAL_HOMEPAGE_BIN")" == "root" ]] || return 1
  grep -Fxq "User=${LOCAL_HOMEPAGE_USER}" "$LOCAL_HOMEPAGE_SERVICE" &&
    grep -Fxq "Group=$(id -gn "$LOCAL_HOMEPAGE_USER")" "$LOCAL_HOMEPAGE_SERVICE" &&
    grep -Fxq "ProtectSystem=strict" "$LOCAL_HOMEPAGE_SERVICE" &&
    grep -Fxq "ProtectHome=read-only" "$LOCAL_HOMEPAGE_SERVICE" &&
    grep -Fxq "NoNewPrivileges=yes" "$LOCAL_HOMEPAGE_SERVICE" &&
    grep -Fxq "CapabilityBoundingSet=" "$LOCAL_HOMEPAGE_SERVICE"
}

_check_local_homepage_removed() {
  [[ ! -e "$LOCAL_HOMEPAGE_SERVICE" && ! -e "$LOCAL_HOMEPAGE_BIN" ]] &&
    ! systemctl is-active --quiet kiosk-local-homepage.service
}

_check_selinux_mode() {
  local actual expected
  actual="$(getenforce 2>/dev/null)"
  if [[ "$SELINUX_MODE" == "permissive" ]]; then
    expected="Permissive"
  else
    expected="Enforcing"
  fi
  [[ "$actual" == "$expected" ]]
}

verify_setup() {
  log_info "Running verification checks..."
  local failures=0

  check() {
    local desc="$1"
    shift
    if "$@" &>/dev/null; then
      log_ok "VERIFY: ${desc}"
    else
      log_err "VERIFY FAILED: ${desc}"
      failures=$((failures + 1))
    fi
  }

  check "chromium-browser binary present" command -v chromium-browser
  check "gnome-kiosk Wayland session present" test -f /usr/share/wayland-sessions/gnome-kiosk-script-wayland.desktop
  check "kiosk user '${KIOSK_USER}' exists" id "$KIOSK_USER"
  check "kiosk user '${KIOSK_USER}' passwordless (NP)" _check_kiosk_passwordless
  if command -v authselect &>/dev/null; then
    check "PAM without-nullok enabled (blocks blank-password TTY login)" _check_without_nullok
  fi
  check "kiosk user '${KIOSK_USER}' not in wheel group" _check_no_wheel
  check "SSH deny drop-in configured (${SSH_DENY_DROPIN})" _check_ssh_deny
  if command -v sshd &>/dev/null && compgen -G '/etc/ssh/ssh_host_*_key' >/dev/null; then
    check "sshd effective config denies '${KIOSK_USER}' & empty passwords" _check_sshd_effective_deny
  fi

  if [[ "$CONFIGURE_TMPFS_HOME" == "true" ]]; then
    check "${KIOSK_HOME} mounted as tmpfs" _check_tmpfs_mounted
    check "/etc/fstab contains tmpfs entry for ${KIOSK_HOME}" _check_fstab_tmpfs
  else
    check "/etc/fstab has no tmpfs entry for ${KIOSK_HOME}" bash -c '! awk -v mp="$1" '\''!/^[[:space:]]*#/ && $2 == mp && $3 == "tmpfs" {found=1} END {exit !found}'\'' /etc/fstab' _ "$KIOSK_HOME"
  fi

  check "kiosk-home-init script executable" test -x "$HOME_INIT_BIN"
  check "kiosk-home-init.service enabled" systemctl is-enabled kiosk-home-init.service
  check "Chromium policy JSON valid" jq empty /etc/chromium/policies/managed/kiosk-policy.json
  check "gnome-kiosk-script root-owned & symlinked" _check_wrapper_perms
  check "SDDM autologin configured" grep -q "^Session=gnome-kiosk-script-wayland$" /etc/sddm.conf.d/99-autologin.conf
  check "SDDM Relogin=${RELOGIN} configured" grep -q "^Relogin=${RELOGIN}$" /etc/sddm.conf.d/99-autologin.conf
  check "sddm.service enabled" systemctl is-enabled sddm.service
  check "gnome-kiosk VT switching drop-in present" grep -q -- "--enable-vt-switch" /etc/systemd/user/org.gnome.Kiosk@wayland.service.d/vt-switch.conf

  if [[ "$CONFIGURE_SELINUX" == "true" && "$SELINUX_NEEDS_REBOOT" != "true" ]]; then
    check "SELinux mode is ${SELINUX_MODE}" _check_selinux_mode
    check "'${KIOSK_USER}' mapped to xguest_u" _check_login_seuser "$KIOSK_USER" "xguest_u"
    check "xguest_connect_network=on" _check_sebool "xguest_connect_network" "on"
    check "xguest_mount_media=off" _check_sebool "xguest_mount_media" "off"
    if getsebool xguest_exec_content &>/dev/null; then
      check "xguest_exec_content=off" _check_sebool "xguest_exec_content" "off"
    fi
    if getsebool xguest_use_bluetooth &>/dev/null; then
      check "xguest_use_bluetooth=off" _check_sebool "xguest_use_bluetooth" "off"
    fi
    check "gnome-kiosk-script labeled bin_t" _check_wrapper_label
  fi

  if [[ -n "$MGMT_PUBKEY" ]]; then
    check "mgmt user '${MGMT_USER}' exists" id "$MGMT_USER"
    check "sshd config valid" sshd -t
    check "sshd effective hardening (no root/password, AllowUsers ${MGMT_USER})" _check_sshd_effective_hardening
    check "sshd.service active" systemctl is-active sshd.service
  fi

  if [[ -n "$LOCAL_HOMEPAGE_DIR" ]]; then
    check "local homepage service unit is root-owned and hardened" _check_local_homepage_service_unit
    if [[ "$SELINUX_NEEDS_REBOOT" != "true" ]]; then
      check "kiosk-local-homepage.service active" systemctl is-active kiosk-local-homepage.service
      check "local homepage returns HTTP 200 on loopback" _check_local_homepage_http
      if [[ "$CONFIGURE_SELINUX" == "true" ]]; then
        check "local homepage TCP port labeled http_port_t" _check_selinux_http_port
      fi
    fi
  elif [[ "$DISABLE_LOCAL_HOMEPAGE" == "true" ]]; then
    check "previous local homepage service removed" _check_local_homepage_removed
  fi

  if [[ "$CONFIGURE_GRUB" == "true" && -f /etc/default/grub ]]; then
    check "GRUB_TIMEOUT=0" grep -q '^GRUB_TIMEOUT=0$' /etc/default/grub
  fi

  [[ $failures -eq 0 ]] || die "${failures} verification check(s) failed. Inspect ${LOG_FILE}."
  log_ok "All checks passed. Reboot to enter kiosk session (full log: ${LOG_FILE})."
}

# Main

main() {
  parse_args "$@"
  preflight
  install_packages
  configure_kiosk_user
  configure_tmpfs_home
  configure_chromium_policy
  deploy_kiosk_wrapper
  configure_sddm
  configure_vt_switch
  configure_selinux
  configure_local_homepage
  configure_ssh_lockdown
  configure_remote_mgmt
  configure_grub
  verify_setup
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

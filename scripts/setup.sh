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

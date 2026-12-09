#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SETUP_SCRIPT="${ROOT_DIR}/scripts/setup.sh"

bash -n "$SETUP_SCRIPT"
# shellcheck disable=SC1090
source "$SETUP_SCRIPT"

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

assert_valid() {
  local label="$1"; shift
  "$@" || fail "$label (expected valid)"
  pass "$label"
}

assert_invalid() {
  local label="$1"; shift
  if "$@"; then
    fail "$label (expected invalid)"
  fi
  pass "$label"
}

assert_valid 'valid IPv4 address' validate_ipv4_address '192.0.2.25'
assert_invalid 'ambiguous zero-padded IPv4 octet' validate_ipv4_address '192.000.2.025'
assert_invalid 'IPv4 octet out of range' validate_ipv4_address '192.0.2.256'
assert_valid 'valid compressed IPv6 address' validate_ipv6_address '2001:db8::1'
assert_valid 'valid all-zero IPv6 address' validate_ipv6_address '::'
assert_valid 'valid IPv4-mapped IPv6 address' validate_ipv6_address '::ffff:192.0.2.1'
assert_invalid 'invalid triple-colon IPv6 address' validate_ipv6_address '2001:::1'
assert_invalid 'too many IPv6 groups' validate_ipv6_address '1:2:3:4:5:6:7:8:9'
assert_valid 'valid IPv4 CIDR' validate_cidr '192.0.2.0/24'
assert_valid 'valid IPv6 CIDR' validate_cidr '2001:db8::/32'
assert_valid 'valid IPv4-mapped IPv6 CIDR' validate_cidr '::ffff:192.0.2.1/128'
assert_invalid 'IPv4 CIDR prefix out of range' validate_cidr '192.0.2.0/33'
assert_invalid 'IPv6 CIDR prefix out of range' validate_cidr '2001:db8::/129'
assert_invalid 'ambiguous zero-padded CIDR prefix' validate_cidr '192.0.2.0/024'
assert_invalid 'malformed IPv6 CIDR' validate_cidr '2001:db8::1::/64'

if (validate_regular_login_account root Kiosk) >/dev/null 2>&1; then
  fail 'root account rejected for kiosk use'
fi
pass 'root account rejected for kiosk use'

passwd() { printf 'someone %s 2024-01-01 0 99999 7 -1\n' "$STUB_PASSWD_STATE"; }
STUB_PASSWD_STATE=PS
assert_valid 'account with a usable password is detected' account_has_password someone
STUB_PASSWD_STATE=NP
assert_invalid 'passwordless account is not flagged' account_has_password someone
STUB_PASSWD_STATE=L
assert_invalid 'locked account is not flagged' account_has_password someone
unset -f passwd

assert_valid 'ed25519 public key with comment' validate_ssh_public_key 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl admin@example'
assert_valid 'ed25519 public key without comment' validate_ssh_public_key 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'
assert_invalid 'two keys on separate lines' validate_ssh_public_key $'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl a\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl b'
assert_invalid 'authorized_keys option prefix' validate_ssh_public_key 'command="id" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'
assert_invalid 'unknown key type' validate_ssh_public_key 'ssh-foo AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'
assert_invalid 'empty public key' validate_ssh_public_key ''

printf 'All setup validation tests passed.\n'

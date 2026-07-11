#!/usr/bin/env bash
set -Eeuo pipefail

# setup-root-ssh-key-login.sh
# Install a public key for root SSH login and disable SSH password login.
#
# Important design note:
# OpenSSH uses the first obtained value for many global options.
# On Debian/Ubuntu, /etc/ssh/sshd_config often has:
#   Include /etc/ssh/sshd_config.d/*.conf
# near the top. If /etc/ssh/sshd_config.d/50-cloud-init.conf says
# PasswordAuthentication yes, a later 99-*.conf saying "no" may NOT override it.
# This script therefore writes an early 00-*.conf and verifies with `sshd -T`.
#
# Usage:
#   bash setup-root-ssh-key-login.sh
#   PUBKEY_URL=https://example.com/id_ed25519.pub bash setup-root-ssh-key-login.sh
#   PUBKEY='ssh-ed25519 AAAA... comment' bash setup-root-ssh-key-login.sh
#   DRY_RUN=1 bash setup-root-ssh-key-login.sh

PUBKEY_URL="${PUBKEY_URL:-https://github.com/a9086/xianyudadiaodesirenjiaoben/releases/download/v0.2.0/cs.pub}"
TARGET_USER="${TARGET_USER:-root}"
DROPIN_NAME="${DROPIN_NAME:-00-root-key-login.conf}"
DRY_RUN="${DRY_RUN:-0}"

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

run() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '[DRY_RUN] '
    printf '%q ' "$@"
    printf '\n'
  else
    "$@"
  fi
}

need_root() {
  [ "$(id -u)" -eq 0 ] || fail "Please run as root, or use: sudo bash $0"
}

backup_file() {
  local file="$1"
  [ -e "$file" ] || return 0
  local backup="${file}.bak.$(date +%F-%H%M%S)"
  run cp -a "$file" "$backup"
  ok "Backup created: $backup"
}

detect_os() {
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    ok "Detected OS: ${PRETTY_NAME:-unknown}, ID=${ID:-unknown}, ID_LIKE=${ID_LIKE:-unknown}"
  else
    warn "No /etc/os-release found; continuing with generic Linux logic"
  fi
}

find_sshd() {
  SSHD_BIN="$(command -v sshd || true)"
  if [ -z "${SSHD_BIN:-}" ] && [ -x /usr/sbin/sshd ]; then
    SSHD_BIN="/usr/sbin/sshd"
  fi
  [ -n "${SSHD_BIN:-}" ] || fail "sshd not found. Please install openssh-server first."
  ok "Found sshd: $SSHD_BIN"

  SSHD_CONFIG="/etc/ssh/sshd_config"
  [ -f "$SSHD_CONFIG" ] || fail "SSH main config not found: $SSHD_CONFIG"
  ok "Found SSH main config: $SSHD_CONFIG"

  SSHD_DIR="/etc/ssh/sshd_config.d"
  run mkdir -p "$SSHD_DIR"
}

find_service() {
  SSH_SERVICE=""
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl list-unit-files ssh.service >/dev/null 2>&1; then
      SSH_SERVICE="ssh"
    elif systemctl list-unit-files sshd.service >/dev/null 2>&1; then
      SSH_SERVICE="sshd"
    fi
  fi
}

reload_ssh() {
  if [ -n "${SSH_SERVICE:-}" ]; then
    run systemctl reload "$SSH_SERVICE" || run systemctl restart "$SSH_SERVICE"
  elif command -v service >/dev/null 2>&1; then
    run service ssh reload || run service sshd reload || run service ssh restart || run service sshd restart
  else
    warn "No supported service manager found. Please reload SSH manually."
  fi
}

get_user_home() {
  USER_HOME="$(getent passwd "$TARGET_USER" | awk -F: '{print $6}')"
  [ -n "$USER_HOME" ] || fail "User not found: $TARGET_USER"
  ok "Target user: $TARGET_USER, home=$USER_HOME"
}

effective_value() {
  local key="$1"
  "$SSHD_BIN" -T 2>/dev/null | awk -v k="$(printf '%s' "$key" | tr 'A-Z' 'a-z')" '$1 == k {print $2; exit}'
}

validate_pubkey_line() {
  local line="$1"
  printf '%s\n' "$line" | grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)[[:space:]][A-Za-z0-9+/=]+([[:space:]].*)?$'
}

load_pubkey() {
  local tmp
  tmp="$(mktemp)"
  trap 'rm -f "$tmp"' EXIT

  if [ -n "${PUBKEY:-}" ]; then
    printf '%s\n' "$PUBKEY" > "$tmp"
    ok "Using public key from PUBKEY environment variable"
  else
    log "Downloading public key: $PUBKEY_URL"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "$PUBKEY_URL" -o "$tmp" || fail "Failed to download public key: $PUBKEY_URL"
    elif command -v wget >/dev/null 2>&1; then
      wget -qO "$tmp" "$PUBKEY_URL" || fail "Failed to download public key: $PUBKEY_URL"
    else
      fail "Neither curl nor wget is available"
    fi
    ok "Downloaded public key"
  fi

  PUBKEY_LINE="$(grep -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-|sk-)' "$tmp" | head -n 1 || true)"
  if [ -z "$PUBKEY_LINE" ]; then
    warn "First 5 lines of downloaded content:"
    sed -n '1,5p' "$tmp" >&2 || true
    fail "No valid SSH public key line found"
  fi
  validate_pubkey_line "$PUBKEY_LINE" || fail "Invalid SSH public key line: $PUBKEY_LINE"
}

authorized_keys_path() {
  local ak first
  ak="$(effective_value authorizedkeysfile || true)"
  [ -n "$ak" ] || ak=".ssh/authorized_keys .ssh/authorized_keys2"
  ok "Effective AuthorizedKeysFile: $ak"

  first="$(printf '%s\n' "$ak" | awk '{print $1}')"
  case "$first" in
    /*) AUTH_KEYS="$first" ;;
    *)  AUTH_KEYS="$USER_HOME/$first" ;;
  esac
  ok "Will use authorized_keys file: $AUTH_KEYS"
}

install_pubkey() {
  warn "Do NOT close this SSH session. Open another terminal to test key login after this script finishes."

  local ssh_dir
  ssh_dir="$(dirname "$AUTH_KEYS")"
  log "Creating and fixing authorized_keys permissions"
  run mkdir -p "$ssh_dir"
  run touch "$AUTH_KEYS"
  run chown -R "$TARGET_USER:$TARGET_USER" "$ssh_dir"
  run chmod 700 "$ssh_dir"
  run chmod 600 "$AUTH_KEYS"
  ok "authorized_keys permissions are ready"

  log "Installing public key into $AUTH_KEYS"
  if grep -qxF "$PUBKEY_LINE" "$AUTH_KEYS" 2>/dev/null; then
    ok "Public key already exists; not adding duplicate"
  else
    if [ "$DRY_RUN" = "1" ]; then
      printf '[DRY_RUN] append public key to %s\n' "$AUTH_KEYS"
    else
      printf '%s\n' "$PUBKEY_LINE" >> "$AUTH_KEYS"
    fi
    ok "Public key added"
  fi
}

show_current_effective() {
  log "Current effective SSH settings from sshd -T:"
  "$SSHD_BIN" -T | grep -Ei '^(permitrootlogin|pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|authorizedkeysfile) ' || true
}

show_config_refs() {
  log "Relevant config lines:"
  grep -RniE '^[[:space:]]*(Include|PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|PermitRootLogin|PubkeyAuthentication|AuthorizedKeysFile)\b' \
    "$SSHD_CONFIG" "$SSHD_DIR" 2>/dev/null || true
}

ensure_dropin_include() {
  if grep -Eqi '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf\b' "$SSHD_CONFIG"; then
    ok "Main config already includes /etc/ssh/sshd_config.d/*.conf"
    return 0
  fi

  warn "Main config does not include /etc/ssh/sshd_config.d/*.conf; adding Include at the top"
  backup_file "$SSHD_CONFIG"
  if [ "$DRY_RUN" = "1" ]; then
    printf '[DRY_RUN] prepend Include to %s\n' "$SSHD_CONFIG"
  else
    local tmp
    tmp="$(mktemp)"
    {
      printf 'Include /etc/ssh/sshd_config.d/*.conf\n'
      cat "$SSHD_CONFIG"
    } > "$tmp"
    cat "$tmp" > "$SSHD_CONFIG"
    rm -f "$tmp"
  fi
}

write_policy_dropin() {
  POLICY_FILE="$SSHD_DIR/$DROPIN_NAME"
  log "Writing early SSH policy drop-in: $POLICY_FILE"
  [ -e "$POLICY_FILE" ] && backup_file "$POLICY_FILE"

  if [ "$DRY_RUN" = "1" ]; then
    printf '[DRY_RUN] write %s\n' "$POLICY_FILE"
  else
    cat > "$POLICY_FILE" <<'EOF'
# Managed by setup-root-ssh-key-login.sh
# OpenSSH uses the first obtained value for many global options.
# This file is intentionally named 00-* so it is read before cloud-init files.
PermitRootLogin prohibit-password
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
EOF
    chmod 644 "$POLICY_FILE"
    chown root:root "$POLICY_FILE"
  fi
  ok "SSH policy drop-in written"
}

syntax_check() {
  log "Checking sshd config syntax"
  "$SSHD_BIN" -t || fail "sshd config syntax check failed; SSH was not reloaded"
  ok "sshd config syntax is OK"
}

verify_effective() {
  log "Verifying effective SSH settings"
  local prl pka pa kia
  prl="$(effective_value permitrootlogin || true)"
  pka="$(effective_value pubkeyauthentication || true)"
  pa="$(effective_value passwordauthentication || true)"
  kia="$(effective_value kbdinteractiveauthentication || true)"

  [ "$pka" = "yes" ] || fail "PubkeyAuthentication is not yes; current=$pka"

  if [ "$pa" != "no" ]; then
    show_current_effective
    show_config_refs
    fail "PasswordAuthentication is not no; current=$pa. Check the earliest matching config line above."
  fi

  [ "$kia" = "no" ] || fail "KbdInteractiveAuthentication is not no; current=$kia"

  case "$prl" in
    prohibit-password|without-password|forced-commands-only)
      ok "PermitRootLogin=$prl; root password login is disabled and key login is allowed"
      ;;
    yes)
      fail "PermitRootLogin is still yes; root password login may still be possible"
      ;;
    no)
      fail "PermitRootLogin is no; root key login would also be disabled"
      ;;
    *)
      warn "PermitRootLogin=$prl; please review manually"
      ;;
  esac

  ok "Verification passed: root key login is configured and SSH password login is disabled"
}

main() {
  need_root
  detect_os
  find_sshd
  find_service
  get_user_home
  authorized_keys_path
  load_pubkey
  install_pubkey

  show_current_effective
  show_config_refs

  log "Backing up SSH main config"
  backup_file "$SSHD_CONFIG"

  ensure_dropin_include
  write_policy_dropin
  syntax_check

  log "Reloading SSH service"
  reload_ssh
  ok "SSH service reloaded/restarted"

  verify_effective

  printf '\n'
  ok "Done. Keep this session open, then test from another terminal: ssh %s@YOUR_SERVER_IP\n" "$TARGET_USER"
}

main "$@"

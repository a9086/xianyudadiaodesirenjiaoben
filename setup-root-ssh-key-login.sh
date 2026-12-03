#!/usr/bin/env bash
# Configure root SSH public-key login and disable root password login.
# Compatible with Linux systems that use Bash and OpenSSH server.
set -Eeuo pipefail
umask 077

PUBLIC_KEY_URL="${PUBLIC_KEY_URL:-https://github.com/a9086/xianyudadiaodesirenjiaoben/releases/download/v0.2.0/cs.pub}"
SSH_USER="${SSH_USER:-root}"
SSHD_CONFIG="${SSHD_CONFIG:-/etc/ssh/sshd_config}"
MANAGED_MARKER="# BEGIN setup-root-ssh-key-login managed block"
MANAGED_END="# END setup-root-ssh-key-login managed block"

log(){ printf '[INFO] %s\n' "$*"; }
ok(){ printf '[ OK ] %s\n' "$*"; }
warn(){ printf '[WARN] %s\n' "$*" >&2; }
die(){ printf '[FAIL] %s\n' "$*" >&2; exit 1; }

TMP_KEY=""
BACKUP_CONFIG=""
BACKUP_DROPIN=""
DROPIN_FILE=""
DROPIN_CREATED=0
CONFIG_CHANGED=0

cleanup() {
  [[ -n "$TMP_KEY" && -f "$TMP_KEY" ]] && rm -f "$TMP_KEY"
}
trap cleanup EXIT

rollback() {
  warn "正在尝试恢复 SSH 配置..."
  if [[ -n "$BACKUP_CONFIG" && -f "$BACKUP_CONFIG" ]]; then
    cp -a "$BACKUP_CONFIG" "$SSHD_CONFIG"
  fi
  if [[ -n "$DROPIN_FILE" ]]; then
    if [[ -n "$BACKUP_DROPIN" && -f "$BACKUP_DROPIN" ]]; then
      cp -a "$BACKUP_DROPIN" "$DROPIN_FILE"
    elif [[ "$DROPIN_CREATED" -eq 1 ]]; then
      rm -f "$DROPIN_FILE"
    fi
  fi
  ok "配置回滚操作已完成（如有备份文件，请保留备份以便排查）"
}

need_root() {
  [[ "$(id -u)" -eq 0 ]] || die "请使用 root 执行：sudo bash $0"
  [[ -r /etc/os-release ]] && . /etc/os-release || true
  log "系统：${PRETTY_NAME:-Linux}"
}

find_sshd() {
  local p
  for p in "$(command -v sshd 2>/dev/null || true)" \
           /usr/sbin/sshd /usr/local/sbin/sshd /sbin/sshd; do
    if [[ -n "$p" && -x "$p" ]]; then SSHD_BIN="$p"; break; fi
  done
  [[ -n "${SSHD_BIN:-}" ]] || die "未找到 sshd。请先安装 OpenSSH Server。"
  ok "sshd：$SSHD_BIN"
}

check_target_user() {
  getent passwd "$SSH_USER" >/dev/null 2>&1 || die "用户不存在：$SSH_USER"
  USER_HOME="$(getent passwd "$SSH_USER" | awk -F: 'NR==1 {print $6}')"
  USER_UID="$(id -u "$SSH_USER")"
  USER_GROUP="$(id -gn "$SSH_USER")"
  [[ -n "$USER_HOME" && -d "$USER_HOME" ]] || die "用户 home 目录不存在：$USER_HOME"
}

resolve_authorized_keys() {
  local paths first
  paths="$("$SSHD_BIN" -T -C "user=$SSH_USER,host=localhost,addr=127.0.0.1" 2>/dev/null |
    awk 'tolower($1)=="authorizedkeysfile" {for(i=2;i<=NF;i++) print $i}')"
  [[ -n "$paths" ]] || die "无法读取 AuthorizedKeysFile；请检查 sshd 配置。"
  first="$(printf '%s\n' "$paths" | awk 'NR==1 {print $1}')"
  [[ "$first" != "none" ]] || die "AuthorizedKeysFile 被设置为 none，无法安装公钥。"
  first="${first//%h/$USER_HOME}"
  first="${first//%u/$SSH_USER}"
  first="${first//%U/$USER_UID}"
  if [[ "$first" = /* ]]; then
    AUTHORIZED_KEYS="$first"
  else
    AUTHORIZED_KEYS="$USER_HOME/$first"
  fi
  AUTHORIZED_KEYS_DIR="$(dirname "$AUTHORIZED_KEYS")"
  ok "公钥文件：$AUTHORIZED_KEYS"
}

prepare_key_file() {
  install -d -m 700 "$AUTHORIZED_KEYS_DIR"
  chown "$SSH_USER:$USER_GROUP" "$AUTHORIZED_KEYS_DIR"
  if [[ ! -e "$AUTHORIZED_KEYS" ]]; then
    install -m 600 /dev/null "$AUTHORIZED_KEYS"
  fi
  chown "$SSH_USER:$USER_GROUP" "$AUTHORIZED_KEYS"
  chmod 600 "$AUTHORIZED_KEYS"
}

download_key() {
  TMP_KEY="$(mktemp)"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 15 --max-time 90 --retry 3 "$PUBLIC_KEY_URL" -o "$TMP_KEY"
  elif command -v wget >/dev/null 2>&1; then
    wget -q --timeout=15 --tries=3 -O "$TMP_KEY" "$PUBLIC_KEY_URL"
  elif command -v fetch >/dev/null 2>&1; then
    fetch -q -o "$TMP_KEY" "$PUBLIC_KEY_URL"
  else
    die "缺少 curl、wget 或 fetch，无法下载公钥。"
  fi
  sed -i 's/\r$//' "$TMP_KEY"
  [[ -s "$TMP_KEY" ]] || die "公钥文件为空。"
  command -v ssh-keygen >/dev/null 2>&1 || die "缺少 ssh-keygen，请安装 OpenSSH 客户端工具。"
  ssh-keygen -l -f "$TMP_KEY" >/dev/null 2>&1 || die "下载内容不是有效 SSH 公钥。"
  KEY_LINE="$(awk 'NF && $1 !~ /^#/ {print; exit}' "$TMP_KEY")"
  [[ -n "$KEY_LINE" ]] || die "公钥文件中没有有效内容。"
}

install_key() {
  if grep -qxF -- "$KEY_LINE" "$AUTHORIZED_KEYS"; then
    ok "公钥已存在，跳过重复写入。"
  else
    printf '%s\n' "$KEY_LINE" >> "$AUTHORIZED_KEYS"
    ok "公钥已添加。"
  fi
  chown "$SSH_USER:$USER_GROUP" "$AUTHORIZED_KEYS"
  chmod 600 "$AUTHORIZED_KEYS"
}

backup_config() {
  [[ -f "$SSHD_CONFIG" ]] || die "找不到 SSH 配置文件：$SSHD_CONFIG"
  BACKUP_CONFIG="${SSHD_CONFIG}.bak.$(date +%Y%m%d-%H%M%S)"
  cp -a "$SSHD_CONFIG" "$BACKUP_CONFIG"
  ok "主配置备份：$BACKUP_CONFIG"
}

write_policy() {
  local policy tmp="" include_line="" dropin_dir=""
  policy="$MANAGED_MARKER
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin prohibit-password
$MANAGED_END"

  # Use the standard OpenSSH drop-in directory only when the main config
  # explicitly includes its *.conf files. The effective settings are checked
  # afterward; if another earlier directive wins, the script rolls back.
  include_line="$(grep -E '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf([[:space:]]|$)' "$SSHD_CONFIG" | head -n1 || true)"
  dropin_dir="/etc/ssh/sshd_config.d"

  if [[ -n "$include_line" ]]; then
    install -d -m 755 "$dropin_dir"
    DROPIN_FILE="$dropin_dir/00-root-key-login.conf"
    if [[ -e "$DROPIN_FILE" ]]; then
      BACKUP_DROPIN="${DROPIN_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
      cp -a "$DROPIN_FILE" "$BACKUP_DROPIN"
      ok "原 drop-in 配置备份：$BACKUP_DROPIN"
    else
      DROPIN_CREATED=1
    fi
    printf '%s\n' "$policy" > "$DROPIN_FILE"
    chmod 644 "$DROPIN_FILE"
    log "已写入：$DROPIN_FILE"
  else
    # Put the managed global policy before all existing directives/includes.
    # This avoids OpenSSH's first-obtained-value behavior.
    tmp="$(mktemp)"
    awk -v s="$MANAGED_MARKER" -v e="$MANAGED_END" '
      $0==s {skip=1; next}
      $0==e {skip=0; next}
      !skip {print}
    ' "$SSHD_CONFIG" > "$tmp"
    {
      printf '%s\n' "$policy"
      cat "$tmp"
    } > "${tmp}.new"
    cat "${tmp}.new" > "$SSHD_CONFIG"
    rm -f "$tmp" "${tmp}.new"
    CONFIG_CHANGED=1
    log "已在主配置文件开头写入策略。"
  fi
}

verify_policy() {
  local effective
  "$SSHD_BIN" -t -f "$SSHD_CONFIG"
  effective="$("$SSHD_BIN" -T -f "$SSHD_CONFIG" -C "user=$SSH_USER,host=localhost,addr=127.0.0.1")"
  printf '%s\n' "$effective" | grep -qi '^pubkeyauthentication yes$' ||
    die "验证失败：PubkeyAuthentication 未生效。"
  printf '%s\n' "$effective" | grep -qi '^passwordauthentication no$' ||
    die "验证失败：PasswordAuthentication 未生效。"
  printf '%s\n' "$effective" | grep -qi '^permitrootlogin prohibit-password$' ||
    printf '%s\n' "$effective" | grep -qi '^permitrootlogin without-password$' ||
    die "验证失败：PermitRootLogin 未生效为 prohibit-password。"
  printf '%s\n' "$effective" | grep -qi '^kbdinteractiveauthentication no$' ||
    warn "当前 OpenSSH 未确认 KbdInteractiveAuthentication=no，请检查版本及最终配置。"
  ok "sshd 语法及有效策略验证通过。"
}

restart_ssh() {
  # Prefer reload to avoid dropping existing sessions.
  if command -v systemctl >/dev/null 2>&1; then
    local unit
    for unit in ssh.service sshd.service; do
      if systemctl cat "$unit" >/dev/null 2>&1; then
        systemctl reload "$unit" 2>/dev/null || systemctl restart "$unit"
        return
      fi
    done
  fi
  if command -v rc-service >/dev/null 2>&1; then
    rc-service sshd reload 2>/dev/null || rc-service sshd restart
    return
  fi
  if command -v service >/dev/null 2>&1; then
    service ssh reload 2>/dev/null || service ssh restart 2>/dev/null ||
      service sshd reload 2>/dev/null || service sshd restart
    return
  fi
  die "无法识别 SSH 服务管理方式；配置已写入但未重载，请手动重载 ssh/sshd。"
}

main() {
  need_root
  find_sshd
  check_target_user
  [[ "$SSH_USER" == "root" ]] || warn "目标用户不是 root；脚本仍会关闭该用户的密码认证策略。"
  resolve_authorized_keys
  prepare_key_file
  download_key
  install_key
  backup_config

  if ! write_policy; then
    rollback
    die "写入 SSH 策略失败。"
  fi

  if ! verify_policy; then
    rollback
    "$SSHD_BIN" -t -f "$SSHD_CONFIG" || true
    die "SSH 配置验证失败，已尝试回滚。"
  fi

  if ! restart_ssh; then
    rollback
    die "SSH 服务重载/重启失败，已尝试回滚。"
  fi

  ok "配置完成。"
  printf '\n'
  warn "不要关闭当前 SSH 窗口。请另开终端测试："
  printf '  ssh -i ~/.ssh/id_ed25519 %s@服务器IP\n' "$SSH_USER"
  warn "确认密钥登录成功后，再关闭当前会话。"
  printf '\n'
  log "公钥文件：$AUTHORIZED_KEYS"
  log "配置备份：$BACKUP_CONFIG"
}

main "$@"

#!/usr/bin/env bash
set -Eeuo pipefail

# 一键配置 root SSH key 登录，并禁用 root 密码登录。
# 支持常见 Linux：Debian/Ubuntu、CentOS/RHEL/Rocky/Alma、Fedora、Arch、openSUSE 等。
#
# 用法：
#   bash setup-root-ssh-key-login.sh
#
# 可选环境变量：
#   PUBLIC_KEY_URL="https://example.com/key.pub" bash setup-root-ssh-key-login.sh
#   SSH_USER="root" bash setup-root-ssh-key-login.sh

PUBLIC_KEY_URL="${PUBLIC_KEY_URL:-https://github.com/a9086/xianyudadiaodesirenjiaoben/releases/download/v0.2.0/cs.pub}"
SSH_USER="${SSH_USER:-root}"
SSHD_CONFIG="/etc/ssh/sshd_config"
DROPIN_DIR="/etc/ssh/sshd_config.d"
DROPIN_FILE="${DROPIN_DIR}/99-root-key-login.conf"

COLOR_OK="\033[32m"
COLOR_WARN="\033[33m"
COLOR_ERR="\033[31m"
COLOR_INFO="\033[36m"
COLOR_RESET="\033[0m"

log()  { printf "${COLOR_INFO}[INFO]${COLOR_RESET} %s\n" "$*"; }
ok()   { printf "${COLOR_OK}[ OK ]${COLOR_RESET} %s\n" "$*"; }
warn() { printf "${COLOR_WARN}[WARN]${COLOR_RESET} %s\n" "$*"; }
fail() { printf "${COLOR_ERR}[FAIL]${COLOR_RESET} %s\n" "$*" >&2; }
die()  { fail "$*"; exit 1; }

run_step() {
  local msg="$1"
  shift
  log "$msg"
  if "$@"; then
    ok "$msg"
  else
    local code=$?
    fail "$msg，退出码：${code}"
    return "$code"
  fi
}

need_root() {
  [[ "$(id -u)" -eq 0 ]] || die "请使用 root 执行本脚本，例如：sudo bash $0"
}

detect_os() {
  OS_ID="unknown"
  OS_NAME="Unknown Linux"
  OS_VERSION_ID=""

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_NAME="${PRETTY_NAME:-${NAME:-Unknown Linux}}"
    OS_VERSION_ID="${VERSION_ID:-}"
  fi

  case "$OS_ID" in
    debian|ubuntu|linuxmint|pop|raspbian)
      OS_FAMILY="debian"
      ;;
    rhel|centos|rocky|almalinux|ol|fedora|amzn)
      OS_FAMILY="redhat"
      ;;
    arch|manjaro)
      OS_FAMILY="arch"
      ;;
    opensuse*|sles)
      OS_FAMILY="suse"
      ;;
    alpine)
      OS_FAMILY="alpine"
      ;;
    *)
      OS_FAMILY="unknown"
      ;;
  esac

  ok "检测系统：${OS_NAME}，ID=${OS_ID}，家族=${OS_FAMILY}"
}

find_sshd_binary() {
  SSHD_BIN=""
  for p in /usr/sbin/sshd /usr/local/sbin/sshd /sbin/sshd "$(command -v sshd 2>/dev/null || true)"; do
    if [[ -n "$p" && -x "$p" ]]; then
      SSHD_BIN="$p"
      break
    fi
  done

  [[ -n "$SSHD_BIN" ]] || die "找不到 sshd。请先安装 OpenSSH Server。Debian/Ubuntu: apt install openssh-server；RHEL/CentOS: dnf/yum install openssh-server"
  ok "找到 sshd：${SSHD_BIN}"
}

ensure_sshd_config() {
  [[ -f "$SSHD_CONFIG" ]] || die "找不到 SSH 配置文件：${SSHD_CONFIG}"
  ok "找到 SSH 主配置：${SSHD_CONFIG}"
}

ensure_user_home() {
  USER_HOME="$(getent passwd "$SSH_USER" | awk -F: '{print $6}')"
  [[ -n "$USER_HOME" ]] || die "找不到用户 ${SSH_USER} 的 home 目录"
  [[ -d "$USER_HOME" ]] || die "用户 ${SSH_USER} 的 home 目录不存在：${USER_HOME}"
  ok "目标用户：${SSH_USER}，home=${USER_HOME}"
}

get_authorized_keys_path() {
  local effective_paths first_path
  effective_paths="$("$SSHD_BIN" -T -C "user=${SSH_USER},host=localhost,addr=127.0.0.1" 2>/dev/null | awk 'tolower($1)=="authorizedkeysfile" {for (i=2; i<=NF; i++) print $i}' || true)"

  if [[ -z "$effective_paths" ]]; then
    first_path=".ssh/authorized_keys"
    warn "无法从 sshd -T 读取 AuthorizedKeysFile，使用默认位置：${USER_HOME}/${first_path}"
  else
    first_path="$(printf '%s\n' "$effective_paths" | head -n 1)"
    ok "检测到 AuthorizedKeysFile：$(printf '%s ' $effective_paths)"
  fi

  first_path="${first_path//%h/$USER_HOME}"
  first_path="${first_path//%u/$SSH_USER}"
  first_path="${first_path//%U/$(id -u "$SSH_USER")}"

  if [[ "$first_path" = /* ]]; then
    AUTHORIZED_KEYS="$first_path"
  else
    AUTHORIZED_KEYS="${USER_HOME}/${first_path}"
  fi

  AUTHORIZED_KEYS_DIR="$(dirname "$AUTHORIZED_KEYS")"
  ok "将使用公钥文件：${AUTHORIZED_KEYS}"
}

prepare_authorized_keys() {
  install -d -m 700 -o "$SSH_USER" -g "$SSH_USER" "$AUTHORIZED_KEYS_DIR"
  touch "$AUTHORIZED_KEYS"
  chown "$SSH_USER:$SSH_USER" "$AUTHORIZED_KEYS"
  chmod 600 "$AUTHORIZED_KEYS"
}

download_public_key() {
  TMP_KEY="$(mktemp)"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 15 --retry 3 "$PUBLIC_KEY_URL" -o "$TMP_KEY"
  elif command -v wget >/dev/null 2>&1; then
    wget -q --timeout=15 --tries=3 -O "$TMP_KEY" "$PUBLIC_KEY_URL"
  elif command -v fetch >/dev/null 2>&1; then
    fetch -q -o "$TMP_KEY" "$PUBLIC_KEY_URL"
  else
    die "找不到 curl/wget/fetch，无法下载公钥。请先安装 curl 或 wget。"
  fi

  sed -i 's/\r$//' "$TMP_KEY"
  [[ -s "$TMP_KEY" ]] || die "下载到的公钥文件为空：${PUBLIC_KEY_URL}"

  if command -v ssh-keygen >/dev/null 2>&1; then
    ssh-keygen -l -f "$TMP_KEY" >/dev/null 2>&1 || die "下载的文件不是有效 SSH 公钥：${PUBLIC_KEY_URL}"
  else
    grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)[[:space:]]+' "$TMP_KEY" \
      || die "下载的文件看起来不是有效 SSH 公钥：${PUBLIC_KEY_URL}"
  fi
}

install_public_key() {
  local key_line
  key_line="$(awk 'NF && $1 !~ /^#/ {print; exit}' "$TMP_KEY")"
  [[ -n "$key_line" ]] || die "公钥文件中没有可用公钥"

  if grep -qxF "$key_line" "$AUTHORIZED_KEYS"; then
    ok "公钥已存在，无需重复添加"
  else
    printf '%s\n' "$key_line" >> "$AUTHORIZED_KEYS"
    ok "公钥已追加到：${AUTHORIZED_KEYS}"
  fi

  chown "$SSH_USER:$SSH_USER" "$AUTHORIZED_KEYS"
  chmod 600 "$AUTHORIZED_KEYS"
}

backup_sshd_config() {
  BACKUP_FILE="${SSHD_CONFIG}.bak.$(date +%F-%H%M%S)"
  cp -a "$SSHD_CONFIG" "$BACKUP_FILE"
  ok "已备份 SSH 配置：${BACKUP_FILE}"
}

main_config_includes_dropins() {
  grep -Eiq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG"
}

write_ssh_policy() {
  POLICY_CONTENT=$(
    cat <<'EOF'
# Managed by setup-root-ssh-key-login.sh
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin prohibit-password
EOF
  )

  if [[ -d "$DROPIN_DIR" ]] && main_config_includes_dropins; then
    printf '%s\n' "$POLICY_CONTENT" > "$DROPIN_FILE"
    chmod 644 "$DROPIN_FILE"
    ok "已写入 SSH drop-in 配置：${DROPIN_FILE}"
  else
    warn "当前系统未启用 /etc/ssh/sshd_config.d/*.conf include，将直接修改 ${SSHD_CONFIG}"

    # 删除旧的同名配置，避免后续重复项覆盖。只处理全局配置，不尝试解析 Match 块。
    sed -i -E \
      -e '/^[#[:space:]]*PubkeyAuthentication[[:space:]]+/d' \
      -e '/^[#[:space:]]*PasswordAuthentication[[:space:]]+/d' \
      -e '/^[#[:space:]]*KbdInteractiveAuthentication[[:space:]]+/d' \
      -e '/^[#[:space:]]*ChallengeResponseAuthentication[[:space:]]+/d' \
      -e '/^[#[:space:]]*PermitRootLogin[[:space:]]+/d' \
      "$SSHD_CONFIG"

    {
      printf '\n'
      printf '%s\n' "$POLICY_CONTENT"
    } >> "$SSHD_CONFIG"

    ok "已更新 SSH 主配置：${SSHD_CONFIG}"
  fi
}

restore_config() {
  warn "正在回滚 SSH 配置..."
  if [[ -n "${BACKUP_FILE:-}" && -f "$BACKUP_FILE" ]]; then
    cp -a "$BACKUP_FILE" "$SSHD_CONFIG"
    [[ -f "$DROPIN_FILE" ]] && rm -f "$DROPIN_FILE"
    ok "已回滚到备份：${BACKUP_FILE}"
  else
    fail "没有可用备份，无法自动回滚"
  fi
}

test_sshd_config() {
  "$SSHD_BIN" -t
}

restart_ssh_service() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl list-unit-files ssh.service >/dev/null 2>&1 || systemctl status ssh.service >/dev/null 2>&1; then
      systemctl reload ssh.service 2>/dev/null || systemctl restart ssh.service
      return
    fi
    if systemctl list-unit-files sshd.service >/dev/null 2>&1 || systemctl status sshd.service >/dev/null 2>&1; then
      systemctl reload sshd.service 2>/dev/null || systemctl restart sshd.service
      return
    fi
  fi

  if command -v service >/dev/null 2>&1; then
    service ssh reload 2>/dev/null || service ssh restart 2>/dev/null || service sshd reload 2>/dev/null || service sshd restart
    return
  fi

  if command -v rc-service >/dev/null 2>&1; then
    rc-service sshd reload 2>/dev/null || rc-service sshd restart
    return
  fi

  die "无法识别 SSH 服务管理方式，请手动重启 ssh/sshd 服务"
}

verify_effective_policy() {
  local effective
  effective="$("$SSHD_BIN" -T -C "user=${SSH_USER},host=localhost,addr=127.0.0.1")"

  printf '%s\n' "$effective" | grep -qi '^pubkeyauthentication yes$' \
    || die "验证失败：PubkeyAuthentication 未生效为 yes"

  printf '%s\n' "$effective" | grep -qi '^passwordauthentication no$' \
    || die "验证失败：PasswordAuthentication 未生效为 no"

  if printf '%s\n' "$effective" | grep -qi '^permitrootlogin prohibit-password$'; then
    :
  elif printf '%s\n' "$effective" | grep -qi '^permitrootlogin without-password$'; then
    :
  else
    die "验证失败：PermitRootLogin 未生效为 prohibit-password"
  fi

  if printf '%s\n' "$effective" | grep -qi '^kbdinteractiveauthentication no$'; then
    :
  else
    warn "KbdInteractiveAuthentication 未显示为 no，可能是较老 OpenSSH 或系统不支持该项"
  fi

  ok "有效配置验证通过：root 允许 key 登录，密码登录已关闭"
}

cleanup() {
  [[ -n "${TMP_KEY:-}" && -f "$TMP_KEY" ]] && rm -f "$TMP_KEY"
}
trap cleanup EXIT

main() {
  need_root
  detect_os
  find_sshd_binary
  ensure_sshd_config
  ensure_user_home
  get_authorized_keys_path

  warn "重要：执行后请不要关闭当前 SSH 窗口，另开一个终端测试 key 登录成功后再退出。"

  run_step "创建并修正 authorized_keys 权限" prepare_authorized_keys
  run_step "下载公钥：${PUBLIC_KEY_URL}" download_public_key
  run_step "安装公钥到 ${AUTHORIZED_KEYS}" install_public_key
  run_step "备份 SSH 配置" backup_sshd_config
  run_step "写入 SSH 安全策略" write_ssh_policy

  if run_step "检查 sshd 配置语法" test_sshd_config; then
    :
  else
    restore_config
    die "sshd 配置检查失败，已尝试回滚。请查看上方 sshd 报错。"
  fi

  if run_step "重载/重启 SSH 服务" restart_ssh_service; then
    :
  else
    restore_config
    test_sshd_config || true
    die "SSH 服务重启失败，已尝试回滚。请检查 systemctl status ssh 或 sshd。"
  fi

  run_step "验证 SSH 有效配置" verify_effective_policy

  ok "全部完成。公钥位置：${AUTHORIZED_KEYS}"
  ok "配置备份：${BACKUP_FILE}"
  printf '\n'
  warn "请现在另开一个本机终端测试：ssh -i ~/.ssh/id_ed25519 ${SSH_USER}@服务器IP"
  warn "确认 key 登录成功后，再关闭当前窗口。"
}

main "$@"

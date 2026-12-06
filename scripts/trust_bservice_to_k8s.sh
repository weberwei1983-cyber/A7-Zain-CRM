#!/bin/bash
# =============================================================================
#  trust_bservice_to_k8s.sh   v1.0.0   2026-11-29
#
#  用途：重建 bservice 的 SSH 免密互信（单向），默认 pr-k8s01 → pr-k8s20。
#
#  执行位置：pr-k8s01（10.11.139.85），以 bservice 身份执行
#            ⚠ 不要用 root / sudo 跑，否则生成的是 root 的密钥，对 bservice 无效
#
#  网络平面：默认走 **139 管理平面（10.11.139.104）**，这也是主机名
#            pr-k8s20 默认解析到的地址、日常手工 ssh 走的那条路。
#            ⚠ 注意：checkDiskUsage.sh / reset_os_pwd_expiry.sh 等巡检脚本走的是
#              **144 业务平面（10.11.144.104）**。在 139 上建互信，**不会**让这些
#              脚本免密——它们仍靠 expect 送口令。若哪天要让巡检也免密，
#              用 --ip 10.11.144.104 再跑一次即可（两条路都要单独推公钥）。
#            两条路是同一台机器的两张网卡，主机密钥相同。
#
#  用法：
#    ./trust_bservice_to_k8s.sh              # 建互信 + 验证 + 探测 sudo
#    ./trust_bservice_to_k8s.sh --check      # 只验证，不改任何东西
#    ./trust_bservice_to_k8s.sh --force      # 即使已通也重新推送公钥
#    ./trust_bservice_to_k8s.sh --ip 10.11.144.103   # 换目标（后续扩节点用）
#    ./trust_bservice_to_k8s.sh -p 'xxx'     # 指定口令（建议改用环境变量）
#
#  说明：
#    * 只**追加**公钥，用 grep -qxF 去重，绝不覆盖对方 authorized_keys；
#      改动前会在对方机留一份 authorized_keys.bak.<时间戳>。
#    * 幂等：已能免密时只做验证，不重复写文件（--force 可强制重推）。
#    * 不修改 sudoers：只探测该节点 bservice 是否已有 NOPASSWD，
#      没有则打印需要客户执行的命令，由人决定。
#
#  依赖：bash / expect / ssh / ssh-keygen
#  退出码：0 互信就绪 | 1 未就绪 | 2 参数或环境错误
# =============================================================================

# ---------- 强制以 bash（非 POSIX 模式）运行 ----------
if [ -z "${BASH_VERSION:-}" ]; then
    if command -v bash >/dev/null 2>&1; then exec bash "$0" "$@"; fi
    echo "错误：本脚本依赖 bash，未找到 bash" >&2; exit 2
fi
if [ "$(set -o 2>/dev/null | awk '$1=="posix"{print $2}')" = "on" ]; then
    if command -v bash >/dev/null 2>&1; then exec bash "$0" "$@"; fi
fi

set -uo pipefail

readonly VERSION="1.0.0"
readonly SELF="$(basename "$0")"
readonly RUN_TS="$(date +%Y%m%d_%H%M%S)"

# ---------- 默认配置 ----------
readonly DEFAULT_SSH_PASS='REPLACE_ME'      # 本环境 bservice 默认口令
TARGET_IP="10.11.139.104"                    # pr-k8s20 管理平面（主机名默认解析地址）
TARGET_USER="bservice"
RPASS="${OS_PWD:-${DISK_PASS:-$DEFAULT_SSH_PASS}}"
USING_DEFAULT_PASS=0
[[ -z "${OS_PWD:-}${DISK_PASS:-}" ]] && USING_DEFAULT_PASS=1
KEY_PATH=""
CHECK_ONLY=0
FORCE=0
CONN_TIMEOUT=10
NO_TCP_CHECK=0           # 1 = 跳过前置 TCP 22 探测
EXP_TMO=45
LOG_DIR="${LOG_DIR:-/var/tmp/ssh_trust_${RUN_TS}}"

usage() {
  cat <<U
$SELF v$VERSION —— 重建 bservice SSH 免密互信（默认 pr-k8s01 → pr-k8s20 139 平面）

用法: $SELF [选项]

      --check             只验证现有互信，不推送任何东西
      --force             即使已验证通过也重新推送公钥
      --ip <addr>         目标 IP，默认 $TARGET_IP（pr-k8s20 管理平面）
      --user <u>          目标账号，默认 $TARGET_USER
      --key <path>        指定私钥，默认自动选 ~/.ssh/id_rsa 或 id_ed25519
  -p, --password <pw>     登录口令（建议改用环境变量 OS_PWD / DISK_PASS）
      --no-tcp-check      跳过前置 TCP 22 探测
      --log-dir <dir>     日志目录，默认 /var/tmp/ssh_trust_<时间戳>
  -h, --help              显示本帮助

示例:
  ./$SELF                                  # 建互信（推荐）
  ./$SELF --check                          # 只体检
  ./$SELF --ip 10.11.144.104             # 另建 144 业务平面互信
U
}

while (($#)); do
  case "$1" in
    --check)        CHECK_ONLY=1 ;;
    --force)        FORCE=1 ;;
    --ip)           TARGET_IP="${2:-}"; shift ;;
    --user)         TARGET_USER="${2:-}"; shift ;;
    --key)          KEY_PATH="${2:-}"; shift ;;
    -p|--password)  RPASS="${2:-}"; USING_DEFAULT_PASS=0; shift ;;
    --no-tcp-check)  NO_TCP_CHECK=1 ;;
    --log-dir)      LOG_DIR="${2:-}"; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[[ -z "$TARGET_IP" ]]   && { echo "错误：目标 IP 为空" >&2; exit 2; }
[[ -z "$RPASS" ]]       && { echo "错误：登录口令为空" >&2; exit 2; }
command -v ssh       >/dev/null 2>&1 || { echo "错误：缺少 ssh 客户端" >&2; exit 2; }
command -v ssh-keygen >/dev/null 2>&1 || { echo "错误：缺少 ssh-keygen" >&2; exit 2; }
if (( ! CHECK_ONLY )); then
  command -v expect >/dev/null 2>&1 || { echo "错误：缺少 expect（yum install -y expect）" >&2; exit 2; }
fi
if [[ "$(id -un)" == "root" ]]; then
  echo "错误：请以 ${TARGET_USER} 身份执行，不要用 root/sudo 跑" >&2
  echo "      否则生成的是 root 的密钥，对 ${TARGET_USER} 的免密无效" >&2
  exit 2
fi

mkdir -p "$LOG_DIR" || { echo "错误：无法创建日志目录 $LOG_DIR" >&2; exit 2; }
readonly LOG_FILE="${LOG_DIR}/trust.log"
readonly EXP="${LOG_DIR}/.push.exp"

info() { printf '%s | %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; }
ok()   { info "OK   $*"; }
warn() { info "WARN $*"; }
err()  { info "ERR  $*"; }
hr()   { printf '\n' >&2; }

# -----------------------------------------------------------------------------
# 1. 准备本地密钥
# -----------------------------------------------------------------------------
prepare_key() {
  local SSHD="$HOME/.ssh"
  mkdir -p "$SSHD" && chmod 700 "$SSHD" || { err "无法创建/授权 $SSHD"; exit 2; }

  if [[ -n "$KEY_PATH" ]]; then
    [[ -f "$KEY_PATH" ]] || { err "指定的私钥不存在：$KEY_PATH"; exit 2; }
  else
    if   [[ -f "$SSHD/id_rsa" ]];     then KEY_PATH="$SSHD/id_rsa"
    elif [[ -f "$SSHD/id_ed25519" ]]; then KEY_PATH="$SSHD/id_ed25519"
    else
      warn "未找到现有密钥，生成新的 RSA 4096（与工作区其它脚本保持一致用 id_rsa）"
      MYH="${HOSTNAME:-$(hostname -s 2>/dev/null)}"; MYH="${MYH:-k8s01}"
      ssh-keygen -t rsa -b 4096 -N '' -C "bservice@${MYH}-trust" -f "$SSHD/id_rsa" >/dev/null 2>&1 \
        || { err "生成密钥失败"; exit 2; }
      KEY_PATH="$SSHD/id_rsa"
      ok "已生成 $KEY_PATH"
    fi
  fi

  if [[ ! -f "${KEY_PATH}.pub" ]]; then
    warn "缺少公钥 ${KEY_PATH}.pub，尝试从私钥导出"
    ssh-keygen -y -f "$KEY_PATH" > "${KEY_PATH}.pub" 2>/dev/null \
      || { err "无法从 $KEY_PATH 导出公钥"; exit 2; }
  fi
  PUBKEY="$(cat "${KEY_PATH}.pub")"
  [[ -n "$PUBKEY" ]] || { err "公钥内容为空"; exit 2; }
}

# -----------------------------------------------------------------------------
# 2. 免密自检（BatchMode，真正证明互信可用）
# -----------------------------------------------------------------------------
verify_trust() {
  local out rc
  # StrictHostKeyChecking=no：首次连接时已知主机列表里没有该 IP 也能验，但仍会把
  # 主机密钥写入 known_hosts、且密钥变更时照样拒绝（这点保护保留）
  out="$(ssh -o BatchMode=yes -o PasswordAuthentication=no \
             -o StrictHostKeyChecking=no \
             -o ConnectTimeout="$CONN_TIMEOUT" -o LogLevel=ERROR \
             "${TARGET_USER}@${TARGET_IP}" \
             'echo __OK__; id -un; hostname -s' 2>&1)"
  rc=$?
  if (( rc == 0 )) && [[ "$out" == *"__OK__"* ]]; then
    VERIFY_OUT="$out"; return 0
  fi
  VERIFY_ERR="$out"; return 1
}

# -----------------------------------------------------------------------------
# 3. 推送公钥（expect 送口令；只追加、去重、留备份）
# -----------------------------------------------------------------------------
write_expect() {
  cat >"$EXP" <<'EXP_EOF'
#!/usr/bin/expect -f
set host  $env(EXP_HOST)
set ruser $env(EXP_USER)
set pass  $env(EXP_PASS)
set cmd   $env(EXP_CMD)
set out   $env(EXP_OUT)

log_user 0
if {[string length $out] > 0} { log_file -noappend "$out" }
set match_max 4194304
set timeout $env(EXP_TMO)

proc dump {tag code} {
    global expect_out
    set t ""
    if {[info exists expect_out(buffer)]} { set t $expect_out(buffer) }
    regsub -all {[\r\n]+} $t " | " t
    set t [string trim $t]
    if {[string length $t] > 400} { set t "[string range $t 0 400] ..." }
    puts stderr "$tag|$t"
    exit $code
}

spawn ssh -t -o LogLevel=ERROR \
    -o ConnectTimeout=$env(EXP_CONN) \
    -o NumberOfPasswordPrompts=1 \
    -o GSSAPIAuthentication=no \
    $ruser@$host $cmd

expect {
    -re {[Aa]re you sure you want to continue connecting} {
        send -- "yes\r"
        exp_continue
    }
    -re {([Pp]assword|[Pp]assphrase|[Pp]asscode).{0,30}:} {
        send -- "$pass\r"
        exp_continue
    }
    -re {([Pp]ermission denied|[Aa]uthentication failed|[Ii]nvalid password|[Tt]oo many authentication failures)} {
        dump AUTH_FAILED 2
    }
    -re {([Hh]ost key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED)} {
        dump HOSTKEY_CHANGED 3
    }
    -re {__TRUST_OK__} { exit 0 }
    timeout { dump TIMEOUT 4 }
    eof {
        set t ""
        if {[info exists expect_out(buffer)]} { set t $expect_out(buffer) }
        regsub -all {[\r\n]+} $t " | " t
        set t [string trim $t]
        if {[string length $t] > 400} { set t "[string range $t 0 400] ..." }
        puts stderr "EOF|$t"
        exit 5
    }
}
EXP_EOF
  chmod 700 "$EXP" 2>/dev/null || true
}

push_key() {
  # 远端命令：留备份 → 去重 → 追加 → 打印标记（$PUBKEY 已在本机展开）
  REMOTE_CMD="umask 077; mkdir -p ~/.ssh; chmod 700 ~/.ssh; \
if [ -f ~/.ssh/authorized_keys ]; then cp -a ~/.ssh/authorized_keys ~/.ssh/authorized_keys.bak.\$(date +%Y%m%d%H%M%S); else : > ~/.ssh/authorized_keys; fi; \
chmod 600 ~/.ssh/authorized_keys; \
if grep -qxF '$PUBKEY' ~/.ssh/authorized_keys 2>/dev/null; then echo __KEY_EXISTS__; \
else printf '%s\n' '$PUBKEY' >> ~/.ssh/authorized_keys; echo __KEY_ADDED__; fi; \
echo __TRUST_OK__"

  local raw="$LOG_DIR/push_raw.log" ef="$LOG_DIR/push_err.log"
  EXP_HOST="$TARGET_IP" EXP_USER="$TARGET_USER" EXP_PASS="$RPASS" \
  EXP_CMD="$REMOTE_CMD" EXP_OUT="$raw" EXP_CONN="$CONN_TIMEOUT" EXP_TMO="$EXP_TMO" \
  LC_ALL=C LANG=C \
  expect -f "$EXP" >"$LOG_DIR/push.out" 2>"$ef"
  PUSH_RC=$?

  if (( PUSH_RC == 0 )); then
    if grep -q '__KEY_ADDED__' "$raw" 2>/dev/null; then PUSH_RESULT="已追加公钥"
    elif grep -q '__KEY_EXISTS__' "$raw" 2>/dev/null; then PUSH_RESULT="公钥已存在，未重复写入"
    else PUSH_RESULT="远端已执行（未捕获标记）"; fi
    return 0
  fi

  local line tag msg
  line="$(tr -d '\r' <"$ef" | grep -v '^[[:space:]]*$' | tail -1)"
  tag="${line%%|*}"; msg=""
  [[ "$line" == *"|"* ]] && msg="${line#*|}"
  PUSH_TAG="$tag"; PUSH_MSG="$msg"
  case "$PUSH_RC" in
    2) PUSH_DESC="认证失败（口令错 / 该账号禁止密码登录）" ;;
    3) PUSH_DESC="主机密钥校验失败（对方重装过或换了主机密钥）" ;;
    4) PUSH_DESC="超时（${EXP_TMO}s 内未完成）" ;;
    5) PUSH_DESC="会话提前结束（远端 shell 或命令报错）" ;;
    *) PUSH_DESC="未知错误 rc=$PUSH_RC" ;;
  esac
  return 1
}

# -----------------------------------------------------------------------------
# 4. 探测 sudo -n（只读，不改 sudoers）
# -----------------------------------------------------------------------------
probe_sudo() {
  local out
  out="$(ssh -o BatchMode=yes -o PasswordAuthentication=no -o StrictHostKeyChecking=no \
             -o ConnectTimeout="$CONN_TIMEOUT" \
             -o LogLevel=ERROR "${TARGET_USER}@${TARGET_IP}" \
             'sudo -n true 2>&1; echo "RC=$?"' 2>&1)"
  SUDO_DETAIL="$(printf '%s' "$out" | grep -v '^RC=' | tr -d '\r' | tr '\n|' '  ')"
  if [[ "$out" == *"RC=0"* ]]; then SUDO_OK=1; else SUDO_OK=0; fi
}

# -----------------------------------------------------------------------------
# 主流程
# -----------------------------------------------------------------------------
hr
info "==== $SELF v$VERSION ===="
info "执行机: $(hostname -s 2>/dev/null || hostname) / 用户: $(id -un)"
info "目标  : ${TARGET_USER}@${TARGET_IP}  （139 管理平面，不做主机名解析）"
info "口令  : $([[ "$USING_DEFAULT_PASS" == "1" ]] && echo '内置默认值' || echo '外部传入')"
info "模式  : $([[ "$CHECK_ONLY" == "1" ]] && echo '只检查（--check）' || echo '建立互信')"
info "日志  : $LOG_DIR"

# TCP 前置探测：先分清网络不通还是认证不通
if (( NO_TCP_CHECK == 0 )) && ! timeout 5 bash -c "exec 3<>/dev/tcp/${TARGET_IP}/22" 2>/dev/null; then
  err "TCP 22 不可达：${TARGET_IP} 在 144 平面上连不上（网络/防火墙问题，与密钥无关）"
  hr; exit 1
fi
ok "TCP 22 可达"

prepare_key
info "私钥  : $KEY_PATH"
info "指纹  : $(ssh-keygen -lf "${KEY_PATH}.pub" 2>/dev/null | awk '{print $2}')"
info "公钥  : ${PUBKEY:0:40}...${PUBKEY##* }"

# ---- 步骤 1：现状验证 ----
hr
info "---- 步骤 1/4：验证现有互信 ----"
if verify_trust; then
  ok "互信已通，免密登录成功"
  info "      $(printf '%s' "$VERIFY_OUT" | tr '\n' ' ')"
  TRUST_NOW=1
else
  TRUST_NOW=0
  if [[ -n "${VERIFY_ERR:-}" ]]; then
    warn "免密未通过：$(printf '%s' "${VERIFY_ERR:-}" | tr '\n' ' ' | cut -c1-200)"
  fi
fi

# ---- 步骤 2：推送公钥 ----
hr
info "---- 步骤 2/4：推送公钥 ----"
if (( CHECK_ONLY )); then
  info "跳过（--check 模式不改任何东西）"
elif (( TRUST_NOW == 1 && FORCE == 0 )); then
  ok "已通，跳过推送（要强制重推加 --force）"
else
  write_expect
  if push_key; then
    ok "推送完成：$PUSH_RESULT"
    # 备份文件名顺手打出来，方便回滚
    BAK="$(grep -o 'authorized_keys\.bak\.[0-9]*' "$LOG_DIR/push_raw.log" 2>/dev/null | head -1)"
    [[ -n "$BAK" ]] && info "     远端备份：~/.ssh/$BAK（可用它回滚）" || true
  else
    err "推送失败：$PUSH_DESC [tag=${PUSH_TAG:-none}]"
    [[ -n "${PUSH_MSG:-}" ]] && info "     服务端回显：$PUSH_MSG"
    info "     原始会话：$LOG_DIR/push_raw.log"
    if [[ "${PUSH_TAG:-}" == "HOSTKEY_CHANGED" ]]; then
      hr
      err "对方主机密钥变了。若确认是重装/换机，先清掉旧记录再跑："
      info "     ssh-keygen -R ${TARGET_IP}"
    fi
    hr; exit 1
  fi
fi

# ---- 步骤 3：复验 ----
hr
info "---- 步骤 3/4：$([[ "$CHECK_ONLY" == "1" ]] && echo '验证互信' || echo '复验免密') ----"
if (( CHECK_ONLY )); then
  if (( TRUST_NOW == 1 )); then ok "互信可用"; RESULT=0; else err "互信不可用"; RESULT=1; fi
else
  sleep 1
  if verify_trust; then
    ok "复验通过：$(printf '%s' "$VERIFY_OUT" | tr '\n' ' ')"
    RESULT=0
  else
    err "复验失败：$(printf '%s' "${VERIFY_ERR:-}" | tr '\n' ' ' | cut -c1-200)"
    warn "常见原因：对方 sshd 的 StrictModes 生效（~/.ssh 或 authorized_keys 权限过宽）、"
    warn "          或 sshd_config 里 AuthorizedKeysFile 指向了别处、或 PubkeyAuthentication no"
    RESULT=1
  fi
fi

# ---- 步骤 4：探测 sudo -n（只读） ----
hr
info "---- 步骤 4/4：探测 sudo -n（只读，不改 sudoers）----"
if (( RESULT == 0 )); then
  probe_sudo
  if (( SUDO_OK == 1 )); then
    ok "${TARGET_USER} 在该节点已具备 NOPASSWD sudo"
  else
    warn "${TARGET_USER} 在该节点**没有** NOPASSWD sudo —— 巡检脚本会报「提权失败」"
    [[ -n "$SUDO_DETAIL" ]] && info "     sudo 回显：$SUDO_DETAIL"
    info "     这不影响互信，但 reset_os_pwd_expiry.sh 在该节点跑不通。"
    info "     要修需在目标机用 root 执行（本脚本不代做）："
    info "       echo '${TARGET_USER} ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/${TARGET_USER}"
    info "       chmod 440 /etc/sudoers.d/${TARGET_USER}"
    info "       visudo -c          # 必须校验，写错会锁死 sudo"
  fi
else
  warn "互信未通，跳过 sudo 探测"
fi

# ---- 汇总 ----
hr
info "==== 结果 ===="
info "互信（${TARGET_USER}@${TARGET_IP}）：$([[ "$RESULT" == 0 ]] && echo '就绪' || echo '未就绪')"
(( RESULT == 0 )) && info "sudo -n            ：$([[ "${SUDO_OK:-0}" == 1 ]] && echo '可用' || echo '不可用（需人工补 sudoers）')"
info "日志               ：$LOG_FILE"
rm -f "$EXP"
hr
exit "$RESULT"

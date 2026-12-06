#!/bin/bash
# ==============================================================================
#  omm_ssh_trust.sh  —  Zain CRM DB 服务器 omm 用户 SSH 一键全网状互信
# ------------------------------------------------------------------------------
#  目标环境 : 10 台 DB 服务器（pr-db-com / csa / plt / smc / his 各组主备）
#  执行阶段 : 1 环境自检 -> 2 生成密钥并收集公钥 -> 3 合并去重
#             4 分发统一 authorized_keys -> 5 写入 /etc/hosts 主机名映射
#             6 刷新 known_hosts -> 7 全网连通性自检
#
#  设计要点 :
#    * 不做两两互推（10 台 = 90 次推送），改为「收集全部公钥 -> 合成一份
#      authorized_keys -> 统一分发」，10 次写操作即可达成全网状互信。
#    * 幂等：authorized_keys 按「密钥类型 + 密钥体」去重，原文件自动备份；
#      /etc/hosts 以标记区块整体替换，可反复执行。
#    * 全程 expect 免交互，密码不出现在命令行参数（避免 ps 泄露）。
#
#  依赖 : bash 4+ / coreutils(base64) / expect / openssh-client
#         expect 缺失时：yum install -y expect   或   apt-get install -y expect
#
#  用法 :
#    ./omm_ssh_trust.sh                 # 全流程执行
#    ./omm_ssh_trust.sh --hosts         # 仅补写 /etc/hosts（跳过密钥阶段）
#    ./omm_ssh_trust.sh --check         # 仅连通性自检（不改任何配置）
#    SSH_PASS='xxx' ./omm_ssh_trust.sh  # 覆盖默认密码
#
#  注意 : 文件必须以 LF 换行保存（脚本首行已内置 CRLF 自检）。
#
#  修订记录 :
#    v2.1  修复自检汇总误判：远端脚本以 SUMMARY 末行回传统计，脚本 exit 后
#          ssh 立即关闭连接，最后一块缓冲输出丢失，导致 10 台里 9 台被判
#          「自检未完成」（实际 CASE|OK 全在，连接是通的）。改为以 CASE 行
#          计数为准，SUMMARY 仅作参考；并在远端 exit 前 sleep 0.3 帮助刷新。
#    v2.0  远程执行通道由 expect 改为 SSH_ASKPASS + setsid（expect 保留为回退）。
#          依据 2026-11-11 实测：目标环境 SLES + OpenSSH_7.2p2 + expect 5.45，
#          密码提示出现后 send 的密码被 pty 回显、sshd 完全无响应，连最简单的
#          `ssh host hostname` 也 20s 静默超时（rc=0、会话零输出）。改用
#          `setsid -w ssh < /dev/null` 让 ssh 脱离控制终端，由 SSH_ASKPASS
#          提供密码，彻底绕开 pty 交互。expect 仅在 setsid -w 不可用时回退。
#    v1.9  修复自检用的 `StrictHostKeyChecking=accept-new`：该选项是 OpenSSH
#          7.6+ 才有，CentOS 7（OpenSSH 7.4）直接报
#          "command-line line 0: unsupported option "accept-new""，导致自检 9 条
#          全失败。改回 `no`（7.4 下 no 也会自动把未知主机写入 known_hosts）。
#    v1.8  修复 `sh script.sh` 下脚本以 POSIX 模式运行的问题：CentOS/RHEL 的
#          /bin/sh 是 bash 软链，此时 BASH_VERSION 仍有值，v1.4 的判据失效，
#          脚本一直在 POSIX 模式下执行。改为同时用 `shopt -qo posix` 识别并
#          exec bash 重跑。另加两道防御：
#            - expect runner 检测 EXP_CMD 长度，空命令直接 rc=91 报错
#              （空命令会让 ssh 开交互 shell 后立即 EOF，表现为「连接成功但
#               公钥为空、rc=0、零输出」，极难定位）；
#            - 公钥为空时输出会话字节数，区分「零输出」与「有输出但格式不符」。
#    v1.7  移除 ssh 的认证限制类选项（NumberOfPasswordPrompts /
#          PreferredAuthentications / PubkeyAuthentication=no / LogLevel）。
#          实测：只开 keyboard-interactive 的服务端（提示为 "Password:"）在
#          这组选项下 expect 会话零输出并挂满超时（rc=124），而人工 ssh 秒通。
#          现在只保留 StrictHostKeyChecking/UserKnownHostsFile/ConnectTimeout，
#          认证方式交由 ssh 自行协商，行为与手工敲命令一致。
#    v1.6  expect 认证阶段改为快速失败：原实现每次提示密码就 send 一次并
#          exp_continue，密码不正确时会无限重试直到 60s 超时（rc=124），
#          10 台白等 10 分钟。现在同一会话被要求密码超过 2 次即以 rc=126
#          退出并提示"密码可能不正确"；超时分支会打印 ssh 已输出的内容。
#          默认超时 60s -> 30s。
#    v1.5  阶段5 改为「先探测再写入」：若目标主机名已全部可解析（运维已手工
#          写入 /etc/hosts），直接跳过，不再依赖 omm 的 sudo 权限。生产环境
#          omm 通常无提权，此前会固定报 WARN 并导致自检被迫退回 IP。
#    v1.4  修复 expect 致命错误：正则 "(?i)\(yes/no" 在 Tcl 双引号中转义后变成
#          "(?i)(yes/no"，括号未配平，导致 "couldn't compile regular expression
#          pattern: parentheses () not balanced"，所有远程节点在 expect 阶段
#          直接失败（实测 9/10 台失败，仅本机走本地分支成功）。
#          改为 "(?i)yes/no"（不含括号），并补充：
#            - 被 `sh script.sh` 调用时自动 exec bash 重跑；
#            - 自检按 IP 跳过本机，避免重复测自身；
#            - 自检结果文案改为「测试 N 条，成功 X，失败 Y」；
#            - 阶段6 keyscan 全部失败（0 个主机）时改为 WARN，不再假报 OK；
#              hosts 未生效时只扫 IP，避免主机名解析超时拖慢。
#    v1.3  修复「脚本自检通过、手工 ssh 失败」的三处根因：
#          1) 阶段4 额外写入 ~/.ssh/config 片段（IdentitiesOnly + id_rsa），
#             解决多密钥导致的 "Too many authentication failures"；
#          2) 阶段6 的 ssh-keyscan 同时扫描 IP 与主机名，并先用 ssh-keygen -R
#             清除过期指纹，解决按主机名登录时的 "Host key verification failed"；
#          3) 阶段7 自检改用真实 known_hosts + accept-new + IdentitiesOnly，
#             复刻用户真实登录条件，不再用 no + /dev/null 掩盖问题；
#             失败按原因分类（指纹/密钥/认证/网络）输出。
#    v1.2  新增执行节点本地识别：在 114 这类「既是执行机又是集群成员」的
#          节点上运行时，本机不再走 ssh 回环，直接本地处理，避免 sshd
#          禁止 omm 自连导致的假失败。
#    v1.1  修正成功判定漏洞：v1.0 在「0 台成功」时仍会输出“全部通过”，
#          原因是判定只检查了失败数为 0、未检查成功数是否 > 0。
#          同时 /etc/hosts 阶段改为以 getent 实际解析结果为准（不再只信
#          写入动作的返回码），新增 --hosts 补写模式。
# ==============================================================================

# 若被 `sh script.sh` 调用（shebang 被忽略），自动切回 bash 重跑。
# 注意：CentOS/RHEL 上 /bin/sh 是 bash 的软链，此时 BASH_VERSION 依然有值，
# 单靠它判断会失效；必须再用 `shopt -qo posix` 识别是否处于 POSIX 模式。
# 本脚本使用了数组、$'..'、进程替换等 bash 扩展，POSIX 模式下行为不可靠。
if [ -z "${BASH_VERSION:-}" ] || { shopt -qo posix 2>/dev/null; }; then
  if command -v bash >/dev/null 2>&1; then
    exec bash "$0" "$@"
  fi
  echo "需要 bash 运行本脚本，请执行: bash $0" >&2
  exit 1
fi

set -o pipefail

SCRIPT_VERSION="2.1"

# ------------------------------ 可调参数 --------------------------------------
SSH_USER="${SSH_USER:-omm}"
SSH_PASS="${SSH_PASS:?未设置，请通过环境变量或参数提供}"
SSH_PORT="${SSH_PORT:-22}"
SUDO_PASS="${SUDO_PASS:-$SSH_PASS}"        # omm 提权密码，用于写 /etc/hosts

EXP_TIMEOUT="${EXP_TIMEOUT:-30}"           # 单次 expect 会话超时（秒），认证失败会在 2 次重试后立即退出
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-15}"   # ssh ConnectTimeout（秒）

WRITE_HOSTS="${WRITE_HOSTS:-1}"            # 1=写 /etc/hosts   0=跳过
DO_VERIFY="${DO_VERIFY:-1}"                # 1=执行连通性自检  0=跳过
VERIFY_PARALLEL="${VERIFY_PARALLEL:-1}"    # 1=各节点并行自检  0=串行

# 主机清单： "主机名 IP"
HOSTS_LIST=(
  "pr-db-com-a  10.11.139.111"
  "pr-db-com-b  10.11.139.112"
  "pr-db-csa-a  10.11.139.114"
  "pr-db-csa-b  10.11.139.115"
  "pr-db-plt-a  10.11.139.117"
  "pr-db-plt-b  10.11.139.118"
  "pr-db-smc-a  10.11.139.120"
  "pr-db-smc-b  10.11.139.121"
  "pr-db-his-a  10.11.139.123"
  "pr-db-his-b  10.11.139.124"
)

# ------------------------------ 基础环境 --------------------------------------
if [ -t 1 ]; then
  C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_C=$'\e[36m'; C_D=$'\e[2m'; C_0=$'\e[0m'
else
  C_R=''; C_G=''; C_Y=''; C_C=''; C_D=''; C_0=''
fi

BASE_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "$PWD")"
LOG_FILE="${LOG_FILE:-$BASE_DIR/omm_ssh_trust_$(date +%Y%m%d_%H%M%S).log}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/omm_ssh_trust.XXXXXX" 2>/dev/null || { mkdir -p "/tmp/omm_ssh_trust.$$" && echo "/tmp/omm_ssh_trust.$$"; } || echo /tmp)"
RUNNER_FILE="$WORK_DIR/expect_runner.exp"

log() {
  local ts; ts="$(date '+%H:%M:%S')"
  printf '%s %s\n' "$ts" "$*"
  printf '%s %s\n' "$ts" "$*" | sed -e 's/\x1b\[[0-9;]*m//g' >> "$LOG_FILE"
}
raw() {
  printf '%s\n' "$*"
  printf '%s\n' "$*" | sed -e 's/\x1b\[[0-9;]*m//g' >> "$LOG_FILE"
}
stage() { raw ""; log "${C_C}===== $* =====${C_0}"; }

# ------------------------------ 本机识别 --------------------------------------
# 在 114 这类「既是执行机、又是集群成员」的节点上运行时，本机不再 ssh 回环，
# 直接本地执行，避免 sshd 不允许自连导致的虚假失败。
LOCAL_IPS=" $(hostname -I 2>/dev/null) $(hostname -i 2>/dev/null) "
CUR_USER="$(id -un)"

is_local_ip() {
  local ip
  for ip in $LOCAL_IPS; do
    [ "$ip" = "$1" ] && return 0
  done
  return 1
}

# 命中本机且当前用户就是目标用户时才走本地执行
can_run_local() {
  is_local_ip "$1" && [ "$CUR_USER" = "$SSH_USER" ]
}

local_ip_label() {
  local e
  for e in "${HOSTS_LIST[@]}"; do
    set -- $e
    if is_local_ip "$2"; then
      printf '%s' "$1"
      return 0
    fi
  done
  printf ''
}

usage() {
  cat <<EOF
用法: $0 [选项]

  (无参数)      执行全流程：生成密钥 -> 收集 -> 分发 -> 写 hosts -> 自检
  -H, --hosts   仅补写 /etc/hosts 主机名映射（跳过密钥与互信阶段）
  -c, --check   仅执行连通性自检，不修改任何配置
  -h, --help    显示本帮助

可用环境变量（覆盖脚本内默认值）:
  SSH_USER=$SSH_USER   SSH_PASS=******   SSH_PORT=$SSH_PORT   SUDO_PASS=******
  WRITE_HOSTS=$WRITE_HOSTS   DO_VERIFY=$DO_VERIFY   VERIFY_PARALLEL=$VERIFY_PARALLEL

本例（在 114 节点上执行，配置 10 台全网状互信）:
  ./omm_ssh_trust.sh
EOF
}

# ------------------------------ 远程执行内核 ----------------------------------
# 两种远程执行通道：
#   方式 A（首选）SSH_ASKPASS + setsid —— 不经过 pty 交互，规避 expect 与
#     OpenSSH 7.2 在密码提示上的兼容问题（实测 expect 5.45 下密码被 pty 回显、
#     sshd 收不到密码，最终静默超时）。
#   方式 B（回退）expect —— 环境不支持 setsid -w 时使用。

prepare_askpass() {
  ASKPASS_SH="$WORK_DIR/askpass.sh"
  printf '%s' "$SSH_PASS" | base64 > "$WORK_DIR/pass.b64" 2>/dev/null
  cat > "$ASKPASS_SH" <<'EOS'
#!/bin/sh
d=$(dirname "$0")
base64 -d "$d/pass.b64" 2>/dev/null || cat "$d/pass.b64"
echo
EOS
  chmod 700 "$ASKPASS_SH"
  chmod 600 "$WORK_DIR/pass.b64" 2>/dev/null || true
}

detect_remote_method() {
  REMOTE_METHOD="expect"
  if command -v setsid >/dev/null 2>&1 && setsid -w true >/dev/null 2>&1; then
    REMOTE_METHOD="askpass"
  fi
}

# expect 驱动脚本：独立成文件（不走 stdin），保证并行自检时多进程互不干扰。
build_expect_runner() {
  cat > "$RUNNER_FILE" <<'EXPECT_EOF'
set timeout $env(EXP_TIMEOUT)
set host  $env(EXP_HOST)
set cmd   $env(EXP_CMD)
set user  $env(EXP_USER)
set pass  $env(EXP_PASS)
set port  $env(EXP_PORT)
set logf  $env(EXP_LOG)
set cto   $env(EXP_CTIMEOUT)

# 防御：远端命令为空时 ssh 会开一个交互式 shell 后立即 EOF 退出（rc=0、零输出），
# 表现为「连接成功但公钥为空」，极难排查。这里直接拦下。
if { [string length $cmd] < 5 } {
    puts stderr "FATAL: EXP_CMD 长度异常（[string length $cmd]），远端命令为空"
    exit 91
}

log_user 0
if { $logf ne "/dev/null" } { log_file -noappend $logf }

# 参数保持最小化：只做「不因首次连接的主机指纹而中断」和超时控制，
# 认证相关选项一律交给 ssh 自己协商，行为与人工敲 ssh 保持一致。
# 曾加的 NumberOfPasswordPrompts / PreferredAuthentications / PubkeyAuthentication
# 组合，会在只开放 keyboard-interactive 的服务端上让 ssh 静默挂起（零输出）。
spawn -noecho ssh -p $port \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=$cto \
    "$user@$host" $cmd

set nprompt 0
expect {
    # 密码/口令提示。放宽到 password 前缀，兼容 "Password:"、"omm@x's password:"、
    # "Enter passphrase for key" 等各种写法。
    -re "(?i)password|passphrase" {
        incr nprompt
        if { $nprompt > 2 } {
            puts stderr "PASSWORD_REJECTED: 连续 $nprompt 次被要求输入密码，密码可能不正确"
            catch { exec kill [exp_pid] }
            exit 126
        }
        send -- "$pass\r"
        exp_continue
    }
    -re "(?i)yes/no" { send -- "yes\r";  exp_continue }

    # 超时：把已收到的内容原样打出来，便于定位到底卡在哪一步
    timeout {
        puts stderr "TIMEOUT: ${timeout}s 内未出现可识别的密码提示"
        puts stderr "---- 已收到的输出（begin） ----"
        puts stderr $expect_out(buffer)
        puts stderr "---- 已收到的输出（end） ----"
        catch { exec kill [exp_pid] }
        exit 124
    }
    eof { }
}

catch wait result
if { [llength $result] >= 4 } { exit [lindex $result 3] }
exit 1
EXPECT_EOF
  chmod 700 "$RUNNER_FILE" 2>/dev/null || true
}

# run_remote <ip> <script_text> <logfile>
# 把脚本 base64 后送到远端 bash 执行，返回远端脚本的退出码。
# 本机节点直接本地执行，不走 ssh 回环。
run_remote() {
  local ip="$1" script="$2" logf="${3:-/dev/null}"
  local b64

  # 本机节点：直接本地执行，不走 ssh 回环
  if can_run_local "$ip"; then
    bash -c "$script" > "$logf" 2>&1
    return $?
  fi

  b64=$(printf '%s\n' "$script" | base64 | tr -d '\n')

  if [ "$REMOTE_METHOD" = "askpass" ]; then
    # 首选：setsid 让 ssh 脱离控制终端，触发 SSH_ASKPASS 读取密码。
    # 已有可用公钥时 ssh 会先用公钥，不会调用 askpass，速度更快。
    local keyopt=()
    if [ -f "$HOME/.ssh/id_rsa" ]; then
      keyopt=(-i "$HOME/.ssh/id_rsa" -o IdentitiesOnly=yes)
    fi
    SSH_ASKPASS="$ASKPASS_SH" \
    SSH_ASKPASS_REQUIRE=force \
    DISPLAY="${DISPLAY:-:0}" \
    setsid -w ssh -p "$SSH_PORT" \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout="$CONNECT_TIMEOUT" \
        "${keyopt[@]}" \
        "$SSH_USER@$ip" "echo $b64 | base64 -d | bash" \
        < /dev/null > "$logf" 2>&1
    return $?
  fi

  # 回退：expect
  EXP_HOST="$ip" \
  EXP_CMD="echo $b64 | base64 -d | bash" \
  EXP_LOG="$logf" \
  EXP_USER="$SSH_USER" \
  EXP_PASS="$SSH_PASS" \
  EXP_PORT="$SSH_PORT" \
  EXP_TIMEOUT="$EXP_TIMEOUT" \
  EXP_CTIMEOUT="$CONNECT_TIMEOUT" \
  expect -f "$RUNNER_FILE"
}

tail_log() { sed -e 's/\r$//' "$1" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 6 | sed -e 's/^/       /' -e 's/\x1b\[[0-9;]*m//g'; }

# 自检失败原因的中文映射
why_cn() {
  case "$1" in
    hostkey)         echo "主机指纹缺失" ;;
    hostkey-changed) echo "主机指纹已变更" ;;
    too-many-keys)   echo "本地密钥过多" ;;
    auth-denied)     echo "公钥认证被拒" ;;
    conn-refused)    echo "端口未开放" ;;
    no-route)        echo "网络不可达" ;;
    timeout)         echo "连接超时" ;;
    *)               echo "未知原因" ;;
  esac
}

# ------------------------------ 远端脚本模板 ----------------------------------
# 阶段2：初始化 .ssh + 生成密钥 + 回传公钥
INIT_SCRIPT=$(cat <<'EOS'
set -u
umask 077
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

if [ -s "$HOME/.ssh/id_rsa.pub" ] && [ -f "$HOME/.ssh/id_rsa" ]; then
    echo "KEY_EXIST=1"
else
    rm -f "$HOME/.ssh/id_rsa" "$HOME/.ssh/id_rsa.pub"
    if ! ssh-keygen -q -t rsa -b 2048 -N "" -C "omm@$(hostname -s 2>/dev/null || hostname)" -f "$HOME/.ssh/id_rsa"; then
        echo "KEYGEN_FAILED=1"; exit 11
    fi
    echo "KEY_EXIST=0"
fi

chmod 600 "$HOME/.ssh/id_rsa"
chmod 644 "$HOME/.ssh/id_rsa.pub"

echo "===PUB-BEGIN==="
cat "$HOME/.ssh/id_rsa.pub"
echo "===PUB-END==="
EOS
)

# 阶段4：追加并去重 authorized_keys（__B64__ 为公钥集合的 base64）
DIST_TMPL=$(cat <<'EOS'
set -u
umask 077
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

AK="$HOME/.ssh/authorized_keys"
if [ -f "$AK" ]; then
    cp -f "$AK" "$AK.bak.$(date +%Y%m%d%H%M%S)"
fi
touch "$AK"

TMPK=/tmp/.omm_keys.$$
TMPA=/tmp/.omm_ak.$$
printf '%s' '__B64__' | base64 -d > "$TMPK" || { rm -f "$TMPK"; exit 12; }

cat "$TMPK" >> "$AK"
awk 'NF>=2 && !seen[$1" "$2]++' "$AK" > "$TMPA" && mv -f "$TMPA" "$AK"
rm -f "$TMPK"

chmod 600 "$AK"
echo "AK_LINES=$(grep -c . "$AK")"

# 写入 ~/.ssh/config 片段
# 作用：这些集群主机强制只用 id_rsa，避免 omm 家目录或 ssh-agent 里存在
#       多个密钥时，客户端逐个尝试触发 "Too many authentication failures"。
CFG="$HOME/.ssh/config"
touch "$CFG"; chmod 600 "$CFG"
sed -i '/# >>> omm-ssh-trust >>>/,/# <<< omm-ssh-trust <<</d' "$CFG"
cat >> "$CFG" <<'CFGEOF'
# >>> omm-ssh-trust >>>
Host pr-db-* 10.11.139.*
    IdentitiesOnly yes
    IdentityFile ~/.ssh/id_rsa
# <<< omm-ssh-trust <<<
CFGEOF
echo "SSH_CONFIG=ok"
EOS
)

# 阶段5：写入 /etc/hosts 标记区块
#   __B64__ 区块内容 / __SUDOPASS__ 提权密码 / __NAMES__ 主机名清单
#   先做预探测：若主机名已全部可解析（例如运维已手工写入），直接跳过，
#   不再强求 omm 具备 sudo —— 很多生产环境 omm 并无提权权限。
HOSTS_TMPL=$(cat <<'EOS'
set -u

# ---- 预探测：主机名是否已全部可解析 ----
pre_ok=0; pre_bad=0; pre_badlist=""
for h in __NAMES__; do
    if getent hosts "$h" 2>/dev/null | grep -q . || \
       grep -qE "^[^#]*[[:space:]]$h([[:space:]]|$)" /etc/hosts 2>/dev/null; then
        pre_ok=$((pre_ok+1))
    else
        pre_bad=$((pre_bad+1)); pre_badlist="$pre_badlist $h"
    fi
done

if [ "$pre_bad" -eq 0 ]; then
    echo "HOSTS_ALREADY=1"
    echo "HOSTS_RESOLVE=${pre_ok}/0"
    exit 0
fi
echo "HOSTS_ALREADY=0"
echo "HOSTS_PRE_BAD=$pre_badlist"

# ---- 需要补写：走 sudo ----
BLOCK=/tmp/.omm_hosts.$$
printf '%s' '__B64__' | base64 -d > "$BLOCK" || { rm -f "$BLOCK"; exit 13; }

if printf '%s\n' '__SUDOPASS__' | sudo -S -p '' sh -c \
     "sed -i '/# >>> omm-ssh-trust >>>/,/# <<< omm-ssh-trust <<</d' /etc/hosts; cat $BLOCK >> /etc/hosts; chmod 644 /etc/hosts" 2>/dev/null; then
    rm -f "$BLOCK"
    echo "HOSTS_UPDATED=1"
else
    rm -f "$BLOCK"
    echo "HOSTS_UPDATED=0"
    echo "SUDO_FAILED=1"
    exit 21
fi

# 写入后重新校验，以 getent 实际解析为准
ok=0; bad=0; badlist=""
for h in __NAMES__; do
    if getent hosts "$h" 2>/dev/null | grep -q . || \
       grep -qE "^[^#]*[[:space:]]$h([[:space:]]|$)" /etc/hosts 2>/dev/null; then
        ok=$((ok+1))
    else
        bad=$((bad+1)); badlist="$badlist $h"
    fi
done
echo "HOSTS_RESOLVE=${ok}/${bad}"
[ "$bad" -eq 0 ] || { echo "HOSTS_BADLIST=$badlist"; exit 22; }
EOS
)

# 阶段6：刷新 known_hosts
#   __TARGETS__ 同时包含 IP 与主机名 —— 只扫 IP 会导致用户用主机名登录时
#   找不到条目（BatchMode 下不会询问 yes/no，直接 "Host key verification failed"）。
KEYS_TMPL=$(cat <<'EOS'
set -u
KH="$HOME/.ssh/known_hosts"
mkdir -p "$HOME/.ssh"
touch "$KH"; chmod 600 "$KH"
for h in __TARGETS__; do
    # 先清除可能过期的旧指纹（机器重装后指纹变化，会导致 REMOTE HOST IDENTIFICATION CHANGED）
    ssh-keygen -R "$h" >/dev/null 2>&1 || true
    ssh-keygen -R "[$h]:__PORT__" >/dev/null 2>&1 || true
    ssh-keyscan -T 5 -p __PORT__ "$h" 2>/dev/null >> "$KH"
done
sort -u "$KH" -o "$KH"
echo "KH_LINES=$(grep -c . "$KH")"
echo "KH_HOSTS=$(awk '{print $1}' "$KH" 2>/dev/null | sort -u | wc -l | tr -d ' ')"
EOS
)

# 阶段7：本机 -> 全网连通性自检（__TARGETS__ / __PORT__ / __TOKEN__）
#   自检必须复刻用户的真实登录条件：走真实 known_hosts、只用 id_rsa。
#   用 StrictHostKeyChecking=no + UserKnownHostsFile=/dev/null 会把真实障碍掩盖掉。
VERIFY_TMPL=$(cat <<'EOS'
set -u
me=$(hostname -s 2>/dev/null || hostname)
myips=" $(hostname -I 2>/dev/null) $(hostname -i 2>/dev/null) "
tot=0; fail=0
for t in __TARGETS__; do
    # 跳过本机：主机名命中，或目标恰好是本机的某个 IP
    [ "$t" = "$me" ] && continue
    case "$myips" in *" $t "*) continue ;; esac
    tot=$((tot+1))
    out=$(ssh -q -p __PORT__ \
         -o BatchMode=yes \
         -o StrictHostKeyChecking=no \
         -o IdentitiesOnly=yes \
         -i "$HOME/.ssh/id_rsa" \
         -o ConnectTimeout=8 \
         "$t" 'echo __TOKEN__' 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '__TOKEN__'; then
        echo "CASE|OK|$me|$t"
    else
        case "$out" in
            *"REMOTE HOST IDENTIFICATION HAS CHANGED"*) why="hostkey-changed" ;;
            *"Host key verification failed"*)           why="hostkey" ;;
            *"Too many authentication failures"*)       why="too-many-keys" ;;
            *"Permission denied"*)                      why="auth-denied" ;;
            *"Connection refused"*)                     why="conn-refused" ;;
            *"No route to host"*)                       why="no-route" ;;
            *"timed out"*)                              why="timeout" ;;
            *)                                          why="unknown" ;;
        esac
        msg=$(printf '%s' "$out" | tr '\n' ' ' | tr -s ' ' | cut -c1-110)
        echo "CASE|FAIL|$me|$t|$why|$msg"
        fail=$((fail+1))
    fi
done
echo "SUMMARY|$me|$tot|$fail"
# 留一点时间让尾部输出刷到网络：脚本 exit 后 ssh 会立即关闭连接，
# 最后一块缓冲输出可能来不及送达（实测会导致 SUMMARY 丢失）。
sleep 0.3
if [ "$fail" -eq 0 ]; then exit 0; else exit 1; fi
EOS
)

# ------------------------------ 工具函数 --------------------------------------
env_check() {
  local miss=0 c
  for c in ssh base64 sed awk tee date mktemp sort grep; do
    command -v "$c" >/dev/null 2>&1 || { log "${C_R}[缺失]${C_0} 命令 $c 不可用"; miss=1; }
  done
  # expect 仅在回退通道下才需要
  if [ "${REMOTE_METHOD:-expect}" != "askpass" ] && ! command -v expect >/dev/null 2>&1; then
    log "${C_R}[缺失]${C_0} expect 未安装，且 setsid 不可用 —— yum install -y expect"
    miss=1
  fi
  [ "$miss" -eq 0 ] || exit 1
}

crlf_check() {
  case "$(head -c 200 "$0" 2>/dev/null | tr -d '\n')" in
    *$'\r'*) log "${C_R}[中止]${C_0} 脚本为 CRLF 换行，请先执行: sed -i 's/\r$//' \"$0\""; exit 1 ;;
  esac
}

build_hosts_block() {
  local e out
  out="# >>> omm-ssh-trust >>>"
  for e in "${HOSTS_LIST[@]}"; do
    # shellcheck disable=SC2086
    set -- $e
    out="$out
$2 $1"
  done
  printf '%s\n%s\n' "$out" "# <<< omm-ssh-trust <<<"
}

join_hostnames() { local e n; n=""; for e in "${HOSTS_LIST[@]}"; do set -- $e; n="$n $1"; done; printf '%s' "${n# }"; }
join_ips()       { local e a; a=""; for e in "${HOSTS_LIST[@]}"; do set -- $e; a="$a $2"; done; printf '%s' "${a# }"; }

# ------------------------------ 主流程 ----------------------------------------
MODE="full"
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--check) MODE="check" ;;
    -H|--hosts) MODE="hosts" ;;
    -h|--help)  usage; exit 0 ;;
    *) printf '未知参数: %s\n' "$1"; usage; exit 2 ;;
  esac
  shift
done

crlf_check
detect_remote_method
prepare_askpass
env_check
build_expect_runner

EXEC_NODE="$(local_ip_label)"

raw "=================================================================="
raw " omm SSH 全网状互信部署  v$SCRIPT_VERSION"
raw " 节点数 : ${#HOSTS_LIST[@]}     执行用户: $SSH_USER     端口: $SSH_PORT     模式: $MODE"
raw " 通道   : $([ "$REMOTE_METHOD" = "askpass" ] && echo 'SSH_ASKPASS + setsid（无 pty 交互）' || echo 'expect（回退模式）')"
if [ -n "$EXEC_NODE" ] && [ "$CUR_USER" = "$SSH_USER" ]; then
  raw " 执行节点: $EXEC_NODE（本机·本地直连，不占用 ssh 回环）"
elif [ -n "$EXEC_NODE" ]; then
  raw " 执行节点: $EXEC_NODE（本机，但当前用户为 $CUR_USER）"
  raw " ${C_Y}[注意]${C_0} 非 $SSH_USER 执行时本机节点将改走 ssh 回环，建议 su - $SSH_USER 后重跑"
else
  raw " 执行节点: $(hostname 2>/dev/null || echo unknown)（外部控制机·全部走 ssh）"
fi
raw " 日志   : $LOG_FILE"
raw "=================================================================="

declare -a OK_NODES=()
declare -a BAD_NODES=()
NODE_RC=0
FIRST_HOST="$(join_hostnames | awk '{print $1}')"

# --hosts 模式：只补写 /etc/hosts，预置全量节点并跳过密钥相关阶段
SKIP_KEYSTAGES=0
if [ "$MODE" = "hosts" ]; then
  SKIP_KEYSTAGES=1
  for entry in "${HOSTS_LIST[@]}"; do
    set -- $entry
    OK_NODES+=("$1 $2")
  done
  log "${C_Y}[模式]${C_0} 仅补写 /etc/hosts，跳过密钥生成与 authorized_keys 分发"
fi
if [ "$MODE" = "check" ]; then
  # check 模式同样需要遍历全部节点，但仅用于探测，不代表互信已建立
  for entry in "${HOSTS_LIST[@]}"; do
    set -- $entry
    OK_NODES+=("$1 $2")
  done
  log "${C_Y}[模式]${C_0} 仅连通性自检，本次不修改任何远端配置"
fi

if [ "$MODE" != "check" ]; then

if [ "$SKIP_KEYSTAGES" != "1" ]; then

  # ---------- 阶段 2 ----------
  stage "阶段 2/7  初始化 .ssh 目录并收集各节点公钥"
  : > "$WORK_DIR/keys_raw.txt"
  for entry in "${HOSTS_LIST[@]}"; do
    set -- $entry
    name=$1; ip=$2
    logf="$WORK_DIR/init_${ip}.log"
    printf '  -> %-14s %-15s ' "$name" "$ip"
    if run_remote "$ip" "$INIT_SCRIPT" "$logf"; then
      pub=$(sed -n '/===PUB-BEGIN===/,/===PUB-END===/p' "$logf" | sed -e '1d' -e '$d' | tr -d '\r' | sed '/^[[:space:]]*$/d')
      if [ -n "$pub" ]; then
        printf '%s\n' "$pub" >> "$WORK_DIR/keys_raw.txt"
        OK_NODES+=("$name $ip")
        kept=$(sed -n 's/^KEY_EXIST=//p' "$logf" | tail -1)
        if [ "$kept" = "1" ]; then tag="沿用已有密钥"; else tag="新生成密钥"; fi
        printf '%sOK%s  %s  %s\n' "$C_G" "$C_0" "$tag" "$(printf '%s' "$pub" | awk '{print substr($2,1,18)"..."}')" | tee -a "$LOG_FILE"
      else
        BAD_NODES+=("$name $ip"); NODE_RC=1
        sz=$(wc -c < "$logf" 2>/dev/null | tr -d ' ' || echo 0)
        if [ "${sz:-0}" -eq 0 ]; then
          printf '%sFAIL%s  公钥为空，且会话零输出（怀疑远端命令未执行）\n' "$C_R" "$C_0" | tee -a "$LOG_FILE"
        else
          printf '%sFAIL%s  公钥为空（会话输出 %s 字节，未匹配 ===PUB-BEGIN===）\n' "$C_R" "$C_0" "$sz" | tee -a "$LOG_FILE"
        fi
        tail_log "$logf"
      fi
    else
      rc=$?
      BAD_NODES+=("$name $ip"); NODE_RC=1
      case "$rc" in
        126) why="密码被连续拒绝，密码可能不正确" ;;
        124) why="连接超时，未收到可识别的密码提示" ;;
        255) why="连接或认证失败" ;;
        91)  why="远端命令为空（EXP_CMD 传递失败）" ;;
        11)  why="远端生成密钥失败" ;;
        *)   why="连接或初始化失败" ;;
      esac
      printf '%sFAIL%s  %s (rc=%s)\n' "$C_R" "$C_0" "$why" "$rc" | tee -a "$LOG_FILE"
      tail_log "$logf"
    fi
  done

  if [ "${#OK_NODES[@]}" -eq 0 ]; then
    log "${C_R}[中止]${C_0} 无任何节点采集成功，请检查网络/账号/密码后重试。"
    exit 1
  fi

  # ---------- 阶段 3 ----------
  stage "阶段 3/7  合并公钥并去重"
  awk 'NF>=2 && !seen[$1" "$2]++' "$WORK_DIR/keys_raw.txt" > "$WORK_DIR/keys_all.txt"
  KEYCOUNT=$(grep -c . "$WORK_DIR/keys_all.txt")
  log "  采集成功节点: ${#OK_NODES[@]} / ${#HOSTS_LIST[@]}    唯一公钥数: $KEYCOUNT"
  if [ "$KEYCOUNT" -ne "${#OK_NODES[@]}" ]; then
    log "  ${C_Y}[注意]${C_0} 唯一公钥数与节点数不一致，可能存在重复密钥（同一镜像克隆），不影响互信。"
  fi

  # ---------- 阶段 4 ----------
  stage "阶段 4/7  分发统一 authorized_keys（全网状互信）"
  B64_KEYS=$(base64 < "$WORK_DIR/keys_all.txt" | tr -d '\n')
  DIST_SCRIPT=${DIST_TMPL//__B64__/$B64_KEYS}
  for entry in "${OK_NODES[@]}"; do
    set -- $entry
    name=$1; ip=$2
    logf="$WORK_DIR/dist_${ip}.log"
    printf '  -> %-14s %-15s ' "$name" "$ip"
    if run_remote "$ip" "$DIST_SCRIPT" "$logf"; then
      lines=$(sed -n 's/^AK_LINES=//p' "$logf" | tail -1)
      printf '%sOK%s  authorized_keys=%s 条\n' "$C_G" "$C_0" "${lines:-?}" | tee -a "$LOG_FILE"
    else
      rc=$?; NODE_RC=1
      printf '%sFAIL%s  rc=%s\n' "$C_R" "$C_0" "$rc" | tee -a "$LOG_FILE"
      tail_log "$logf"
    fi
  done

fi   # ← 结束 SKIP_KEYSTAGES 保护块（阶段 2/3/4）

  # ---------- 阶段 5 ----------
  stage "阶段 5/7  检查 /etc/hosts 主机名映射（缺失才写入）"
  if [ "$WRITE_HOSTS" != "1" ]; then
    log "  已跳过（WRITE_HOSTS=0）"
    HOSTS_ALL_OK=0
  elif [ "${#OK_NODES[@]}" -eq 0 ]; then
    log "  ${C_R}跳过${C_0} 无可用节点"
    HOSTS_ALL_OK=0
  else
    HOSTS_BLOCK=$(build_hosts_block)
    B64_HOSTS=$(printf '%s\n' "$HOSTS_BLOCK" | base64 | tr -d '\n')
    HOSTS_SCRIPT=${HOSTS_TMPL//__B64__/$B64_HOSTS}
    HOSTS_SCRIPT=${HOSTS_SCRIPT//__NAMES__/$(join_hostnames)}
    HOSTS_SCRIPT=${HOSTS_SCRIPT//__SUDOPASS__/$SUDO_PASS}
    HOSTS_ALL_OK=1
    HOSTS_WARN=""
    for entry in "${OK_NODES[@]}"; do
      set -- $entry
      name=$1; ip=$2
      logf="$WORK_DIR/hosts_${ip}.log"
      printf '  -> %-14s %-15s ' "$name" "$ip"
      if run_remote "$ip" "$HOSTS_SCRIPT" "$logf"; then
        res=$(sed -n 's/^HOSTS_RESOLVE=//p' "$logf" | tail -1)
        already=$(sed -n 's/^HOSTS_ALREADY=//p' "$logf" | tail -1)
        if [ "$already" = "1" ]; then
          printf '%sOK%s  主机名已可解析（%s），跳过写入\n' "$C_G" "$C_0" "${res:-?}" | tee -a "$LOG_FILE"
        else
          printf '%sOK%s  写入并解析正常（成功/失败=%s）\n' "$C_G" "$C_0" "${res:-?}" | tee -a "$LOG_FILE"
        fi
      else
        rc=$?
        HOSTS_ALL_OK=0
        if [ "$rc" -eq 21 ]; then
          pre=$(sed -n 's/^HOSTS_PRE_BAD=//p' "$logf" | tail -1)
          printf '%sWARN%s omm 无 sudo，且未解析:%s（请用 root 手工补写）\n' "$C_Y" "$C_0" "${pre:-?}" | tee -a "$LOG_FILE"
        elif [ "$rc" -eq 22 ]; then
          bl=$(sed -n 's/^HOSTS_BADLIST=//p' "$logf" | tail -1)
          printf '%sWARN%s 已写入但解析异常，未解析:%s\n' "$C_Y" "$C_0" "${bl:-?}" | tee -a "$LOG_FILE"
          HOSTS_WARN="$HOSTS_WARN $name"
        else
          printf '%sWARN%s rc=%s\n' "$C_Y" "$C_0" "$rc" | tee -a "$LOG_FILE"
          tail_log "$logf"
        fi
      fi
    done
  fi

  # ---------- 阶段 6 ----------
  stage "阶段 6/7  刷新 known_hosts（消除首次连接指纹提示）"
  # hosts 未全部生效时主机名不可解析，只扫 IP，避免 ssh-keyscan 逐个等超时
  if [ "$HOSTS_ALL_OK" = "1" ]; then
    KEYS_TARGETS="$(join_ips) $(join_hostnames)"
  else
    KEYS_TARGETS="$(join_ips)"
  fi
  KEYS_SCRIPT=${KEYS_TMPL//__TARGETS__/$KEYS_TARGETS}
  KEYS_SCRIPT=${KEYS_SCRIPT//__PORT__/$SSH_PORT}
  for entry in "${OK_NODES[@]}"; do
    set -- $entry
    name=$1; ip=$2
    logf="$WORK_DIR/scan_${ip}.log"
    printf '  -> %-14s %-15s ' "$name" "$ip"
    if run_remote "$ip" "$KEYS_SCRIPT" "$logf"; then
      n=$(sed -n 's/^KH_LINES=//p' "$logf" | tail -1)
      kh=$(sed -n 's/^KH_HOSTS=//p' "$logf" | tail -1)
      # keyscan 一条都没拿到时不能报 OK，否则会掩盖 sshd/网络问题
      if [ "${kh:-0}" = "0" ]; then
        printf '%sWARN%s known_hosts 为空（ssh-keyscan 未取得任何主机密钥）\n' "$C_Y" "$C_0" | tee -a "$LOG_FILE"
      else
        printf '%sOK%s  known_hosts=%s 条 / %s 个主机\n' "$C_G" "$C_0" "${n:-?}" "$kh" | tee -a "$LOG_FILE"
      fi
    else
      printf '%sWARN%s 跳过（不影响互信）\n' "$C_Y" "$C_0" | tee -a "$LOG_FILE"
    fi
  done
else
  # check 模式：未写 /etc/hosts，自检一律用 IP 直连，不依赖解析状态
  HOSTS_ALL_OK=0
fi

# ---------- 阶段 7 ----------
VERIFY_FAIL_TOTAL=0
VERIFY_TOTAL=0
VERIFY_DONE=0
if [ "$DO_VERIFY" != "1" ]; then
  stage "阶段 7/7  连通性自检（已跳过 DO_VERIFY=0）"
elif [ "${#OK_NODES[@]}" -eq 0 ]; then
  stage "阶段 7/7  连通性自检"
  log "  ${C_R}[跳过]${C_0} 无可测节点，互信尚未建立。"
else
  VERIFY_DONE=1
  if [ "$MODE" = "check" ]; then
    stage "阶段 7/7  连通性探测（只读模式·不改任何配置）"
  else
    stage "阶段 7/7  全网连通性自检（主机名 + 公钥认证）"
  fi
  if [ "$HOSTS_ALL_OK" = "1" ]; then
    TARGETS=$(join_hostnames); VERIFY_MODE="hostname"
  else
    TARGETS=$(join_ips); VERIFY_MODE="ip"
    if [ "$MODE" = "check" ]; then
      log "  ${C_D}只读模式，统一用 IP 直连探测，不依赖 /etc/hosts${C_0}"
    else
      log "  ${C_Y}[注意]${C_0} /etc/hosts 未全部生效，改用 IP 进行自检。"
    fi
  fi
  VERIFY_SCRIPT=${VERIFY_TMPL//__TARGETS__/$TARGETS}
  VERIFY_SCRIPT=${VERIFY_SCRIPT//__PORT__/$SSH_PORT}
  VERIFY_SCRIPT=${VERIFY_SCRIPT//__TOKEN__/OMM_SSH_OK}

  log "  自检方式: $VERIFY_MODE + 公钥免密；并行模式: $VERIFY_PARALLEL"
  if [ "$VERIFY_PARALLEL" = "1" ]; then
    for entry in "${OK_NODES[@]}"; do
      set -- $entry
      run_remote "$2" "$VERIFY_SCRIPT" "$WORK_DIR/verify_$2.log" >/dev/null 2>&1 &
    done
    wait
  else
    i=0
    for entry in "${OK_NODES[@]}"; do
      set -- $entry
      i=$((i+1))
      printf '  [%02d/%02d] %s 自检中...\n' "$i" "${#OK_NODES[@]}" "$1"
      run_remote "$2" "$VERIFY_SCRIPT" "$WORK_DIR/verify_$2.log" >/dev/null 2>&1
    done
  fi

  for entry in "${OK_NODES[@]}"; do
    set -- $entry
    logf="$WORK_DIR/verify_$2.log"
    [ -f "$logf" ] || { log "  ${C_R}FAIL${C_0} $1 无自检输出"; VERIFY_FAIL_TOTAL=$((VERIFY_FAIL_TOTAL+1)); continue; }

    # 以 CASE 行统计为准，不依赖末行 SUMMARY：
    # ssh 会话在远端脚本 exit 时立即关闭，最后一块缓冲输出可能丢失，
    # 导致 SUMMARY 收不到而被误判为「自检未完成」（实测 10 台里 9 台如此）。
    ok_n=$(sed -e 's/\r$//' "$logf" | grep -c '^CASE|OK|' 2>/dev/null || true)
    fail_n=$(sed -e 's/\r$//' "$logf" | grep -c '^CASE|FAIL|' 2>/dev/null || true)
    ok_n=${ok_n:-0}; fail_n=${fail_n:-0}
    tot_n=$((ok_n + fail_n))

    if [ "$tot_n" -gt 0 ]; then
      VERIFY_TOTAL=$((VERIFY_TOTAL+tot_n))
      VERIFY_FAIL_TOTAL=$((VERIFY_FAIL_TOTAL+fail_n))
      if [ "$fail_n" -eq 0 ]; then
        printf '  %-14s %sOK%s    测试 %s 条，全部通过\n' "$1" "$C_G" "$C_0" "$tot_n" | tee -a "$LOG_FILE"
      else
        printf '  %-14s %sFAIL%s  测试 %s 条，成功 %s，失败 %s\n' "$1" "$C_R" "$C_0" "$tot_n" "$ok_n" "$fail_n" | tee -a "$LOG_FILE"
        sed -e 's/\r$//' "$logf" | grep '^CASE|FAIL|' | while IFS='|' read -r _a _b _me tgt why msg; do
          printf '      %-14s %-14s %s\n' "$tgt" "$(why_cn "$why")" "$msg"
        done | tee -a "$LOG_FILE"
      fi
    else
      printf '  %-14s %sFAIL%s  自检未完成（无任何结果行）\n' "$1" "$C_R" "$C_0" | tee -a "$LOG_FILE"
      tail_log "$logf"
      VERIFY_FAIL_TOTAL=$((VERIFY_FAIL_TOTAL+1))
    fi
  done
fi

# ------------------------------ 汇总 ------------------------------------------
# 判定原则：必须同时满足「确实做成了事」+「没有任何失败」，不能只判后者。
FINAL_OK=0
FAIL_REASON=""

if [ "$MODE" = "check" ]; then
  if [ "$VERIFY_DONE" != "1" ]; then
    FAIL_REASON="自检未执行"
  elif [ "$VERIFY_TOTAL" -eq 0 ]; then
    FAIL_REASON="无任何有效连接，互信尚未建立"
  elif [ "$VERIFY_FAIL_TOTAL" -gt 0 ]; then
    FAIL_REASON="${VERIFY_FAIL_TOTAL} 条连接失败"
  else
    FINAL_OK=1
  fi
else
  if [ "${#OK_NODES[@]}" -eq 0 ]; then
    FAIL_REASON="互信未建立，0 台节点成功"
  elif [ "${#BAD_NODES[@]}" -gt 0 ]; then
    FAIL_REASON="${#BAD_NODES[@]} 台节点采集失败"
  elif [ "$NODE_RC" -ne 0 ]; then
    FAIL_REASON="authorized_keys 分发阶段存在失败节点"
  elif [ "$WRITE_HOSTS" = "1" ] && [ "$HOSTS_ALL_OK" != "1" ]; then
    FAIL_REASON="/etc/hosts 映射未全部生效"
  elif [ "$DO_VERIFY" = "1" ] && [ "$VERIFY_TOTAL" -eq 0 ]; then
    FAIL_REASON="自检无有效连接"
  elif [ "$VERIFY_FAIL_TOTAL" -gt 0 ]; then
    FAIL_REASON="${VERIFY_FAIL_TOTAL} 条连接失败"
  else
    FINAL_OK=1
  fi
fi

raw ""
raw "========================== 执行结果汇总 =========================="
case "$MODE" in
  full)  raw " 执行模式   : 全流程部署" ;;
  hosts) raw " 执行模式   : 仅补写 /etc/hosts" ;;
  *)     raw " 执行模式   : 只读自检（未修改任何配置）" ;;
esac
raw " 目标节点   : ${#HOSTS_LIST[@]} 台"

if [ "$MODE" != "check" ]; then
  raw " 互信成功   : ${#OK_NODES[@]} / ${#HOSTS_LIST[@]} 台"
  if [ "${#BAD_NODES[@]}" -gt 0 ]; then
    raw " 采集失败   : ${#BAD_NODES[@]} 台 -> ${BAD_NODES[*]}"
  fi
  if [ "$WRITE_HOSTS" != "1" ]; then
    raw " hosts 映射 : 已跳过（WRITE_HOSTS=0）"
  elif [ "$HOSTS_ALL_OK" = "1" ]; then
    raw " hosts 映射 : 全部节点已写入，getent 解析通过"
  else
    raw " hosts 映射 : ${C_Y}未全部生效${C_0}"
  fi
fi

if [ "$VERIFY_DONE" = "1" ]; then
  raw " 自检连接   : 测试 ${VERIFY_TOTAL} 条，失败 ${VERIFY_FAIL_TOTAL} 条"
else
  raw " 自检连接   : 未执行"
fi

if [ "$FINAL_OK" = "1" ]; then
  if [ "$MODE" = "check" ]; then
    raw " 结论       : ${C_G}自检通过${C_0}  —— 现有公钥免密可正常工作"
  else
    raw " 结论       : ${C_G}全部通过${C_0}  —— ${#HOSTS_LIST[@]} 台 $SSH_USER 用户已实现全网状免密互信"
  fi
else
  raw " 结论       : ${C_R}未通过${C_0}  —— $FAIL_REASON"
fi
raw " 日志文件   : $LOG_FILE"
raw " 临时目录   : $WORK_DIR"
raw "=================================================================="

if [ "$FINAL_OK" != "1" ]; then
  raw ""
  if [ "$MODE" = "check" ]; then
    raw " 提示: 若当前尚未执行过部署，请直接运行 $0（不要加 --check）。"
  else
    raw " 排查建议:"
    raw "   * 连接/认证失败  -> 确认 omm 密码、sshd 是否允许密码登录、网络可达"
    raw "   * hosts 无法写入 -> omm 缺 sudo 时，改用 root 执行: $0 --hosts"
    raw "   * 仅 hosts 未生效 -> 单独补写: $0 --hosts"
    raw "   * 逐台详情       -> 查看 $WORK_DIR 下对应节点的 .log"
  fi
fi

raw ""
raw "常用验证命令（在任意一台 DB 上以 $SSH_USER 执行）:"
raw "  getent hosts $FIRST_HOST        # 先确认主机名能解析"
raw "  ssh $FIRST_HOST hostname"
raw "  for h in $(join_hostnames); do printf '%-14s ' \$h; ssh -o BatchMode=yes -o ConnectTimeout=5 \$h hostname || echo FAIL; done"
raw ""
raw " 说明: 上面这些主机已在 ~/.ssh/config 中限定 IdentitiesOnly + id_rsa，"
raw "       即使家目录存在多个密钥也不会触发 Too many authentication failures。"

[ "$FINAL_OK" = "1" ] && exit 0
exit 1

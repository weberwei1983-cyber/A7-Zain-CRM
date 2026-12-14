#!/bin/bash
# =============================================================================
#  check_3rdservice.sh — A7 ZAIN CRM 三方服务可用性巡检（进程 + 连接 + 读写）
#
#  执行环境 : 10.11.139.85 (pr-k8s01)，用户 bservice
#  部署位置 : /home/bservice/scripts/check_3rdservice.sh
#  依赖     : bash 4+ / ssh（免密优先，回退 expect + config.env CHECK_PASS）
#             ${BIN_PATH}/config.env          （共享配置：CHECK_USER/CHECK_PASS/KEEP_DAYS/RECP_LIST）
#             ${BIN_PATH}/smtp_send_mail.sh   （默认发信用；缺失则只出报告并提示）
#             远端节点：ps / ss / timeout / redis-cli（随 redis 安装，路径自动发现）
#
#  检查项（当前版本：redis；mq / nacos / minio 已留接口，等韦老板给逻辑后补）
#    ① 进程是否存在   redis-server / redis-sentinel 各 1 个
#                     缺失 → 严重，报告里明确写出「redis 进程缺失 + 节点 + 端口」
#    ② 服务是否可连接  端口监听 → 从 85 发 TCP 连接（不单独做 PING，读写测试已覆盖连通性）
#    ③ 架构与角色     现场是「Sentinel + 主从」：info replication 取 role / master_link_status
#                     （cluster_enabled=1 才按 Redis Cluster 查 cluster_state，自动适配）
#    ④ 是否可读写     master 上 SET（EX 60）+ GET 读回 → 各 replica GET 同一 key 验证复制 → DEL
#                     从节点 READONLY 属正常，不当故障；失败 → 严重「redis 服务不可读写」
#    ⑤ 哨兵是否正常   info sentinel 的 master0 行：status=ok、address 指向实际 master、slaves/sentinels 数
#                     （redis 有 requirepass 时需 REDIS_PASSWORD）
#
#  用法
#    ./check_3rdservice.sh                      # 检查 redis，出 HTML 报告并发送邮件（默认就发）
#    ./check_3rdservice.sh -m                   # 只出报告，不发信
#    ./check_3rdservice.sh --mail-on-alarm      # 改策略：有告警/严重才发（全绿不发，cron 高频跑用）
#    ./check_3rdservice.sh -n                   # 试运行：只打印准备做什么，不连服务器
#    ./check_3rdservice.sh --demo               # 生成演示报告（造数据，不连任何服务器）
#    ./check_3rdservice.sh --only redis         # 只跑 redis（默认，mq/nacos/minio 待接入）
#    ./check_3rdservice.sh -o /tmp/out          # 指定产物根目录
#    ./check_3rdservice.sh -r "a@x.com;b@y.com" # 指定收件人（默认 config.env 的 RECP_LIST）
#    ./check_3rdservice.sh -k 7                 # 历史任务目录保留 7 天（默认 KEEP_DAYS=3）
#    ./check_3rdservice.sh -p 7                 # 同上，-p 是 generateWSRReport.sh 的写法（天数可省略，省略=默认）
#    ./check_3rdservice.sh --no-prune           # 不清理历史任务目录
#    ./check_3rdservice.sh --redis-nodes "10.11.139.80:pr-k8m01:7002:27002 ..."  # 临时改节点表
#    ./check_3rdservice.sh --redis-pass 'xxx'   # redis 有 requirepass 时用（走 REDISCLI_AUTH，不上命令行）
#    ./check_3rdservice.sh -v                   # 详细日志（打印每条远端命令与实际输出）
#    ./check_3rdservice.sh -h                   # 帮助
#
#  产出（${OUTPUT_BASE}/3rdservice_check_<yyyyMMddHHMMSS>/）
#    check_3rdservice_<ts>.html    巡检报告（总览 + 节点矩阵 + 问题清单 + 全量明细）
#    check_3rdservice_<ts>.tsv     机读明细（service/node/ip/item/expected/actual/level/detail）
#    raw/redis_<ip>.txt            每台 redis 节点的原始采集输出（排障用，勿删）
#    log/check_3rdservice_<ts>.log 编排日志
#
#  判定口径（三档，与 WSR 报告一致：严重 > 告警 > 通过）
#    严重 CRIT : 进程缺失 / 端口未监听 / TCP 不通 / 集群非 ok / 读写失败 / 节点不可达
#    告警 WARN : 哨兵无响应（不影响读写，但主从切换能力受损）/ 进程重复 / 实际端口与预期不符
#    通过 OK   : 进程齐、端口通、集群 ok、读写成功、哨兵能列出主节点
#    待确认 UNK: 远端缺 redis-cli 等导致「无法验证」（不等于故障，报告里单列）
#
#  退出码 : 0 全部通过 | 1 仅有告警(WARN) | 2 存在严重(CRIT)
#           3 脚本/环境错误 | 4 发信失败
# =============================================================================

# 自举：保证跑在「真正的 bash」里（sh / dash / POSIX 模式都会重入 bash）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

VERSION="1.2.0"

# ---------------------------------------------------------------------------
# 0. 路径与共享配置
# ---------------------------------------------------------------------------
### 任务目录放哪（产物落在这里）
export SCRIPT_PATH="${SCRIPT_PATH:-/home/bservice/email}"
### 辅助脚本目录：config.env / smtp_send_mail.sh 实际所在位置
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"

### 共享配置文件查找顺序：显式 CONFIG_ENV > ${BIN_PATH}/config.env > 脚本自身目录/config.env
_SELF_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
if [ -z "${CONFIG_ENV:-}" ]; then
    if [ -r "${BIN_PATH}/config.env" ]; then
        CONFIG_ENV="${BIN_PATH}/config.env"
    elif [ -n "$_SELF_DIR" ] && [ -r "${_SELF_DIR}/config.env" ]; then
        CONFIG_ENV="${_SELF_DIR}/config.env"
    else
        CONFIG_ENV="${BIN_PATH}/config.env"
    fi
fi
export CONFIG_ENV
CONFIG_ENV_LOADED=0
if [ -r "$CONFIG_ENV" ]; then
    # shellcheck disable=SC1090
    if . "$CONFIG_ENV"; then
        CONFIG_ENV_LOADED=1
    else
        echo "警告：配置文件加载失败，改用脚本内置默认值：$CONFIG_ENV" >&2
    fi
fi

### 登录被检节点（默认与 generateServerCheck.sh 共用一套账号）
SSH_USER="${SSH_USER:-${CHECK_USER:-bservice}}"
SSH_PASS="${SSH_PASS:-${CHECK_PASS:-}}"
SSH_PORT="${SSH_PORT:-22}"
SSH_TIMEOUT="${SSH_TIMEOUT:-15}"
SSH_TMO=$(( SSH_TIMEOUT + 10 ))          # expect 侧总超时，留出登录+执行余量

### redis 节点表。格式：IP:主机名:redis-server端口:redis-sentinel端口，空格分隔
### 依据 2026-12-09 pr-k8m01 实测：redis-server 7002、redis-sentinel 27002（三节点同端口，集群惯例）
### 若 .81/.82 实际端口不同：改这里，或用 --redis-nodes / 环境变量 REDIS_NODES 覆盖
REDIS_NODES="${REDIS_NODES:-10.11.139.80:pr-k8m01:7002:27002 10.11.139.81:pr-k8m02:7002:27002 10.11.139.82:pr-k8m03:7002:27002}"
### 远端 redis-cli 首选路径（找不到时回退 command -v redis-cli）
REDIS_CLI_HINT="${REDIS_CLI_HINT:-/opt/redis-7.4.1/src/redis-cli}"
### redis 有 requirepass 时填这里（通过 REDISCLI_AUTH 传给 redis-cli，不出现在命令行/ps 里）
### 两个名字都认：REDIS_PASS（本脚本）与 REDIS_PASSWORD（应用侧配置常见写法）
REDIS_PASS="${REDIS_PASS:-${REDIS_PASSWORD:-}}"
### 认证信息来源（只记来源，不记密码本身；日志里要能一眼看出"到底配没配"）
PASS_SRC=""
[ -n "${REDIS_PASSWORD:-}" ] && PASS_SRC="config.env 的 REDIS_PASSWORD"
[ -n "$REDIS_PASS" ] && PASS_SRC="${PASS_SRC:-环境变量 REDIS_PASS}"
### 测试 key 前缀
REDIS_KEY_PREFIX="${REDIS_KEY_PREFIX:-A7:3RDCHK}"

### 产物根目录与保留天数
export OUTPUT_BASE="${OUTPUT_BASE:-${SCRIPT_PATH}}"
KEEP_DAYS="${KEEP_DAYS:-3}"

### 运行开关（参数解析会改）
DRY_RUN=0
DEMO=0
VERBOSE=0
DO_MAIL=1          # 默认发信（与 generateWSRReport.sh 一致：跑完就把报告发出去）
MAIL_ON_ALARM=0    # 1=改成「有告警才发」（--mail-on-alarm）
MAIL_GIVEN=0       # 用户是否显式指定过发信策略（--demo 下用来抑制误发）
DO_PRUNE=1
ONLY_SVC="redis"
RECP_TO="${RECP_TO:-}"
START_TS="$(date '+%Y-%m-%d %H:%M:%S')"
TS="$(date '+%Y%m%d%H%M%S')"

# ---------------------------------------------------------------------------
# 1. 日志
# ---------------------------------------------------------------------------
OUT_DIR=""
LOG_DIR=""
LOG_FILE=""
REPORT_HTML=""
REPORT_TSV=""
RAW_DIR=""

log() {
    local lvl="$1"; shift
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [$lvl] $*"
    printf '%s\n' "$line"
    if [ -n "$LOG_FILE" ] && [ -d "${LOG_DIR:-/nonexistent}" ]; then
        printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null
    fi
}
info() { log INFO "$@"; }
ok()   { log OK   "$@"; }
warn() { log WARN "$@"; }
err()  { log FAIL "$@"; }
dbg()  { [ "$VERBOSE" = "1" ] && log DBG "$@"; return 0; }
die()  { err "$*"; echo ""; echo "中止：$*" >&2; exit 3; }
hr()   { printf '%s\n' "----------------------------------------------------------------"; }

usage() {
    # 打印文件头注释块（跳过 shebang）
    awk 'NR>1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next } else { exit } }' "$0"
    exit 0
}

# ---------------------------------------------------------------------------
# 2. 参数解析（风格与 generateWSRReport.sh 保持一致）
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY_RUN=1; shift ;;
        --demo)       DEMO=1;   shift ;;
        -m|--no-mail) DO_MAIL=0; MAIL_ON_ALARM=0; MAIL_GIVEN=1; shift ;;
        --mail)       DO_MAIL=1; MAIL_GIVEN=1; shift ;;
        --mail-on-alarm) DO_MAIL=1; MAIL_ON_ALARM=1; MAIL_GIVEN=1; shift ;;
        --only)
            [ $# -ge 2 ] || die "$1 需要一个服务名（redis/mq/nacos/minio，逗号分隔）"
            ONLY_SVC="$2"; shift 2 ;;
        -o|--out)
            [ $# -ge 2 ] || die "$1 需要一个目录"
            OUTPUT_BASE="$2"; shift 2 ;;
        -r|--to)
            [ $# -ge 2 ] || die "$1 需要收件人（分号分隔）"
            RECP_TO="$2"; shift 2 ;;
        -k|--keep-days|--keep)
            [ $# -ge 2 ] || die "$1 需要天数"
            case "$2" in ''|*[!0-9]*) die "保留天数必须是非负整数：'$2'" ;; esac
            KEEP_DAYS="$2"; DO_PRUNE=1; shift 2 ;;
        -p|--prune-old)
            # 与 generateWSRReport.sh 完全同义：天数可省略（省略时按当前 KEEP_DAYS 清理）
            DO_PRUNE=1
            if [ $# -ge 2 ] && [ -n "$(printf '%s' "$2" | tr -d '0-9')" ] ; then
                shift                      # 下一个参数不是纯数字 → 视为不带天数
            elif [ $# -ge 2 ]; then
                KEEP_DAYS="$2"; shift 2
            else
                shift
            fi ;;
        --no-prune) DO_PRUNE=0; shift ;;
        --redis-nodes)
            [ $# -ge 2 ] || die "$1 需要节点表（IP:主机名:端口:哨兵端口，空格分隔）"
            REDIS_NODES="$2"; shift 2 ;;
        --redis-pass)
            [ $# -ge 2 ] || die "$1 需要一个密码"
            REDIS_PASS="$2"; PASS_SRC="命令行 --redis-pass"; shift 2 ;;
        -t|--timeout)
            [ $# -ge 2 ] || die "$1 需要秒数"
            case "$2" in ''|*[!0-9]*) die "超时必须是正整数秒：'$2'" ;; esac
            SSH_TIMEOUT="$2"; SSH_TMO=$(( SSH_TIMEOUT + 10 )); shift 2 ;;
        -v|--verbose) VERBOSE=1; shift ;;
        -V|--version) printf 'check_3rdservice.sh %s\n' "$VERSION"; exit 0 ;;
        -h|--help) usage ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

TASKNAME="3rdservice_check_${TS}"
OUT_DIR="${OUTPUT_BASE}/${TASKNAME}"
LOG_DIR="${OUT_DIR}/log"
RAW_DIR="${OUT_DIR}/raw"
REPORT_HTML="${OUT_DIR}/check_3rdservice_${TS}.html"
REPORT_TSV="${OUT_DIR}/check_3rdservice_${TS}.tsv"
LOG_FILE="${LOG_DIR}/check_3rdservice_${TS}.log"
LOCK_FILE="${OUTPUT_BASE}/.check_3rdservice.lock"

# 收件人：命令行 > config.env RECP_TO > config.env RECP_LIST > 脚本兜底
if [ -z "$RECP_TO" ]; then
    if [ -n "${RECP_LIST+x}" ] && [ "${#RECP_LIST[@]}" -gt 0 ]; then
        RECP_TO="$(printf '%s;' "${RECP_LIST[@]}")"
        RECP_TO="${RECP_TO%;}"
    fi
fi

# ---------------------------------------------------------------------------
# 3. 预检与目录
# ---------------------------------------------------------------------------
### 演示模式默认不发信：造出来的数据不能当真报告发出去，除非显式 --mail / --mail-on-alarm
if [ "$DEMO" = "1" ] && [ "$MAIL_GIVEN" = "0" ]; then
    DO_MAIL=0
fi

### redis 密码是以文本方式注入远端脚本的，含 | 或 & 会被 sed 吃掉，提前拦住
case "$REDIS_PASS" in
    *'|'*|*'&'*) die "redis 密码不能包含 | 或 &（会破坏远端命令注入）；如密码确有这两个字符，先改脚本里的注入方式" ;;
    *"'"*)       die "redis 密码不能包含单引号（会破坏远端 AUTH='...' 包裹）" ;;
    *'\'*)      die "redis 密码不能包含反斜杠（会破坏 sed 替换）" ;;
esac

if [ "$DEMO" = "0" ]; then
    command -v ssh >/dev/null 2>&1 || die "本机未找到 ssh"
fi

mkdir -p "$LOG_DIR" "$RAW_DIR" 2>/dev/null || {
    echo "无法创建产物目录：$OUT_DIR" >&2
    echo "提示：本地演示可用 -o ./demo_output 指定可写目录" >&2
    exit 3
}

if [ "$DEMO" = "0" ]; then
    if command -v flock >/dev/null 2>&1; then
        exec 9>"$LOCK_FILE" || die "无法创建锁文件：$LOCK_FILE"
        flock -n 9 || die "已有另一个 check_3rdservice.sh 在运行（锁：$LOCK_FILE）"
    fi
fi

hr
info "check_3rdservice.sh v${VERSION} 启动"
info "执行主机 : $(hostname 2>/dev/null) / 脚本目录 ${BIN_PATH}"
info "配置文件 : ${CONFIG_ENV}$([ "$CONFIG_ENV_LOADED" = "1" ] || echo '（未加载，用内置默认值）')"
info "产物目录 : ${OUT_DIR}"
info "检查范围 : ${ONLY_SVC}"
if [ -n "$REDIS_PASS" ]; then
    info "认证信息 : 已配置（来源：${PASS_SRC}）"
else
    info "认证信息 : 未配置（若 redis 开启 requirepass，集群/读写将无法验证）"
fi
if [ "$DO_MAIL" = "1" ]; then
    if [ "$MAIL_ON_ALARM" = "1" ]; then
        info "发信策略 : --mail-on-alarm（仅当出现告警/严重时发信；全绿不发）"
    else
        info "发信策略 : 默认发信（收件人 ${RECP_TO:-<未配置>}）"
    fi
else
    info "发信策略 : 不发信$([ "$MAIL_GIVEN" = "1" ] && echo "（-m）" || echo "（演示模式默认不发，加 --mail 可强制）")"
fi
[ "$DEMO" = "1" ] && warn "演示模式：不连接任何服务器，报告内容为构造数据"
[ "$DRY_RUN" = "1" ] && warn "试运行：只打印动作，不连服务器、不发信"

# ---------------------------------------------------------------------------
# 4. ssh 通道（免密优先，回退 expect + 密码）
# ---------------------------------------------------------------------------
EXP_SCRIPT=""
cleanup() { [ -n "$EXP_SCRIPT" ] && rm -f "$EXP_SCRIPT" 2>/dev/null; return 0; }
trap cleanup EXIT

_write_expect() {
    EXP_SCRIPT="$(mktemp /tmp/check3rd_ssh.exp.XXXXXX)" || die "无法创建临时 expect 脚本"
    cat > "$EXP_SCRIPT" <<'EOT'
set timeout $env(C3_TMO)
set pw   $env(C3_PW)
set user $env(C3_USER)
set host $env(C3_HOST)
set port $env(C3_PORT)
set rcmd $env(C3_RCMD)
match_max 262144
log_user 0
spawn ssh -p $port -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=15 -o NumberOfPasswordPrompts=1 \
    -o GSSAPIAuthentication=no -o PreferredAuthentications=password,keyboard-interactive \
    $user@$host $rcmd
expect {
    -re "(?i)are you sure you want to continue connecting" { send "yes\r"; exp_continue }
    -re "(?i)(password|passphrase|口令|密码)[^\\r\\n]*:" { send -- "$pw\r"; exp_continue }
    -re "(?i)permission denied" { puts stderr "\nC3_AUTH_FAILED"; catch {close}; exit 5 }
    timeout { puts stderr "\nC3_TIMEOUT"; catch {close}; exit 6 }
    eof {}
}
if {[info exists expect_out(buffer)]} { puts -nonewline $expect_out(buffer) }
catch wait result
exit [lindex $result 3]
EOT
}

# 登录方式探测：$1=ip，输出 key|expect
detect_mode() {
    local ip="$1"
    if ssh -p "$SSH_PORT" -o BatchMode=yes -o StrictHostKeyChecking=no \
           -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout="$SSH_TIMEOUT" \
           -o GSSAPIAuthentication=no \
           "${SSH_USER}@${ip}" true >/dev/null 2>&1; then
        printf 'key'
        return 0
    fi
    if command -v expect >/dev/null 2>&1 && [ -n "$SSH_PASS" ]; then
        printf 'expect'
        return 0
    fi
    printf 'none'
}

# 远端执行：$1=ip $2=命令 $3=模式；stdout 为远端输出（已去 CR）
ssh_exec() {
    local ip="$1" cmd="$2" mode="$3"
    # 脱敏：远端脚本里 AUTH='密码' 一律打码，避免 -v 日志里落明文
    local cshow; cshow="$(printf '%s' "$cmd" | sed "s/AUTH='[^']*'/AUTH='******'/g")"
    dbg "ssh[${mode}] ${ip} <<< $(printf '%s' "$cshow" | tr '\n' ';')"
    if [ "$mode" = "key" ]; then
        ssh -p "$SSH_PORT" -o BatchMode=yes -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout="$SSH_TIMEOUT" \
            -o GSSAPIAuthentication=no \
            "${SSH_USER}@${ip}" "$cmd" 2>&1 | tr -d '\r'
        return 0
    fi
    [ -n "$EXP_SCRIPT" ] || _write_expect
    C3_TMO="$SSH_TMO" C3_PW="$SSH_PASS" C3_USER="$SSH_USER" \
    C3_HOST="$ip" C3_PORT="$SSH_PORT" C3_RCMD="$cmd" \
        expect -f "$EXP_SCRIPT" 2>&1 | tr -d '\r'
}

# 毫秒时间戳（GNU date；取不到时退化为秒）
now_ms() { date +%s%3N 2>/dev/null || echo $(( $(date +%s) * 1000 )); }

# 单节点结果小结：总项数 / 非通过项数
node_stat() {
    printf '%s\n' "${ROWS[@]:-}" | awk -F'|' -v n="$1" '$2==n { t++; if ($7!="OK") b++ } END { printf "%d 项，非通过 %d", t+0, b+0 }'
}

# 本机发起 TCP 连接测试（不依赖 nc/telnet）
tcp_probe() {
    local h="$1" p="$2"
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 bash -c "exec 3<>/dev/tcp/${h}/${p}" >/dev/null 2>&1
        return $?
    fi
    bash -c "exec 3<>/dev/tcp/${h}/${p}" >/dev/null 2>&1
}

# 取 marker 之后的内容（sshd Banner / Last login 会插在命令输出最前面，不能按行号取）
after_marker() {
    printf '%s\n' "$1" | awk -v m="@@"$2 '
        $0==m { f=1; next }
        f { print }
    '
}

# 取 @@C<n> 段（到下一个 @@C 为止）
cmd_seg() {
    printf '%s\n' "$1" | awk -v n="@@"$2 '
        $0==n { f=1; next }
        /^@@C[0-9]+$/ { f=0 }
        f { print }
    '
}

# 从采集文件里取某一段（@@SECTION 分隔）
sec() {
    awk -v want="$2" '
        /^@@[A-Z_]+$/ { cur=substr($0,3); next }
        cur==want { print }
    ' "$1" 2>/dev/null
}

# ---------------------------------------------------------------------------
# 5. 结果收集（行 + 问题 + 矩阵单元）
# ---------------------------------------------------------------------------
ROWS=()          # service|node|item|expected|actual|level|detail
ISSUES=()        # LEVEL|text
declare -A CELL  # "ip|item" -> level
SERVICES_SEEN=() # 出现过的服务名（决定报告分几章）
N_OK=0; N_WARN=0; N_CRIT=0; N_UNK=0

add_row() {  # service node ip item expected actual level detail
    local svc="$1" node="$2" ip="$3" item="$4" exp="$5" act="$6" lvl="$7" detail="${8:-}"
    ROWS+=("${svc}|${node}|${ip}|${item}|${exp}|${act}|${lvl}|${detail}")
    [ -n "$ip" ] && CELL["${ip}|${item}"]="$lvl"
    case "$lvl" in
        OK)   N_OK=$((N_OK+1)) ;;
        WARN) N_WARN=$((N_WARN+1)) ;;
        CRIT) N_CRIT=$((N_CRIT+1)) ;;
        *)    N_UNK=$((N_UNK+1)) ;;
    esac
    local mark="."
    case "$lvl" in OK) mark="OK" ;; WARN) mark="!!" ;; CRIT) mark="XX" ;; *) mark="??" ;; esac
    printf '  [%s] %s | %s | %s%s\n' "$mark" "$node" "$item" "$act" \
        "$([ -n "$detail" ] && printf ' ← %s' "$detail")"
    [ -n "$LOG_FILE" ] && printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$svc" "$node" "$ip" "$item" "$exp" "$act" "$lvl" >> "$LOG_FILE" 2>/dev/null
    # 记录服务名（去重）
    local s found=0
    for s in ${SERVICES_SEEN[@]+"${SERVICES_SEEN[@]}"}; do [ "$s" = "$svc" ] && found=1; done
    [ "$found" = "0" ] && SERVICES_SEEN+=("$svc")
    return 0
}

add_issue() { ISSUES+=("$1|$2"); }

# 取单元级别
cell_level() { printf '%s' "${CELL["$1|$2"]:-}"; }

# 节点最坏级别（CRIT > WARN > UNK > OK）
node_verdict() {
    local ip="$1" cur="OK" rank=0 k v r
    if [ "${#CELL[@]}" -eq 0 ]; then printf 'OK'; return 0; fi
    for k in "${!CELL[@]}"; do
        case "$k" in "$ip|"*) v="${CELL[$k]}" ;; *) continue ;; esac
        case "$v" in
            CRIT) r=3 ;; WARN) r=2 ;; UNK) r=1 ;; *) r=0 ;;
        esac
        if [ "$r" -gt "$rank" ]; then rank="$r"; cur="$v"; fi
    done
    printf '%s' "$cur"
}

# ---------------------------------------------------------------------------
# 6. redis 检查
# ---------------------------------------------------------------------------
### 采集用远端脚本（第一趟：主机名 / 进程 / 监听 / cli 路径）
read -r -d '' P_COLLECT <<'EOT' || true
echo '@@HOST'; hostname
echo '@@PS'; ps -eo pid,user,args | grep -E '[r]edis-(server|sentinel)' | sed 's/  */ /g; s/^ *//'
echo '@@LISTEN'; (ss -lntp 2>/dev/null || netstat -lntp 2>/dev/null) | grep -E ':(__PORT__|__SPORT__)[[:space:]]'
echo '@@CLI'; C='__CLI_HINT__'; if [ -x "$C" ]; then echo "$C"; else command -v redis-cli 2>/dev/null || echo MISSING; fi
echo '@@END'
EOT

### 采集用远端脚本（第二趟：架构 / 角色 / 复制状态 / 哨兵拓扑）
### 说明：现场是「Sentinel + 主从」，不是 Redis Cluster —— cluster info 会返回
###       "ERR This instance has cluster support disabled"，不能拿它判故障。
###       这里先取 cluster_enabled，再取 info replication 的 role / master_link_status，
###       两种架构都能判（cluster 模式才看 cluster_state）。
read -r -d '' P_PROBE <<'EOT' || true
TMO=''; command -v timeout >/dev/null 2>&1 && TMO='timeout 6'
CLI='__CLI__'; AUTH='__AUTH__'
if [ -n "$AUTH" ]; then export REDISCLI_AUTH="$AUTH"; fi
if [ -z "$CLI" ] || [ "$CLI" = "MISSING" ]; then echo '@@NOCLI'; exit 0; fi
echo '@@CLUENABLED'; $TMO "$CLI" -h __IP__ -p __PORT__ info cluster 2>&1 | grep -E '^cluster_enabled:'
echo '@@REPL'; $TMO "$CLI" -h __IP__ -p __PORT__ info replication 2>&1 | head -30
echo '@@CLUSTER'; $TMO "$CLI" -h __IP__ -p __PORT__ cluster info 2>&1 | head -20
echo '@@SENT'; s_out=$($TMO "$CLI" -h __IP__ -p __SPORT__ info sentinel 2>&1)
case "$s_out" in
  *NOAUTH*) s_out=$(REDISCLI_AUTH="$AUTH" $TMO "$CLI" -h __IP__ -p __SPORT__ info sentinel 2>&1) ;;
esac
printf '%s\n' "$s_out" | head -30
echo '@@REPLICAS'
s_name=$(printf '%s' "$s_out" | sed -n 's/.*master0:name=\([^,]*\).*/\1/p' | head -1)
$TMO "$CLI" -h __IP__ -p __SPORT__ sentinel replicas "$s_name" 2>&1 | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]{2,5}'
echo '@@END'
EOT

### 从节点复制验证：在 master 写入的 key 是否已同步到本节点（最多等 3 秒）
read -r -d '' P_REPLGET <<'EOT' || true
TMO=''; command -v timeout >/dev/null 2>&1 && TMO='timeout 6'
CLI='__CLI__'; AUTH='__AUTH__'
if [ -n "$AUTH" ]; then export REDISCLI_AUTH="$AUTH"; fi
out=''; i=0
while [ $i -lt 6 ]; do
  i=$((i+1))
  out="$($TMO "$CLI" -h __IP__ -p __PORT__ get __KEY__ 2>&1)"
  [ "$out" = "__VAL__" ] && break
  sleep 0.5
done
echo '@@R'
printf '%s\n' "$out"
EOT

### 单条/多条 redis 命令的执行器（阶段 B：读写测试用）
read -r -d '' P_CMDHEAD <<'EOT' || true
TMO=''; command -v timeout >/dev/null 2>&1 && TMO='timeout 6'
CLI='__CLI__'; AUTH='__AUTH__'
if [ -n "$AUTH" ]; then export REDISCLI_AUTH="$AUTH"; fi
EOT

### 端口：从 ps 行里取「地址:端口」的端口部分
### ⚠️ 不能用「第一个带冒号的串」——ps 里有 etime（7-06:36:15）会把 15 当端口。
###    这里按字段精确匹配 IPv4 / *: / [IPv6]: 三种绑定写法，取最后一个冒号后的数字。
port_from_line() {
    printf '%s\n' "$1" | awk '{
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{2,5}$/ ||
                $i ~ /^\*:[0-9]{2,5}$/ ||
                $i ~ /^\[[0-9a-fA-F:]+\]:[0-9]{2,5}$/) {
                n = split($i, a, ":"); print a[n]; exit
            }
        }
    }'
}

### 跨节点共享状态（阶段 A 采集、阶段 B 判读）
declare -A NODE_HOST NODE_PORT NODE_SPORT NODE_ROLE NODE_CLI NODE_SENT_ADDR NODE_SENT_TXT \
           NODE_SENT_SLAVES NODE_SENT_SENTINELS NODE_SENT_NAME NODE_REPLICAS
REDIS_IPS=()
TOPO_DESC=""

check_redis_node() {   # 阶段 A：进程 / 端口 / 连通 / 角色 / 复制同步 / 哨兵
    local idx="$1" ip="$2" host="$3" eport="$4" esport="$5"
    local svc="redis" raw="$RAW_DIR/redis_${ip}.txt"
    local mode="${NODE_MODE[$ip]:-none}"

    NODE_HOST["$ip"]="$host"; NODE_PORT["$ip"]="$eport"; NODE_SPORT["$ip"]="$esport"
    NODE_ROLE["$ip"]=""; NODE_CLI["$ip"]="$REDIS_CLI_HINT"; NODE_SENT_ADDR["$ip"]=""; NODE_SENT_TXT["$ip"]=""
    NODE_SENT_SLAVES["$ip"]=""; NODE_SENT_SENTINELS["$ip"]=""; NODE_SENT_NAME["$ip"]=""
    NODE_REPLICAS["$ip"]=""

    if [ "$mode" = "none" ]; then
        add_row "$svc" "$host" "$ip" "节点可达" "ssh" "不可登录" "CRIT" "ssh/expect 均失败（检查网络、账号、密码）"
        add_row "$svc" "$host" "$ip" "进程 redis-server" "1 个" "无法验证" "UNK" "节点不可达"
        add_row "$svc" "$host" "$ip" "进程 redis-sentinel" "1 个" "无法验证" "UNK" "节点不可达"
        add_row "$svc" "$host" "$ip" "角色" "master / slave" "无法验证" "UNK" "节点不可达"
        add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "无法验证" "UNK" "节点不可达"
        add_row "$svc" "$host" "$ip" "读写测试" "-" "无法验证" "UNK" "节点不可达"
        add_row "$svc" "$host" "$ip" "哨兵服务" "info sentinel 有主节点" "无法验证" "UNK" "节点不可达"
        add_issue "CRIT" "redis 节点不可登录：<b>${host} (${ip})</b>，无法验证进程与读写能力（登录方式：ssh 免密 / expect+密码 均失败）"
        return 1
    fi

    # ---- 第一趟：进程 / 监听 / cli ----
    local coll
    coll="$(printf '%s' "$P_COLLECT" \
        | sed -e "s|__PORT__|${eport}|g" \
              -e "s|__SPORT__|${esport}|g" \
              -e "s|__CLI_HINT__|${REDIS_CLI_HINT}|g")"
    local c1
    c1="$(ssh_exec "$ip" "$coll" "$mode" 2>&1)"
    printf '%s\n' "$c1" > "$raw"

    if ! printf '%s' "$c1" | grep -q '^@@HOST'; then
        local why="远端无输出" hint="请手工执行：ssh ${SSH_USER}@${ip} 'hostname' 看是否卡住"
        case "$c1" in
            *C3_AUTH_FAILED*) why="密码认证被拒（Permission denied）"
                              hint="核对 config.env 的 CHECK_PASS；或先配免密 ssh-copy-id" ;;
            *C3_TIMEOUT*)     why="登录超时（${SSH_TMO}s 内无响应）"
                              hint="多为 sshd 侧 GSSAPI/DNS 反解拖慢或网络丢包；先在 85 上手工执行 ssh -v ${SSH_USER}@${ip} true 定位卡在哪一步" ;;
        esac
        add_row "$svc" "$host" "$ip" "节点可达" "ssh" "$why" "CRIT" "$hint"
        add_issue "CRIT" "redis 节点不可登录：<b>${host} (${ip})</b>，${why}——进程与读写均未验证。<br><span style=\"color:#5b6673\">${hint}</span>"
        add_row "$svc" "$host" "$ip" "进程 redis-server" "1 个" "无法验证" "UNK" "$why"
        add_row "$svc" "$host" "$ip" "进程 redis-sentinel" "1 个" "无法验证" "UNK" "$why"
        add_row "$svc" "$host" "$ip" "角色" "master / slave" "无法验证" "UNK" "$why"
        add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "无法验证" "UNK" "$why"
        add_row "$svc" "$host" "$ip" "读写测试" "-" "无法验证" "UNK" "$why"
        add_row "$svc" "$host" "$ip" "哨兵服务" "info sentinel 有主节点" "无法验证" "UNK" "$why"
        return 1
    fi

    local rhost; rhost="$(sec "$raw" HOST | head -1)"
    add_row "$svc" "$host" "$ip" "节点可达" "ssh" "正常" "OK" "远端主机名 ${rhost}"

    local ps_out srv_line sen_line n_srv=0 n_sen=0 srv_pid="" sen_pid="" srv_port="" sen_port=""
    ps_out="$(sec "$raw" PS)"
    n_srv="$(printf '%s\n' "$ps_out" | grep -c 'redis-server' || true)"
    n_sen="$(printf '%s\n' "$ps_out" | grep -c 'redis-sentinel' || true)"
    srv_line="$(printf '%s\n' "$ps_out" | grep 'redis-server' | head -1)"
    sen_line="$(printf '%s\n' "$ps_out" | grep 'redis-sentinel' | head -1)"

    # ---- 进程 redis-server ----
    if [ "$n_srv" -eq 0 ]; then
        add_row "$svc" "$host" "$ip" "进程 redis-server" "1 个" "缺失" "CRIT" "端口 ${eport} 上无 redis-server 进程"
        add_issue "CRIT" "redis 进程缺失：<b>redis-server</b> — 节点 <b>${host} (${ip})</b>，端口 <b>${eport}</b>"
        srv_pid=""
    else
        srv_pid="$(printf '%s' "$srv_line" | awk '{print $1}')"
        srv_port="$(port_from_line "$srv_line")"
        if [ "$n_srv" -gt 1 ]; then
            add_row "$svc" "$host" "$ip" "进程 redis-server" "1 个" "${n_srv} 个" "WARN" "可能存在重复启动"
            add_issue "WARN" "redis-server 进程重复：<b>${host} (${ip})</b> 检出 ${n_srv} 个，正常应为 1 个"
        else
            add_row "$svc" "$host" "$ip" "进程 redis-server" "1 个" "1 个 (pid ${srv_pid})" "OK" "${srv_line}"
        fi
    fi

    # ---- 进程 redis-sentinel ----
    if [ "$n_sen" -eq 0 ]; then
        add_row "$svc" "$host" "$ip" "进程 redis-sentinel" "1 个" "缺失" "CRIT" "端口 ${esport} 上无 redis-sentinel 进程"
        add_issue "CRIT" "redis 进程缺失：<b>redis-sentinel</b> — 节点 <b>${host} (${ip})</b>，端口 <b>${esport}</b>"
        sen_pid=""
    else
        sen_pid="$(printf '%s' "$sen_line" | awk '{print $1}')"
        sen_port="$(port_from_line "$sen_line")"
        if [ "$n_sen" -gt 1 ]; then
            add_row "$svc" "$host" "$ip" "进程 redis-sentinel" "1 个" "${n_sen} 个" "WARN" "可能存在重复启动"
            add_issue "WARN" "redis-sentinel 进程重复：<b>${host} (${ip})</b> 检出 ${n_sen} 个，正常应为 1 个"
        else
            add_row "$svc" "$host" "$ip" "进程 redis-sentinel" "1 个" "1 个 (pid ${sen_pid})" "OK" "${sen_line}"
        fi
    fi

    # ---- 实际端口与预期一致性（不一致只告警，并按实际端口继续探测）----
    local use_port="$eport" use_sport="$esport"
    if [ -n "$srv_port" ] && [ "$srv_port" != "$eport" ]; then
        add_row "$svc" "$host" "$ip" "端口一致性" "server ${eport}" "实际 ${srv_port}" "WARN" "以实际端口为准继续探测"
        add_issue "WARN" "redis 实际端口与预期不符：<b>${host} (${ip})</b> 预期 ${eport}，实际 <b>${srv_port}</b>（如为规划变更，请同步脚本 REDIS_NODES）"
        use_port="$srv_port"; NODE_PORT["$ip"]="$srv_port"
    fi
    if [ -n "$sen_port" ] && [ "$sen_port" != "$esport" ]; then
        add_row "$svc" "$host" "$ip" "哨兵端口一致性" "sentinel ${esport}" "实际 ${sen_port}" "WARN" "以实际端口为准继续探测"
        add_issue "WARN" "redis-sentinel 实际端口与预期不符：<b>${host} (${ip})</b> 预期 ${esport}，实际 <b>${sen_port}</b>"
        use_sport="$sen_port"; NODE_SPORT["$ip"]="$sen_port"
    fi

    # ---- 端口监听 ----
    local listen_out
    listen_out="$(sec "$raw" LISTEN)"
    if printf '%s\n' "$listen_out" | grep -qE ":${use_port}[[:space:]]"; then
        add_row "$svc" "$host" "$ip" "端口监听" "${use_port}" "LISTEN" "OK" "$(printf '%s\n' "$listen_out" | grep -E ":${use_port}[[:space:]]" | awk '{print $4}' | head -1)"
    else
        add_row "$svc" "$host" "$ip" "端口监听" "${use_port}" "未监听" "CRIT" "ss 未见 ${use_port} 监听条目"
        add_issue "CRIT" "redis 端口未监听：节点 <b>${host} (${ip})</b>，端口 <b>${use_port}</b>（进程在但端口不通，可能启动失败或绑定了其他地址）"
    fi
    if [ "$n_sen" -gt 0 ]; then
        if printf '%s\n' "$listen_out" | grep -qE ":${use_sport}[[:space:]]"; then
            add_row "$svc" "$host" "$ip" "哨兵端口监听" "${use_sport}" "LISTEN" "OK" ""
        else
            add_row "$svc" "$host" "$ip" "哨兵端口监听" "${use_sport}" "未监听" "CRIT" "ss 未见 ${use_sport} 监听条目"
            add_issue "CRIT" "redis-sentinel 端口未监听：节点 <b>${host} (${ip})</b>，端口 <b>${use_sport}</b>"
        fi
    fi

    # ---- 从 85 发 TCP 连接 ----
    if [ "$DEMO" = "0" ]; then
        if tcp_probe "$ip" "$use_port"; then
            add_row "$svc" "$host" "$ip" "TCP 可达" "本机→${ip}:${use_port}" "连通" "OK" "从 $(hostname) 发起"
        else
            add_row "$svc" "$host" "$ip" "TCP 可达" "本机→${ip}:${use_port}" "不通" "CRIT" "/dev/tcp 连接失败（防火墙或服务未监听）"
            add_issue "CRIT" "redis 服务不可连接：节点 <b>${host} (${ip})</b>，端口 <b>${use_port}</b>，从 10.11.139.85 发起 TCP 连接失败"
        fi
    fi

    # ---- 第二趟：架构 / 角色 / 复制 / 哨兵 ----
    local cli_path
    cli_path="$(sec "$raw" CLI | head -1 | sed 's/^cli=//')"
    [ -z "$cli_path" ] && cli_path="$REDIS_CLI_HINT"
    NODE_CLI["$ip"]="$cli_path"

    local probe
    probe="$(printf '%s' "$P_PROBE" \
        | sed -e "s|__CLI__|${cli_path}|g" \
              -e "s|__AUTH__|${REDIS_PASS}|g" \
              -e "s|__IP__|${ip}|g" \
              -e "s|__PORT__|${use_port}|g" \
              -e "s|__SPORT__|${use_sport}|g")"
    probe="$(ssh_exec "$ip" "$probe" "$mode" 2>&1)"
    printf '\n----- probe -----\n%s\n' "$probe" >> "$raw"

    if printf '%s' "$probe" | grep -q '^@@NOCLI'; then
        add_row "$svc" "$host" "$ip" "角色" "master / slave" "无法验证" "UNK" "远端无 redis-cli"
        add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "无法验证" "UNK" "远端无 redis-cli"
        add_row "$svc" "$host" "$ip" "读写测试" "-" "无法验证" "UNK" "远端无 redis-cli"
        add_row "$svc" "$host" "$ip" "哨兵服务" "info sentinel 有主节点" "无法验证" "UNK" "远端无 redis-cli"
        add_issue "UNK" "节点 <b>${host} (${ip})</b> 未找到 redis-cli，角色/复制/读写校验未执行（进程与端口检查不受影响）"
        return 0
    fi

    local cluenabled repl_out cluster_out sent_out replicas_out
    cluenabled="$(sec <(printf '%s\n' "$probe") CLUENABLED | sed -n 's/^cluster_enabled://p' | head -1)"
    repl_out="$(sec <(printf '%s\n' "$probe") REPL)"
    cluster_out="$(sec <(printf '%s\n' "$probe") CLUSTER)"
    sent_out="$(sec <(printf '%s\n' "$probe") SENT)"
    replicas_out="$(sec <(printf '%s\n' "$probe") REPLICAS)"
    NODE_REPLICAS["$ip"]="$(printf '%s\n' "$replicas_out" | tr '\n' ' ' | sed 's/ *$//')"

    local all_out="$(printf '%s\n' "$repl_out" "$cluster_out" "$sent_out")"
    local auth_state=""
    if printf '%s' "$all_out" | grep -qE 'NOAUTH|WRONGPASS|invalid password|invalid username-password'; then
        if [ -n "$REDIS_PASS" ]; then auth_state="WRONG"; else auth_state="MISSING"; fi
    fi
    local auth_hint=""
    [ "$auth_state" = "MISSING" ] && auth_hint="redis 开启了认证，本脚本未提供密码：在 config.env 加一行 REDIS_PASSWORD='密码'（也认 REDIS_PASS；或用 --redis-pass）"

    # ---- 角色 ----
    local role mhost mport link lastio slaves_txt
    role="$(printf '%s\n' "$repl_out" | sed -n 's/^role://p' | head -1)"
    mhost="$(printf '%s\n' "$repl_out" | sed -n 's/^master_host://p' | head -1)"
    mport="$(printf '%s\n' "$repl_out" | sed -n 's/^master_port://p' | head -1)"
    link="$(printf '%s\n' "$repl_out" | sed -n 's/^master_link_status://p' | head -1)"
    lastio="$(printf '%s\n' "$repl_out" | sed -n 's/^master_last_io_seconds_ago://p' | head -1)"
    slaves_txt="$(printf '%s\n' "$repl_out" | sed -n 's/^connected_slaves://p' | head -1)"
    NODE_ROLE["$ip"]="$role"

    if [ "$auth_state" = "MISSING" ]; then
        add_row "$svc" "$host" "$ip" "角色" "master / slave" "无法验证（需认证）" "UNK" "$auth_hint"
        add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "无法验证（需认证）" "UNK" "哨兵同理"
    elif [ -z "$role" ]; then
        add_row "$svc" "$host" "$ip" "角色" "master / slave" "无法获取" "UNK" "info replication 无 role 字段"
        add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "无法获取" "UNK" ""
    elif [ "$role" = "master" ]; then
        add_row "$svc" "$host" "$ip" "角色" "master 或 slave" "master" "OK" "connected_slaves=${slaves_txt:-?}"
        if [ "$cluenabled" = "1" ]; then
            local cstate cknown
            cstate="$(printf '%s\n' "$cluster_out" | sed -n 's/^cluster_state://p' | head -1)"
            cknown="$(printf '%s\n' "$cluster_out" | sed -n 's/^cluster_known_nodes://p' | head -1)"
            if [ "$cstate" = "ok" ]; then
                add_row "$svc" "$host" "$ip" "复制同步" "cluster_state:ok" "ok (${cknown:-?} 节点)" "OK" "cluster 模式"
            else
                add_row "$svc" "$host" "$ip" "复制同步" "cluster_state:ok" "${cstate:-无法获取}" "CRIT" "cluster 模式"
                add_issue "CRIT" "redis 集群状态异常：节点 <b>${host} (${ip})</b>，cluster_state=<b>${cstate:-无法获取}</b>"
            fi
        else
            add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "master（无上游）" "OK" "主从模式下 master 不适用，由其从节点校验"
        fi
    elif [ "$role" = "slave" ]; then
        add_row "$svc" "$host" "$ip" "角色" "master 或 slave" "slave ← ${mhost:-?}:${mport:-?}" "OK" ""
        if [ "$link" = "up" ]; then
            if [ -n "$lastio" ] && [ "${lastio:-0}" -gt 30 ] 2>/dev/null; then
                add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "up（${lastio}s 无数据）" "WARN" "链路连通但 30s 未收到 master 数据，留意吞吐"
                add_issue "WARN" "redis 主从链路空闲：节点 <b>${host} (${ip})</b> link=up，但 master_last_io_seconds_ago=${lastio}s"
            else
                add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "up (${lastio:-?}s 前有数据)" "OK" ""
            fi
        else
            add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "${link:-无法获取}" "CRIT" "从节点与 master ${mhost}:${mport} 连接异常"
            add_issue "CRIT" "redis 主从同步异常：节点 <b>${host} (${ip})</b>，master_link_status=<b>${link:-未知}</b>（master ${mhost:-?}:${mport:-?}）"
        fi
    else
        add_row "$svc" "$host" "$ip" "角色" "master / slave" "$role" "WARN" "非预期角色"
        add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "${link:-?}" "WARN" ""
    fi

    # ---- 哨兵拓扑（info sentinel 的 master0 行）----
    if [ "$n_sen" -gt 0 ]; then
        local s_masters s_line s_status s_addr s_slaves s_sentinels
        s_masters="$(printf '%s\n' "$sent_out" | sed -n 's/^sentinel_masters://p' | head -1)"
        s_line="$(printf '%s\n' "$sent_out" | grep -E '^master[0-9]+:' | head -1)"
        s_status="$(printf '%s' "$s_line" | sed -n 's/.*status=\([^,]*\).*/\1/p')"
        s_addr="$(printf '%s' "$s_line" | sed -n 's/.*address=\([^,]*\).*/\1/p')"
        s_slaves="$(printf '%s' "$s_line" | sed -n 's/.*slaves=\([0-9]*\).*/\1/p')"
        s_sentinels="$(printf '%s' "$s_line" | sed -n 's/.*sentinels=\([0-9]*\).*/\1/p')"
        NODE_SENT_ADDR["$ip"]="$s_addr"
        NODE_SENT_SLAVES["$ip"]="$s_slaves"; NODE_SENT_SENTINELS["$ip"]="$s_sentinels"
        NODE_SENT_NAME["$ip"]="${s_line#master[0-9]*:name=}"; NODE_SENT_NAME["$ip"]="${NODE_SENT_NAME[$ip]%%,*}"
        NODE_SENT_TXT["$ip"]="master ${NODE_SENT_NAME[$ip]:-?} @ ${s_addr:-?} slaves=${s_slaves:-?} sentinels=${s_sentinels:-?}"

        if [ -n "$s_masters" ] && [ "${s_masters:-0}" -ge 1 ] 2>/dev/null && [ "$s_status" = "ok" ]; then
            add_row "$svc" "$host" "$ip" "哨兵服务" "monitor 1 个主节点且 status=ok" "${s_masters} 个主节点 (${s_status})" "OK" "${NODE_SENT_TXT[$ip]}"
        elif [ "$auth_state" = "MISSING" ]; then
            add_row "$svc" "$host" "$ip" "哨兵服务" "monitor 1 个主节点且 status=ok" "无法验证（需认证）" "UNK" "哨兵同样需要密码"
        else
            add_row "$svc" "$host" "$ip" "哨兵服务" "monitor 1 个主节点且 status=ok" "无有效主节点信息" "WARN" "不影响读写，但故障切换能力需人工确认"
            add_issue "WARN" "redis 哨兵异常：节点 <b>${host} (${ip})</b>，端口 <b>${use_sport}</b>，info sentinel 未报出 status=ok 的主节点（$(printf '%s' "$sent_out" | head -2 | tr '\n' ' ')）"
        fi
    fi
    return 0
}

redis_on() {   # $1=ip $2=port $3...=redis-cli 子命令（逐条执行，按行输出）
    local ip="$1" port="$2"; shift 2
    local cli="${NODE_CLI[$ip]:-$REDIS_CLI_HINT}"
    local head cmds="" c
    head="$(printf '%s' "$P_CMDHEAD" \
        | sed -e "s|__CLI__|${cli}|g" \
              -e "s|__AUTH__|${REDIS_PASS}|g")"
    local n=0
    for c in "$@"; do
        n=$((n+1))
        cmds="${cmds}printf '@@C${n}\\n'"$'\n'
        cmds="${cmds}\$TMO \"\$CLI\" -h ${ip} -p ${port} ${c} 2>&1"$'\n'
    done
    ssh_exec "$ip" "${head}
${cmds}" "${NODE_MODE[$ip]:-key}"
}

check_redis_topology() {   # 阶段 B：单 master 唯一性 / master 读写 / 从节点复制验证
    local svc="redis" ip
    local m_ips=() m_cnt=0

    # 未配密码：读写与角色都验不了，统一记待确认
    if [ -z "$REDIS_PASS" ]; then
        for ip in "${REDIS_IPS[@]}"; do
            add_row "$svc" "${NODE_HOST[$ip]}" "$ip" "读写测试" "SET/GET/DEL 成功" "无法验证（需认证）" "UNK" "未提供 REDIS_PASSWORD"
        done
        TOPO_DESC="拓扑：共 ${#REDIS_IPS[@]} 个节点，未提供密码，角色与读写未验证"
        return 0
    fi

    for ip in "${REDIS_IPS[@]}"; do
        if [ "${NODE_ROLE[$ip]:-}" = "master" ]; then
            m_ips+=("$ip"); m_cnt=$((m_cnt+1))
        fi
    done

    if [ "$m_cnt" -eq 0 ]; then
        for ip in "${REDIS_IPS[@]}"; do
            add_row "$svc" "${NODE_HOST[$ip]}" "$ip" "读写测试" "SET/GET/DEL 成功" "无 master 可写" "CRIT" "全部节点都不是 master"
        done
        add_issue "CRIT" "未发现 redis master：${#REDIS_IPS[@]} 个节点全为从节点或均不可用，写能力无法确认。若密码错误 / 服务不可达，也会识别不到角色，请结合上方各节点结果判断"
        TOPO_DESC="拓扑：<b class='kpi'>未发现 master</b>——全部节点均为从节点或不可用"
        return 1
    fi
    if [ "$m_cnt" -gt 1 ]; then
        local mi
        for mi in "${m_ips[@]}"; do
            add_row "$svc" "${NODE_HOST[$mi]}" "$mi" "主节点唯一性" "整个集群仅 1 个 master" "检测到 ${m_cnt} 个" "CRIT" "多 master = 脑裂风险"
        done
        add_issue "CRIT" "检测到 <b>${m_cnt}</b> 个 master（脑裂风险）：${m_ips[*]}——正常应只有 1 个"
    fi

    # ⚠️ 必须拆成三行：同一 local 行里 ${NODE_PORT[$m_ip]} 会在 m_ip 赋值之前展开，
    #    在 set -u 下直接报 "m_ip: unbound variable"（2026-12-09 在 85 上踩过）
    local m_ip="${m_ips[0]}"
    local m_port="${NODE_PORT[$m_ip]}"
    local m_host="${NODE_HOST[$m_ip]}"
    local key val out set_out get_out
    key="${REDIS_KEY_PREFIX}:${m_ip//[.:]/-}:${TS}"
    val="ok-${TS}"

    # master 上写入并读回
    out="$(redis_on "$m_ip" "$m_port" "set ${key} ${val} ex 60" "get ${key}" 2>&1)"
    set_out="$(cmd_seg "$out" C1 | head -1)"
    get_out="$(cmd_seg "$out" C2 | head -1)"

    if [ "$set_out" = "OK" ] && [ "$get_out" = "$val" ]; then
        add_row "$svc" "$m_host" "$m_ip" "读写测试" "SET/GET 成功" "成功" "OK" "master 写入并读回一致（key ${key}，TTL 60s）"
    else
        local why="SET 返回「${set_out:-无响应}」"
        [ "$set_out" = "OK" ] && why="GET 读回「${get_out:-空}」与写入值不一致"
        add_row "$svc" "$m_host" "$m_ip" "读写测试" "SET/GET 成功" "失败" "CRIT" "$why（master）"
        add_issue "CRIT" "redis 服务不可读写：master <b>${m_host} (${m_ip}:${m_port})</b>，${why}"
    fi

    # 从节点：验证 master 刚写的 key 是否复制过来
    for ip in "${REDIS_IPS[@]}"; do
        [ "$ip" = "$m_ip" ] && continue
        [ "${NODE_ROLE[$ip]:-}" = "slave" ] || continue
        local s_out s_port s_host
        s_port="${NODE_PORT[$ip]}"; s_host="${NODE_HOST[$ip]}"
        local script
        script="$(printf '%s' "$P_REPLGET" \
            | sed -e "s|__CLI__|${NODE_CLI[$ip]}|g" \
                  -e "s|__AUTH__|${REDIS_PASS}|g" \
                  -e "s|__IP__|${ip}|g" \
                  -e "s|__PORT__|${s_port}|g" \
                  -e "s|__KEY__|${key}|g" \
                  -e "s|__VAL__|${val}|g")"
        s_out="$(after_marker "$(ssh_exec "$ip" "$script" "${NODE_MODE[$ip]:-key}" 2>&1)" R | head -1)"

        if [ "$s_out" = "$val" ]; then
            add_row "$svc" "$s_host" "$ip" "读写测试" "能读到 master 写入的 key" "复制正常" "OK" "从 master 复制延迟 <3s"
        elif [ "$s_out" = "READONLY" ] || printf '%s' "$s_out" | grep -qi 'read only'; then
            add_row "$svc" "$s_host" "$ip" "读写测试" "能读到 master 写入的 key" "只读且未读到" "WARN" "从节点只读属正常，但未读到刚写入的 key"
            add_issue "WARN" "redis 从节点只读正常，但未复制到测试 key：<b>${s_host} (${ip})</b>——可能复制延迟，需结合 link_status 判断"
        else
            add_row "$svc" "$s_host" "$ip" "读写测试" "能读到 master 写入的 key" "${s_out:-空}" "CRIT" "从节点读不到 master 刚写入的 key（复制可能中断）"
            add_issue "CRIT" "redis 主从复制异常：从节点 <b>${s_host} (${ip})</b> 读不到 master 刚写入的 key（返回「${s_out:-空}」）"
        fi
    done

    # 清理测试 key（TTL 60s 兜底）
    redis_on "$m_ip" "$m_port" "del ${key}" >/dev/null 2>&1

    # 拓扑小结
    local slaves=""
    for ip in "${REDIS_IPS[@]}"; do
        [ "${NODE_ROLE[$ip]:-}" = "slave" ] && slaves="${slaves}${NODE_HOST[$ip]} "
    done
    local sent_note=""
    local first_ip="${REDIS_IPS[0]}"
    [ -n "${NODE_SENT_ADDR[$first_ip]:-}" ] && sent_note="；哨兵视角 master0=${NODE_SENT_ADDR[$first_ip]}"
    local n_replica=$(( ${#REDIS_IPS[@]} - m_cnt ))
    local m_label="1 master"
    [ "$m_cnt" -gt 1 ] && m_label="${m_cnt} master（异常）"
    TOPO_DESC="拓扑：<b class='kpi'>${m_label}</b> ${m_host} (${m_ip}:${m_port}) + <b class='kpi'>${n_replica}</b> replica（${slaves% }）${sent_note}"

    # 哨兵认知与实际 master 是否一致
    for ip in "${REDIS_IPS[@]}"; do
        local sa="${NODE_SENT_ADDR[$ip]:-}"
        [ -z "$sa" ] && continue
        if [ "$sa" != "${m_ip}:${m_port}" ]; then
            add_row "$svc" "${NODE_HOST[$ip]}" "$ip" "哨兵一致性" "哨兵 address = 实际 master" "哨兵认为 ${sa}" "WARN" "实际 master ${m_ip}:${m_port}"
            add_issue "WARN" "哨兵认知与实测不一致：节点 <b>${NODE_HOST[$ip]} (${ip})</b> 认为 master 是 <b>${sa}</b>，实际是 <b>${m_ip}:${m_port}</b>（切换进行中或哨兵状态滞后）"
        fi
    done

    # 哨兵视图一致性：优先抓「哨兵记录里有本表之外的从节点」——这是现场最常见的根因
    # （2026-12-09 实测：k8m02 的哨兵记了个 IP 打错的 10.11.39.81:7002，s_down 已 83 天，
    #   runid 空、master-host=?，导致它报 slaves=3 而另两台报 2）
    local extra="" addr aip found_a x
    for ip in "${REDIS_IPS[@]}"; do
        for addr in ${NODE_REPLICAS[$ip]:-}; do
            aip="${addr%%:*}"
            found_a=0
            for x in "${REDIS_IPS[@]}"; do [ "$x" = "$aip" ] && { found_a=1; break; }; done
            [ "$found_a" -eq 1 ] && continue
            case "$extra" in *"$addr"*) ;; *) extra="${extra}${extra:+、}${addr}（${NODE_HOST[$ip]} 的哨兵）" ;; esac
        done
    done

    local views=() v view_kinds=0
    n_replica=$(( ${#REDIS_IPS[@]} - m_cnt ))
    for ip in "${REDIS_IPS[@]}"; do
        [ -z "${NODE_SENT_ADDR[$ip]:-}" ] && continue
        views+=("${NODE_SENT_ADDR[$ip]}|${NODE_SENT_SLAVES[$ip]:-?}|${NODE_SENT_SENTINELS[$ip]:-?}")
    done

    if [ -n "$extra" ]; then
        add_row "$svc" "${NODE_HOST[${REDIS_IPS[0]}]}" "${REDIS_IPS[0]}" "哨兵记录地址" "只应记录本表节点" "多出 ${extra}" "WARN" "本表节点：${REDIS_IPS[*]}"
        add_issue "WARN" "哨兵记录了本表之外的从节点：${extra}——这类条目多为 IP 打错或已下线未清理（runid 为空、s_down 长期存在），不影响当前读写但会污染哨兵视图。清理：在对应节点执行 <code>SENTINEL RESET ${NODE_SENT_NAME[${REDIS_IPS[0]}]:-mymaster}</code>，再核 <code>INFO sentinel</code> 里 <code>master0</code> 的 <code>slaves=</code> 应为 ${n_replica}"
    elif [ "${#views[@]}" -gt 0 ]; then
        view_kinds="$(printf '%s\n' "${views[@]}" | sort -u | wc -l)"
        if [ "$view_kinds" -gt 1 ]; then
            local base odd="" base_txt="" va vn1 vn2
            base="$(printf '%s\n' "${views[@]}" | sort | uniq -c | sort -rn | head -1 | sed 's/^ *[0-9]* *//')"
            IFS='|' read -r va vn1 vn2 <<< "$base"
            base_txt="${va} (slaves=${vn1}, sentinels=${vn2})"
            for ip in "${REDIS_IPS[@]}"; do
                [ -z "${NODE_SENT_ADDR[$ip]:-}" ] && continue
                v="${NODE_SENT_ADDR[$ip]}|${NODE_SENT_SLAVES[$ip]:-?}|${NODE_SENT_SENTINELS[$ip]:-?}"
                [ "$v" = "$base" ] && continue
                odd="${odd}${odd:+；}${NODE_HOST[$ip]} (slaves=${NODE_SENT_SLAVES[$ip]:-?}, sentinels=${NODE_SENT_SENTINELS[$ip]:-?})"
            done
            add_row "$svc" "${NODE_HOST[${REDIS_IPS[0]}]}" "${REDIS_IPS[0]}" "哨兵视图" "各哨兵视图一致" "${view_kinds} 种视图" "WARN" "多数 ${base_txt}；偏离 ${odd}"
            add_issue "WARN" "哨兵之间视图不一致（${view_kinds} 种）：多数为 ${base_txt}，偏离的节点 ${odd}——常见于切换未落定，或存在已下线但仍在哨兵记录里的从节点，需人工核对 <code>sentinel.conf</code> 与 <code>SENTINEL REPLICAS</code>"
        elif [ "$view_kinds" -eq 1 ]; then
            local sv="${NODE_SENT_SLAVES[${REDIS_IPS[0]}]:-}"
            if [ -n "$sv" ] && [ "$sv" != "$n_replica" ]; then
                add_row "$svc" "${NODE_HOST[${REDIS_IPS[0]}]}" "${REDIS_IPS[0]}" "哨兵从节点数" "= 本表覆盖的 replica 数 (${n_replica})" "哨兵报 ${sv}" "WARN" "哨兵记录里有本表未覆盖的从节点，或本表缺节点"
                add_issue "WARN" "哨兵记录的从节点数与本次检查不符：哨兵报 <b>${sv}</b> 个，节点表只覆盖 <b>${n_replica}</b> 个——可能还有未纳入检查的 replica（补进 REDIS_NODES），或哨兵仍记着已下线的旧节点"
            fi
        fi
    fi
    return 0
}

check_redis() {
    local svc="redis"
    hr
    info "【${svc}】检查开始：${REDIS_NODES}"
    local spec ip host eport esport
    local i=0
    REDIS_IPS=()
    for spec in $REDIS_NODES; do
        i=$((i+1))
        ip="${spec%%:*}"; local rest="${spec#*:}"
        host="${rest%%:*}"; rest="${rest#*:}"
        eport="${rest%%:*}"; esport="${rest##*:}"
        [ "$eport" = "" ] && die "redis 节点表格式错误：'$spec'（应为 IP:主机名:端口:哨兵端口）"
        [ "$esport" = "" ] && esport="$eport"
        REDIS_IPS+=("$ip")

        info "---- [${i}] ${host} (${ip}) server=${eport} sentinel=${esport} ----"
        local t0 t1
        t0="$(now_ms)"
        if [ "$DEMO" = "1" ]; then
            demo_redis_node "$i" "$ip" "$host" "$eport" "$esport"
        else
            local mode; mode="$(detect_mode "$ip")"
            NODE_MODE["$ip"]="$mode"
            dbg "登录方式 ${ip} → ${mode}"
            [ "$mode" = "none" ] && warn "${ip} 登录方式探测失败（免密不通且无 expect/密码）"
            check_redis_node "$i" "$ip" "$host" "$eport" "$esport"
        fi
        t1="$(now_ms)"
        info "      └ ${host}：$(node_stat "$host") · 耗时 $(( t1 - t0 )) ms"
    done
    # 阶段 B：需要全部节点的角色才能判主从（演示模式下读写行已造好，不重复跑）
    if [ "$DEMO" = "1" ]; then
        TOPO_DESC="拓扑：<b class='kpi'>1 master</b> pr-k8m01 (10.11.139.80:7002) + <b class='kpi'>2 replica</b>（pr-k8m02 pr-k8m03）；哨兵视角 master0=10.11.139.80:7002 slaves=2 sentinels=3"
    else
        info "---- 跨节点：主从拓扑 / 读写 / 复制校验 ----"
        check_redis_topology
    fi
    [ -n "$TOPO_DESC" ] && info "拓扑：$(printf '%s' "$TOPO_DESC" | sed 's/<[^>]*>//g')"
    info "【${svc}】检查结束"
}

# 7. 其他服务占位（mq / nacos / minio）
# ---------------------------------------------------------------------------
# 接入方式：把检查逻辑写进 check_mq / check_nacos / check_minio，内部只用
#   add_row <服务> <节点> <IP> <检查项> <预期> <实测> <级别> <说明>
#   add_issue <级别> <HTML 文本>
# 报告章节、统计、TSV、问题清单都会自动带上，不用改渲染代码。
check_mq()    { :; }   # TODO 等韦老板给 mq 检查逻辑
check_nacos() { :; }   # TODO 等韦老板给 nacos 检查逻辑
check_minio() { :; }   # TODO 等韦老板给 minio 检查逻辑

# ---------------------------------------------------------------------------
# 8. 演示数据（--demo：不连服务器，用来先看报告长相）
# ---------------------------------------------------------------------------
demo_redis_node() {
    local i="$1" ip="$2" host="$3" port="$4" sport="$5" svc="redis"
    NODE_HOST["$ip"]="$host"; NODE_PORT["$ip"]="$port"; NODE_SPORT["$ip"]="$sport"
    case "$i" in
        1)
            NODE_ROLE["$ip"]="master"; NODE_SENT_ADDR["$ip"]="10.11.139.80:7002"
            add_row "$svc" "$host" "$ip" "节点可达" "ssh" "正常" "OK" "远端主机名 ${host}"
            add_row "$svc" "$host" "$ip" "进程 redis-server" "1 个" "1 个 (pid 5051)" "OK" "/opt/redis-7.4.1/src/redis-server ${ip}:${port}"
            add_row "$svc" "$host" "$ip" "进程 redis-sentinel" "1 个" "1 个 (pid 5022)" "OK" "/opt/redis-7.4.1/src/redis-sentinel *:${sport} [sentinel]"
            add_row "$svc" "$host" "$ip" "端口监听" "$port" "LISTEN" "OK" "${ip}:${port}"
            add_row "$svc" "$host" "$ip" "哨兵端口监听" "$sport" "LISTEN" "OK" ""
            add_row "$svc" "$host" "$ip" "TCP 可达" "本机→${ip}:${port}" "连通" "OK" ""
            add_row "$svc" "$host" "$ip" "角色" "master 或 slave" "master" "OK" "connected_slaves=2"
            add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "master（无上游）" "OK" "主从模式下 master 不适用"
            add_row "$svc" "$host" "$ip" "读写测试" "SET/GET 成功" "成功" "OK" "master 写入并读回一致"
            add_row "$svc" "$host" "$ip" "哨兵服务" "monitor 1 个主节点且 status=ok" "1 个主节点 (ok)" "OK" "master mymaster @ ${ip}:${port} slaves=2 sentinels=3"
            ;;
        2)
            NODE_ROLE["$ip"]="slave"; NODE_SENT_ADDR["$ip"]="10.11.139.80:7002"
            add_row "$svc" "$host" "$ip" "节点可达" "ssh" "正常" "OK" "远端主机名 ${host}"
            add_row "$svc" "$host" "$ip" "进程 redis-server" "1 个" "1 个 (pid 4458)" "OK" "/opt/redis-7.4.1/src/redis-server ${ip}:${port}"
            add_row "$svc" "$host" "$ip" "进程 redis-sentinel" "1 个" "1 个 (pid 4395)" "OK" "/opt/redis-7.4.1/src/redis-sentinel *:${sport} [sentinel]"
            add_row "$svc" "$host" "$ip" "端口监听" "$port" "LISTEN" "OK" "${ip}:${port}"
            add_row "$svc" "$host" "$ip" "哨兵端口监听" "$sport" "LISTEN" "OK" ""
            add_row "$svc" "$host" "$ip" "TCP 可达" "本机→${ip}:${port}" "连通" "OK" ""
            add_row "$svc" "$host" "$ip" "角色" "master 或 slave" "slave ← 10.11.139.80:7002" "OK" ""
            add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "up (0s 前有数据)" "OK" ""
            add_row "$svc" "$host" "$ip" "读写测试" "能读到 master 写入的 key" "复制正常" "OK" "从 master 复制延迟 <3s"
            add_row "$svc" "$host" "$ip" "哨兵服务" "monitor 1 个主节点且 status=ok" "1 个主节点 (ok)" "OK" "master mymaster @ 10.11.139.80:7002 slaves=2 sentinels=3"
            ;;
        *)
            NODE_ROLE["$ip"]="slave"; NODE_SENT_ADDR["$ip"]="10.11.139.82:7002"
            add_row "$svc" "$host" "$ip" "节点可达" "ssh" "正常" "OK" "远端主机名 ${host}"
            add_row "$svc" "$host" "$ip" "进程 redis-server" "1 个" "1 个 (pid 4181)" "OK" "/opt/redis-7.4.1/src/redis-server ${ip}:${port}"
            add_row "$svc" "$host" "$ip" "进程 redis-sentinel" "1 个" "1 个 (pid 4187)" "OK" "/opt/redis-7.4.1/src/redis-sentinel *:${sport} [sentinel]"
            add_row "$svc" "$host" "$ip" "端口监听" "$port" "LISTEN" "OK" "${ip}:${port}"
            add_row "$svc" "$host" "$ip" "哨兵端口监听" "$sport" "LISTEN" "OK" ""
            add_row "$svc" "$host" "$ip" "TCP 可达" "本机→${ip}:${port}" "连通" "OK" ""
            add_row "$svc" "$host" "$ip" "角色" "master 或 slave" "slave ← 10.11.139.80:7002" "OK" ""
            add_row "$svc" "$host" "$ip" "复制同步" "master_link_status:up" "down" "CRIT" "从节点与 master 连接异常"
            add_issue "CRIT" "redis 主从同步异常：节点 <b>${host} (${ip})</b>，master_link_status=<b>down</b>（master 10.11.139.80:7002）"
            add_row "$svc" "$host" "$ip" "读写测试" "能读到 master 写入的 key" "(nil)" "CRIT" "从节点读不到 master 刚写入的 key"
            add_issue "CRIT" "redis 主从复制异常：从节点 <b>${host} (${ip})</b> 读不到 master 刚写入的 key"
            add_row "$svc" "$host" "$ip" "哨兵服务" "monitor 1 个主节点且 status=ok" "1 个主节点 (ok)" "OK" "master mymaster @ 10.11.139.80:7002 slaves=2 sentinels=3"
            add_row "$svc" "$host" "$ip" "哨兵一致性" "哨兵 address = 实际 master" "哨兵认为 ${ip}:${port}" "WARN" "实际 master 10.11.139.80:7002"
            add_issue "WARN" "哨兵认知与实测不一致：节点 <b>${host} (${ip})</b> 认为 master 是 <b>${ip}:${port}</b>，实际是 <b>10.11.139.80:7002</b>（切换进行中或哨兵状态滞后）"
            ;;
    esac
}

# ---------------------------------------------------------------------------
# 9. HTML 报告
# ---------------------------------------------------------------------------
h() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<< "${1:-}"; }

lvl_cn() {
    case "$1" in
        OK)   printf '通过' ;;
        WARN) printf '告警' ;;
        CRIT) printf '严重' ;;
        *)    printf '待确认' ;;
    esac
}

lvl_badge() {
    local l="$1" cls="b-unk" cn
    case "$l" in
        OK)   cls="b-ok" ;;
        WARN) cls="b-warn" ;;
        CRIT) cls="b-crit" ;;
    esac
    cn="$(lvl_cn "$l")"
    printf '<span class="bdg %s">%s</span>' "$cls" "$cn"
}

ic() {  # 内联 SVG 小图标：$1=ok|warn|crit|unk
    case "$1" in
        ok)   printf '<svg class="ic" viewBox="0 0 16 16" fill="none" stroke="#15803d" stroke-width="2"><path d="M3 8.5l3.2 3.2L13 5"/></svg>' ;;
        warn) printf '<svg class="ic" viewBox="0 0 16 16" fill="none" stroke="#d97706" stroke-width="2"><path d="M8 2.5l6 11H2z"/><path d="M8 6.5v3"/><circle cx="8" cy="11.6" r=".6" fill="#d97706"/></svg>' ;;
        crit) printf '<svg class="ic" viewBox="0 0 16 16" fill="none" stroke="#c62828" stroke-width="2"><circle cx="8" cy="8" r="6"/><path d="M5.6 5.6l4.8 4.8M10.4 5.6l-4.8 4.8"/></svg>' ;;
        *)    printf '<svg class="ic" viewBox="0 0 16 16" fill="none" stroke="#64748b" stroke-width="2"><circle cx="8" cy="8" r="6"/><path d="M8 7.2v3.4"/><circle cx="8" cy="5.2" r=".6" fill="#64748b"/></svg>' ;;
    esac
}

build_report() {
    local total_items=$((N_OK+N_WARN+N_CRIT+N_UNK))
    local verdict="OK" verdict_cn="全部通过" verdict_desc="所有检查项均通过，无需处理。"
    if [ "$N_CRIT" -gt 0 ]; then
        verdict="CRIT"; verdict_cn="存在严重故障"
        verdict_desc="检测到服务不可用项，请立即按下方问题清单处理。"
    elif [ "$N_WARN" -gt 0 ]; then
        verdict="WARN"; verdict_cn="存在告警"
        verdict_desc="核心读写正常，但存在需要关注的项目。"
    elif [ "$N_UNK" -gt 0 ]; then
        verdict="UNK"; verdict_cn="有待确认项"
        verdict_desc="未能完成全部检查，详见问题清单。"
    fi

    local n_nodes=0
    for _ in $REDIS_NODES; do n_nodes=$((n_nodes+1)); done
    [ "$DEMO" = "1" ] && n_nodes=3

    cat > "$REPORT_HTML" <<'HTMLHEAD'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<title>A7 ZAIN CRM 三方服务巡检报告</title>
<style>
  * { box-sizing: border-box; }
  body { margin:0; background:#f5f7fa; color:#1a2330;
         font: 13px/1.65 -apple-system, "Segoe UI", "Microsoft YaHei", "PingFang SC", Arial, sans-serif; }
  .wrap { max-width: 1180px; margin: 0 auto; padding: 22px 20px 48px; }
  .hd { background:#12395e; color:#fff; border-radius:10px; padding:18px 22px; }
  .hd h1 { margin:0 0 6px; font-size:20px; font-weight:600; letter-spacing:.3px; }
  .hd .meta { font-size:12px; color:#c9d8e6; }
  .hd .meta b { color:#fff; font-weight:600; }
  .banner { margin:14px 0 16px; border-radius:10px; padding:14px 18px; display:flex; gap:14px; align-items:flex-start; background:#fff; border:1px solid #d8dee6; }
  .banner.c-ok { border-left:5px solid #15803d; }
  .banner.c-warn { border-left:5px solid #d97706; }
  .banner.c-crit { border-left:5px solid #c62828; }
  .banner.c-unk { border-left:5px solid #64748b; }
  .banner .big { font-size:16px; font-weight:700; margin-bottom:2px; }
  .banner .desc { font-size:12px; color:#5b6673; }
  .cards { display:flex; gap:12px; margin-bottom:18px; flex-wrap:wrap; }
  .card { flex:1 1 150px; background:#fff; border:1px solid #d8dee6; border-radius:10px; padding:13px 15px; }
  .card .k { font-size:12px; color:#5b6673; }
  .card .v { font-size:24px; font-weight:700; margin-top:2px; line-height:1.2; }
  .card.crit .v { color:#c62828; } .card.warn .v { color:#d97706; }
  .card.ok .v { color:#15803d; } .card.unk .v { color:#64748b; }
  h2.sec { font-size:15px; margin:26px 0 10px; padding-left:10px; border-left:4px solid #1f6fb2; }
  h2.sec .sub { font-size:12px; color:#5b6673; font-weight:400; margin-left:8px; }
  .box { background:#fff; border:1px solid #d8dee6; border-radius:10px; padding:4px 0; overflow:hidden; }
  table { width:100%; border-collapse:collapse; font-size:12.5px; }
  th, td { text-align:left; padding:8px 10px; border-bottom:1px solid #eef1f5; vertical-align:top; }
  th { background:#f7f9fc; color:#44505f; font-weight:600; white-space:nowrap; font-size:12px; }
  tr:last-child td { border-bottom:none; }
  td.mono, .mono { font-family: ui-monospace, Consolas, "Courier New", monospace; font-size:12px; }
  .bdg { display:inline-block; padding:1px 7px; border-radius:20px; font-size:11.5px; font-weight:600; white-space:nowrap; }
  .b-ok { background:#e7f6ec; color:#15803d; border:1px solid #bfe6cb; }
  .b-warn { background:#fdf3e3; color:#b45309; border:1px solid #f3dcb5; }
  .b-crit { background:#fdeaea; color:#c62828; border:1px solid #f3c9c9; }
  .b-unk { background:#eef1f5; color:#5b6673; border:1px solid #d8dee6; }
  .ic { width:14px; height:14px; vertical-align:-2px; margin-right:4px; }
  .iss { background:#fff; border:1px solid #d8dee6; border-radius:10px; padding:12px 15px; margin-bottom:9px; }
  .iss.i-crit { border-left:5px solid #c62828; }
  .iss.i-warn { border-left:5px solid #d97706; }
  .iss.i-unk  { border-left:5px solid #64748b; }
  .iss .t { font-size:13px; }
  .iss .s { font-size:11.5px; color:#5b6673; margin-top:5px; }
  .none { background:#fff; border:1px dashed #bfe6cb; border-radius:10px; padding:16px; color:#15803d; font-size:13px; }
  .foot { margin-top:26px; font-size:11.5px; color:#5b6673; line-height:1.9; }
  .foot code { background:#eef1f5; padding:1px 5px; border-radius:4px; }
  .kpi { font-weight:700; }
  .topo { background:#f0f5fb; border:1px solid #cfe0f0; border-left:4px solid #1f6fb2;
          border-radius:8px; padding:9px 13px; margin:0 0 10px; font-size:12.5px; color:#1a2330; }
</style>
</head>
<body>
<div class="wrap">
HTMLHEAD

    # 头部
    cat >> "$REPORT_HTML" <<HTML
  <div class="hd">
    <h1>A7 ZAIN CRM 三方服务巡检报告</h1>
    <div class="meta">
      巡检时间 <b>${START_TS}</b>　·　执行主机 <b>$(hostname 2>/dev/null) (10.11.139.85)</b>　·　检查范围 <b>${ONLY_SVC}</b>
      <br>生成于 <b>$(date '+%Y-%m-%d %H:%M:%S')</b>　·　脚本 <b>check_3rdservice.sh v${VERSION}</b>　·　配置 <b>$([ "$CONFIG_ENV_LOADED" = "1" ] && echo "已加载 config.env" || echo "内置默认值")</b>
    </div>
  </div>

  <div class="banner c-$(printf '%s' "$verdict" | tr 'A-Z' 'a-z')">
    $(ic "$(printf '%s' "$verdict" | tr 'A-Z' 'a-z')")
    <div>
      <div class="big">总体结论：${verdict_cn}</div>
      <div class="desc">${verdict_desc}　检查项 ${total_items} 个：通过 <b>${N_OK}</b> · 告警 <b>${N_WARN}</b> · 严重 <b>${N_CRIT}</b> · 待确认 <b>${N_UNK}</b></div>
    </div>
  </div>

  <div class="cards">
    <div class="card"><div class="k">检查节点</div><div class="v">${n_nodes}</div></div>
    <div class="card"><div class="k">检查项</div><div class="v">${total_items}</div></div>
    <div class="card crit"><div class="k">严重</div><div class="v">${N_CRIT}</div></div>
    <div class="card warn"><div class="k">告警</div><div class="v">${N_WARN}</div></div>
    <div class="card ok"><div class="k">通过</div><div class="v">${N_OK}</div></div>
  </div>
HTML

    # ---- 逐服务：节点矩阵 ----
    local svc
    for svc in ${SERVICES_SEEN[@]+"${SERVICES_SEEN[@]}"}; do
        cat >> "$REPORT_HTML" <<HTML
  <h2 class="sec">${svc} 集群<span class="sub">进程 / 端口 / 连通 / 角色 / 复制 / 读写 / 哨兵</span></h2>
  ${TOPO_DESC:+<div class='topo'>${TOPO_DESC}</div>}
  <div class="box">
    <table>
      <thead><tr>
        <th>节点</th><th>IP</th><th>redis-server</th><th>redis-sentinel</th>
        <th>端口</th><th>TCP</th><th>角色</th><th>同步</th><th>读写</th><th>哨兵</th><th>结论</th>
      </tr></thead>
      <tbody>
HTML
        local r_node r_ip
        for r_node in $(printf '%s\n' "${ROWS[@]}" | awk -F'|' -v s="$svc" '$1==s {print $2}' | sort -u); do
            r_ip="$(printf '%s\n' "${ROWS[@]}" | awk -F'|' -v s="$svc" -v n="$r_node" '$1==s && $2==n {print $3; exit}')"
            local v_srv v_sen v_lst v_tcp v_role v_sync v_rw v_sent
            v_srv="$(cell_level "$r_ip" "进程 redis-server")"
            v_sen="$(cell_level "$r_ip" "进程 redis-sentinel")"
            v_lst="$(cell_level "$r_ip" "端口监听")"
            v_tcp="$(cell_level "$r_ip" "TCP 可达")"
            v_role="$(cell_level "$r_ip" "角色")"
            v_sync="$(cell_level "$r_ip" "复制同步")"
            v_rw="$(cell_level "$r_ip" "读写测试")"
            v_sent="$(cell_level "$r_ip" "哨兵服务")"
            local nv; nv="$(node_verdict "$r_ip")"
            cat >> "$REPORT_HTML" <<HTML
        <tr>
          <td><b>${r_node}</b></td>
          <td class="mono">${r_ip}</td>
          <td>$([ -n "$v_srv" ] && lvl_badge "$v_srv" || echo '<span class="bdg b-unk">—</span>')</td>
          <td>$([ -n "$v_sen" ] && lvl_badge "$v_sen" || echo '<span class="bdg b-unk">—</span>')</td>
          <td>$([ -n "$v_lst" ] && lvl_badge "$v_lst" || echo '<span class="bdg b-unk">—</span>')</td>
          <td>$([ -n "$v_tcp" ] && lvl_badge "$v_tcp" || echo '<span class="bdg b-unk">—</span>')</td>
          <td>$([ -n "$v_role" ] && lvl_badge "$v_role" || echo '<span class="bdg b-unk">—</span>')</td>
          <td>$([ -n "$v_sync" ] && lvl_badge "$v_sync" || echo '<span class="bdg b-unk">—</span>')</td>
          <td>$([ -n "$v_rw" ] && lvl_badge "$v_rw" || echo '<span class="bdg b-unk">—</span>')</td>
          <td>$([ -n "$v_sent" ] && lvl_badge "$v_sent" || echo '<span class="bdg b-unk">—</span>')</td>
          <td>$(lvl_badge "$nv")</td>
        </tr>
HTML
        done
        cat >> "$REPORT_HTML" <<'HTML'
      </tbody>
    </table>
  </div>
HTML
    done

    # ---- 问题清单 ----
    cat >> "$REPORT_HTML" <<'HTML'
  <h2 class="sec">问题清单<span class="sub">按严重程度排列，逐条给出节点与端口</span></h2>
HTML
    if [ "${#ISSUES[@]}" -eq 0 ]; then
        cat >> "$REPORT_HTML" <<'HTML'
  <div class="none">所有检查项均通过：redis 进程齐、端口通、集群 ok、读写正常。</div>
HTML
    else
        # 按严重程度分组输出：CRIT → WARN → UNK，组内保持检查顺序（节点顺序）
        local it lvl txt want
        for want in CRIT WARN UNK; do
            for it in "${ISSUES[@]}"; do
                lvl="${it%%|*}"; txt="${it#*|}"
                [ "$lvl" = "$want" ] || continue
                local cls="i-unk" lc="unk"
                case "$lvl" in CRIT) cls="i-crit"; lc="crit" ;; WARN) cls="i-warn"; lc="warn" ;; esac
                cat >> "$REPORT_HTML" <<HTML
  <div class="iss ${cls}">
    <div class="t">$(ic "$lc")$(lvl_badge "$lvl")　${txt}</div>
  </div>
HTML
            done
        done
    fi

    # ---- 全量明细 ----
    cat >> "$REPORT_HTML" <<'HTML'
  <h2 class="sec">全量明细<span class="sub">机读结果同目录 .tsv，原始采集在 raw/</span></h2>
  <div class="box">
    <table>
      <thead><tr><th>服务</th><th>节点</th><th>IP</th><th>检查项</th><th>预期</th><th>实测</th><th>级别</th><th>说明</th></tr></thead>
      <tbody>
HTML
    local row f1 f2 f3 f4 f5 f6 f7 f8
    for row in "${ROWS[@]}"; do
        IFS='|' read -r f1 f2 f3 f4 f5 f6 f7 f8 <<< "$row"
        cat >> "$REPORT_HTML" <<HTML
        <tr>
          <td>${f1}</td><td>${f2}</td><td class="mono">${f3}</td><td>${f4}</td>
          <td>$(h "$f5")</td><td class="mono">$(h "$f6")</td><td>$(lvl_badge "$f7")</td>
          <td style="color:#5b6673;font-size:11.5px">$(h "$f8")</td>
        </tr>
HTML
    done
    cat >> "$REPORT_HTML" <<'HTML'
      </tbody>
    </table>
  </div>
HTML

    # ---- 页脚 ----
    cat >> "$REPORT_HTML" <<HTML
  <div class="foot">
    <b>判定口径</b>：严重 = 进程缺失 / 端口未监听 / TCP 不通 / master_link_status≠up / 读写失败 / 无 master 或多 master / 节点不可达 / 认证被拒；
    告警 = 哨兵无主节点或认知不一致 / 进程重复 / 端口与预期不符 / 主从链路长时间空闲；
    待确认 = 未配 REDIS_PASSWORD 或远端缺 redis-cli 导致无法验证（不等于故障）。<br>
    <b>主从口径</b>：从节点 <code>READONLY</code> 是正常状态，不作为失败；「可读写」由 master 证明，「复制是否通」由从节点能否读到 master 刚写入的 key 证明。<br>
    <b>端口口径</b>：节点表里的端口是「预期值」；进程在但实际绑定端口不同时，按实际端口继续探测并给告警，不会误判成「进程缺失」。<br>
    <b>redis 节点表</b>：<code>${REDIS_NODES}</code><br>
    <b>读写校验</b>：在 master 新建 key（<code>${REDIS_KEY_PREFIX}:&lt;master-ip&gt;:&lt;时间戳&gt;</code>，SET 带 EX 60）→ 读回比对 → 各从节点 GET 同一 key（最多等 3s，验证复制）→ DEL，不残留数据。<br>
    <b>待接入</b>：mq / nacos / minio —— 检查逻辑待补充，脚本已留 <code>check_mq / check_nacos / check_minio</code> 接口，补完自动出现在本报告中。<br>
    <b>产物</b>：$(basename "$REPORT_HTML") · $(basename "$REPORT_TSV") · raw/ · log/
  </div>
</div>
</body>
</html>
HTML

    # TSV
    {
        printf 'service\tnode\tip\titem\texpected\tactual\tlevel\tdetail\n'
        local row f1 f2 f3 f4 f5 f6 f7 f8
        for row in "${ROWS[@]}"; do
            IFS='|' read -r f1 f2 f3 f4 f5 f6 f7 f8 <<< "$row"
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$f1" "$f2" "$f3" "$f4" "$f5" "$f6" "$f7" "$f8"
        done
    } > "$REPORT_TSV"

    ok "报告已生成：${REPORT_HTML}"
    ok "明细已生成：${REPORT_TSV}"
}

# ---------------------------------------------------------------------------
# 10. 清理历史任务目录
# ---------------------------------------------------------------------------
prune_old() {
    [ "$DO_PRUNE" = "1" ] || return 0
    [ -d "$OUTPUT_BASE" ] || return 0
    local d
    local cnt=0
    while IFS= read -r d; do
        [ -z "$d" ] && continue
        rm -rf -- "$d" && cnt=$((cnt+1))
    done <<< "$(find "$OUTPUT_BASE" -maxdepth 1 -type d -name '3rdservice_check_*' -mtime +"$KEEP_DAYS" 2>/dev/null)"
    [ "$cnt" -gt 0 ] && info "已清理 ${cnt} 个超过 ${KEEP_DAYS} 天的历史任务目录"
    return 0
}

# ---------------------------------------------------------------------------
# 11. 发信
# ---------------------------------------------------------------------------
send_mail() {
    [ "$DO_MAIL" = "1" ] || { info "已指定不发信（-m），报告保留在本地"; return 0; }
    if [ "$MAIL_ON_ALARM" = "1" ] && [ "$N_CRIT" -eq 0 ] && [ "$N_WARN" -eq 0 ]; then
        info "策略为「有告警才发信」（--mail-on-alarm）且本次无告警/严重，跳过发信$([ "$N_UNK" -gt 0 ] && echo "（但有 ${N_UNK} 项待确认）")"
        return 0
    fi

    [ "$DRY_RUN" = "1" ] && { info "[dry-run] 将发送邮件给：${RECP_TO}"; return 0; }

    local msh="${BIN_PATH}/smtp_send_mail.sh"
    [ -r "$msh" ] || msh="${BIN_PATH}/smtp_send_email.sh"     # 兼容另一种命名
    [ -r "$msh" ] || { warn "找不到发信脚本：${BIN_PATH}/smtp_send_mail.sh，报告未发送（本地已有：${REPORT_HTML}）"; return 0; }
    [ -n "$RECP_TO" ] || { warn "收件人为空（config.env 的 RECP_LIST 或 -r 参数），报告未发送"; return 0; }
    [ -n "${EMAIL_SERVER_IP:-}" ] || { warn "未配置 EMAIL_SERVER_IP（config.env），报告未发送"; return 0; }

    local level_txt="正常"
    [ "$N_WARN" -gt 0 ] && level_txt="告警"
    [ "$N_CRIT" -gt 0 ] && level_txt="严重"
    [ "$N_CRIT" -eq 0 ] && [ "$N_WARN" -eq 0 ] && [ "$N_UNK" -gt 0 ] && level_txt="部分待确认"
    local unk_txt=""
    [ "$N_UNK" -gt 0 ] && unk_txt=" / 待确认 ${N_UNK}"

    info "发送邮件 → ${RECP_TO}"
    info "（DATA 阶段网关要做内容扫描，10~15 秒无输出属正常，请等 250 响应后再中断）"
    EMAIL_SERVER_IP="${EMAIL_SERVER_IP}" \
    EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}" \
    EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}" \
    RECP_TO="$RECP_TO" \
    EMAIL_TITLE="[A7 ZAIN CRM] 三方服务巡检 ${level_txt}（严重 ${N_CRIT} / 告警 ${N_WARN}${unk_txt}）$(date '+%m-%d %H:%M')" \
    EMAIL_CONTENT="$REPORT_HTML" \
    EMAIL_LOGPATH="$LOG_DIR" \
    bash "$msh"
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        ok "邮件已发送（正文=报告 HTML）"
    else
        err "邮件发送失败（rc=${rc}），报告仍在：${REPORT_HTML}"
        return $rc
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 12. 主流程
# ---------------------------------------------------------------------------
declare -A NODE_MODE
T_START="$(now_ms)"

if [ "$DRY_RUN" = "1" ]; then
    hr
    info "[dry-run] 将执行："
    info "  redis 节点表 : ${REDIS_NODES}"
    info "  每节点检查   : 进程(redis-server/sentinel) → 端口监听 → 从本机 TCP → role/master_link_status → info sentinel"
    info "  跨节点检查   : 找出唯一 master → master SET/GET → 各 replica GET 同一 key（验证复制）→ DEL"
    info "  产物         : ${REPORT_HTML} / ${REPORT_TSV} / raw/ / log/"
    [ "$DO_MAIL" = "1" ] && info "  发信         : ${RECP_TO:-<未配置>}"
    # dry-run 仍然探测一次登录方式，便于提前发现密码/免密问题
    if [ "$DEMO" = "0" ]; then
        for spec in $REDIS_NODES; do
            ip="${spec%%:*}"
            info "  登录方式 ${ip} : $(detect_mode "$ip")"
        done
    fi
    exit 0
fi

case ",${ONLY_SVC}," in
    *,redis,*) check_redis ;;
esac
case ",${ONLY_SVC}," in
    *,mq,*)    check_mq ;;
esac
case ",${ONLY_SVC}," in
    *,nacos,*) check_nacos ;;
esac
case ",${ONLY_SVC}," in
    *,minio,*) check_minio ;;
esac

if [ "${#ROWS[@]}" -eq 0 ]; then
    die "没有任何检查结果（-only '${ONLY_SVC}' 可能拼写有误，或节点表为空）"
fi

build_report
prune_old

T_END="$(now_ms)"; COST=$(( T_END - T_START )); RC=0
hr
info "汇总：通过 ${N_OK} · 告警 ${N_WARN} · 严重 ${N_CRIT} · 待确认 ${N_UNK} ｜ ${#REDIS_IPS[@]} 节点 · 耗时 $(( COST / 1000 )).$(( COST % 1000 / 100 ))s"

RC=0
if [ "$N_CRIT" -gt 0 ]; then
    err "存在严重项，请查看报告：${REPORT_HTML}"
    RC=2
elif [ "$N_WARN" -gt 0 ]; then
    warn "存在告警项，请查看报告：${REPORT_HTML}"
    RC=1
elif [ "$N_UNK" -gt 0 ]; then
    ok "无告警/严重，但 ${N_UNK} 项待确认：${REPORT_HTML}"
    info "提示：待确认项多为「未配置 REDIS_PASSWORD」或「远端缺 redis-cli」；若 redis 开启了认证，在 config.env 加一行 REDIS_PASSWORD='密码' 后重跑即可验证集群与读写"
else
    ok "全部通过：${REPORT_HTML}"
fi
info "退出码：${RC}"
send_mail || exit 4
exit "$RC"

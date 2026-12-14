#!/bin/bash
# =============================================================================
#  diag_dump_log.sh — A7 ZAIN CRM Dump 日志回传诊断（取日志 → 回传 → 打包 → 邮件）
#
#  执行环境 : 10.11.139.85（pr-k8s01），用户 bservice
#  取数目标 : omm@10.11.139.121（pr-db-smc-b），远端目录 /opt/dump/log
#  依赖     : ${BIN_PATH}/smtp_send_mail.sh   （纯 bash SMTP 发信）
#             ${BIN_PATH}/config.env          （共享配置：收件人、SMTP 参数）
#             bash 4+ / base64 / ssh / scp / awk / sed（zip 缺失时自动回退 tar.gz）
#
#  用法
#    ./diag_dump_log.sh                  # 取远端「日期最大」的 dump 日志并发信
#    ./diag_dump_log.sh -d 20261213      # 取指定日期的日志（该日期全部分段文件一起取）
#    ./diag_dump_log.sh -n               # 试运行：仅做只读探测并打印将执行的命令，不回传/不发信
#    ./diag_dump_log.sh -m               # 只采集 + 打包，不发信
#    ./diag_dump_log.sh -r "a@x.com;b@y.com"   # 临时覆盖收件人（默认取 config.env 的 RECP_LIST）
#    ./diag_dump_log.sh -k 7             # 历史目录保留 7 天（默认继承 config.env 的 KEEP_DAYS=3）
#    ./diag_dump_log.sh --no-prune       # 不清理历史目录
#    ./diag_dump_log.sh --keep-old       # 不清空同名任务目录（默认清空重建）
#    ./diag_dump_log.sh --send-empty     # 远端无匹配文件时仍发一封「未发现日志」邮件
#    ./diag_dump_log.sh --mail-retry 3   # 发信失败最多重试 3 次（默认 5 次，0=不重试）
#    ./diag_dump_log.sh --ssh-timeout 30 # ssh 连接超时（默认 60 秒）
#    ./diag_dump_log.sh -h               # 帮助
#
#  ⚠️ 参数差异提醒
#    generateWSRReport.sh 的 -t 表示「最近 N 小时」，本脚本没有 -t；日期一律用
#    -d yyyyMMdd 指定（不传 -d = 取远端最大日期）。勿把 WSR 的 -t 24 照搬过来。
#
#  取值口径
#    · 远端仅认 /opt/dump/log 顶层、文件名形如 yyyyMMdd.log 的文件
#      （也兼容 yyyyMMdd.<序号>.log 分段命名），忽略子目录、.bak、临时文件
#    · 不传 -d：取日期前缀最大的一组；传 -d：取该日期的一组，无则退出码 2
#    · 正在写入的当天文件按「取走瞬间的内容」快照处理，不等待、不加锁
#
#  只读保证
#    全程不删除、不修改、不移动远端任何文件；回传只是读操作。
#
#  产出（${LOCAL_DIR} = ${EMAIL_BASE}/${TASKNAME}）
#    dump/<yyyyMMdd>.log                 回传的原始日志
#    diag_dump_log_email_<日期>.html     邮件正文（文件清单）
#    ${TASKNAME}.zip                     邮件附件（原始日志打包；无 zip 时为 .tar.gz）
#    log/${TASKNAME}.log                 编排日志（含 SMTP 完整输出段）
#    status.tsv                          结构化结果（文件/大小/行数/MD5/状态）
#
#  退出码 : 0 全部成功 | 1 有文件回传失败或 MD5 不符 | 2 前置检查失败 / 无匹配文件
#           3 邮件发送失败（发信子流程内部的 90=切目录失败，也统一归到 3）
# =============================================================================

# 自举：保证跑在「真正的 bash」里（dash/ksh 无 BASH_VERSION；`sh 脚本` 在 SUSE 上
# 是 bash 的 POSIX 模式，会禁掉进程替换等语法，靠 -o posix 识别后重入）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
# 不强制改 LC_ALL：SUSE 上 C.UTF-8 未必存在，强行设置会让 grep/sed 处理中文出错
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# ---------------------------------------------------------------------------
# 0. 环境变量（全部可用外部环境变量覆盖，正常不用改）
# ---------------------------------------------------------------------------
export SCRIPT_PATH="${SCRIPT_PATH:-/home/bservice/email}"
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"
export EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"

### 取数目标：dump 日志所在节点（pr-db-smc-b）
DUMP_HOST="${DUMP_HOST:-10.11.139.121}"
DUMP_HOSTNAME="${DUMP_HOSTNAME:-pr-db-smc-b}"
DUMP_USER="${DUMP_USER:-omm}"
SSH_PORT="${SSH_PORT:-22}"
REMOTE_DUMP_DIR="${REMOTE_DUMP_DIR:-/opt/dump/log}"
### 命令覆盖点：默认用系统 ssh/scp；需要走跳板/自定义客户端时可在外部指定
SSH_BIN="${SSH_BIN:-ssh}"
SCP_BIN="${SCP_BIN:-scp}"

### 参数默认值
DDATE=""                  # 空 = 自动取远端最大日期
DDATE_GIVEN=0
SSH_TIMEOUT="${SSH_TIMEOUT:-60}"
SEND_EMPTY=0
DO_MAIL=1
DRY_RUN=0
PRUNE_OLD=1
CLEAN_DIR=1
MAIL_RETRY_MAX="${MAIL_RETRY_MAX:-5}"
MAIL_RETRY_INTERVAL="${MAIL_RETRY_INTERVAL:-300}"
LOCK_DIR="/tmp/diag_dump_log.lock"

### StrictHostKeyChecking=no 兼容 OpenSSH 5.x~7.x（accept-new 是 7.6+ 才有）
SSH_OPTS=(-o "ConnectTimeout=${SSH_TIMEOUT}" -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR)

# ---------------------------------------------------------------------------
# 1. 基础函数
# ---------------------------------------------------------------------------
MKLOG=0               # 日志文件可用后置 1
TASKNAME=""; LOCAL_DIR=""; LOG_DIR=""; LOG_FILE=""
DUMP_DIR=""; HTML_PATH=""; ZIP_PATH=""; STATUS_TSV=""

log() {
    local lvl="$1"; shift
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] [${lvl}] $*"
    printf '%s\n' "$line"
    [ "$MKLOG" = "1" ] && printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null
    return 0
}
info() { log INFO "$@"; }
ok()   { log OK   "$@"; }
warn() { log WARN "$@"; }
err()  { log FAIL "$@"; }
die()  { err "$*"; echo ""; echo "中止：$*" >&2; exit 2; }

hr() { printf '%s\n' "------------------------------------------------------------"; }

usage() {
    # 打印文件头的注释块（跳过 shebang），作为帮助信息
    awk 'NR>1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next } else { exit } }' "$0"
    exit 0
}

### 人类可读大小（MB 保留一位小数，四舍五入，和 ls -lh 对得上）
hsize() {
    local n="${1:-0}" t
    if   [ "$n" -lt 1024 ];      then printf '%s B' "$n"
    elif [ "$n" -lt 1048576 ];   then printf '%s KB' "$(( (n + 512) / 1024 ))"
    else
        t=$(( (n * 10 + 524288) / 1048576 ))
        printf '%s.%s MB' "$((t / 10))" "$((t % 10))"
    fi
}

### 时间戳转可读（失败则原样返回）
fmt_ts() {
    local ts="${1:-0}"
    case "$ts" in ''|*[!0-9]*) printf '%s' "$ts"; return 0 ;; esac
    date -d "@${ts}" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '%s' "$ts"
}

# ---------------------------------------------------------------------------
# 2. 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -d|--date)
            [ $# -ge 2 ] || die "$1 需要一个日期参数（yyyyMMdd）"
            case "$2" in
                [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
                *) die "日期格式错误：'$2'，应为 yyyyMMdd（8 位数字）" ;;
            esac
            date -d "${2:0:4}-${2:4:2}-${2:6:2}" +%Y%m%d >/dev/null 2>&1 \
                || die "不是有效日期：$2"
            DDATE="$2"; DDATE_GIVEN=1; shift 2 ;;
        -t|--hours)
            die "-t 参数已移除：本脚本按「日期」取日志，请改用 -d yyyyMMdd
     例：./$(basename "$0") -d 20261213" ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -m|--no-mail) DO_MAIL=0; shift ;;
        -r|--to)
            [ $# -ge 2 ] || die "$1 需要收件人（分号分隔）"
            RECP_TO="$2"; shift 2 ;;
        -k|--keep-days)
            [ $# -ge 2 ] || die "$1 需要一个天数参数"
            case "$2" in ''|*[!0-9]*) die "保留天数必须是非负整数：'$2'" ;; esac
            KEEP_DAYS="$2"; shift 2 ;;
        --no-prune) PRUNE_OLD=0; shift ;;
        --keep-old) CLEAN_DIR=0; shift ;;
        --send-empty) SEND_EMPTY=1; shift ;;
        --ssh-timeout)
            [ $# -ge 2 ] || die "$1 需要一个秒数"
            case "$2" in ''|*[!0-9]*) die "超时秒数必须是非负整数：'$2'" ;; esac
            SSH_TIMEOUT="$2"
            SSH_OPTS=(-o "ConnectTimeout=${SSH_TIMEOUT}" -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR)
            shift 2 ;;
        --mail-retry)
            [ $# -ge 2 ] || die "$1 需要一个数字参数（重试次数，0=不重试）"
            case "$2" in ''|*[!0-9]*) die "重试次数必须是非负整数：'$2'" ;; esac
            MAIL_RETRY_MAX="$2"; shift 2 ;;
        --mail-retry-interval)
            [ $# -ge 2 ] || die "$1 需要一个数字参数（重试间隔秒数）"
            case "$2" in ''|*[!0-9]*) die "重试间隔必须是非负整数秒：'$2'" ;; esac
            MAIL_RETRY_INTERVAL="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

# ---------------------------------------------------------------------------
# 3. 加载共享配置（收件人 / SMTP 参数）
# ---------------------------------------------------------------------------
### 查找顺序：显式 CONFIG_ENV > ${BIN_PATH}/config.env > 脚本自身目录/config.env
### 优先级：调用时显式 export 的变量 > config.env > 脚本内置默认值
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
        echo "警告：配置文件加载失败，改用内置默认值：$CONFIG_ENV" >&2
    fi
elif [ -e "$CONFIG_ENV" ]; then
    echo "警告：配置文件不可读（权限？），改用内置默认值：$CONFIG_ENV" >&2
fi

### 收件人：-r 覆盖 > config.env 的 RECP_LIST。
### 只在真要发信时强制要求，-m 仅采集时允许为空（避免「只想取日志」被配置卡住）。
if [ -z "${RECP_TO:-}" ]; then
    if [ -n "${RECP_LIST[*]:-}" ]; then
        RECP_TO="$(IFS=';'; printf '%s' "${RECP_LIST[*]}")"
    fi
fi
RECP_TO="${RECP_TO:-}"
if [ "$DO_MAIL" = "1" ] && [ -z "$RECP_TO" ]; then
    echo "错误：收件人为空。请检查 ${CONFIG_ENV} 的 RECP_LIST，或用 -r \"a@x.com;b@y.com\" 指定" >&2
    exit 2
fi
export RECP_TO
RECP_CNT=0
if [ -n "$RECP_TO" ]; then
    RECP_CNT=$(( $(printf '%s' "$RECP_TO" | tr -cd ';' | wc -c) + 1 ))
fi
export RECP_CNT

export EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
export EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
export EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"
export EMAIL_SERVER_IP EMAIL_SERVER_PORT EMAIL_FROM

### 保留天数：命令行 -k > config.env 的 KEEP_DAYS > 内置 3
KEEP_DAYS="${KEEP_DAYS:-3}"
case "${KEEP_DAYS:-}" in ''|*[!0-9]*) warn "KEEP_DAYS 非法（'${KEEP_DAYS:-}'），回落为 3"; KEEP_DAYS=3 ;; esac

T_ALL0=$(date +%s)

# ---------------------------------------------------------------------------
# 4. 运行锁
# ---------------------------------------------------------------------------
### mkdir 是原子操作，比检查文件存在更可靠。
### 陈旧锁（超过 2 小时，正常一次运行远小于此）自动清除，避免人工中断后永久卡死。
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    if [ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +120 2>/dev/null)" ]; then
        warn "发现超过 2 小时的陈旧锁，自动清除：$LOCK_DIR"
        rm -rf "$LOCK_DIR" 2>/dev/null
        mkdir "$LOCK_DIR" 2>/dev/null || die "无法获取运行锁：$LOCK_DIR"
    else
        die "已有另一个实例在运行（锁：$LOCK_DIR）。
     确认无进程后执行： rm -rf $LOCK_DIR"
    fi
fi
trap 'rm -rf "$LOCK_DIR" 2>/dev/null' EXIT

# ---------------------------------------------------------------------------
# 5. 远端执行通道
# ---------------------------------------------------------------------------
### 远端登录 shell 可能是 tcsh（DB 节点实测如此），bash 语法会被原样抛错。
### 做法：本地 bash 代码 base64 编码 → 远端 `base64 -d | bash -s -- args`，
###       彻底绕开 tcsh 与引号嵌套问题；base64 字符集不含 shell 元字符，绝对安全。
run_remote() {   # $1=远端 bash 代码；其余为该代码的位置参数
    local code="$1"; shift
    local b64="" args="" a
    b64="$(printf '%s' "$code" | base64 | tr -d '\n')" || return 91
    for a in "$@"; do
        args="${args} '$(printf '%s' "$a" | sed "s/'/'\\\\''/g")'"
    done
    # shellcheck disable=SC2086
    "$SSH_BIN" "${SSH_OPTS[@]}" -p "$SSH_PORT" "${DUMP_USER}@${DUMP_HOST}" \
        "echo ${b64} | base64 -d | bash -s --${args}"
}

### 远端列举：只输出带 @@ 前缀的结构化行。
### ⚠️ ssh 认证后可能插入 Banner / Last login，本地只认 ^@@ 行，绝不按行号取值。
REMOTE_LIST_CODE=$(cat <<'EOS'
set -u
dir="$1"
cd "$dir" 2>/dev/null || { printf '@@ERR\tCD_FAIL\t%s\n' "$dir"; exit 3; }
shopt -s nullglob
n=0
for f in *.log; do
    base="${f%.log}"
    case "$base" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])     ok=1 ;;
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].*)   ok=1 ;;
        *)                                            ok=0 ;;
    esac
    [ "$ok" = 1 ] || continue
    sz=$(stat -c %s "$f" 2>/dev/null || echo 0)
    mt=$(stat -c %Y "$f" 2>/dev/null || echo 0)
    ln=$(wc -l < "$f" 2>/dev/null | tr -d ' ')
    printf '@@FILE\t%s\t%s\t%s\t%s\t%s\n' "$f" "${base:0:8}" "$sz" "$mt" "${ln:-0}"
    n=$((n + 1))
done
[ "$n" -gt 0 ] || printf '@@EMPTY\t%s\n' "$dir"
printf '@@DONE\n'
EOS
)

### 远端 MD5：优先 md5sum；没有则回 @@NOMD5，本地降级为「大小比对」
REMOTE_MD5_CODE=$(cat <<'EOS'
set -u
dir="$1"; shift
cd "$dir" 2>/dev/null || { printf '@@ERR\tCD_FAIL\n'; exit 3; }
if ! command -v md5sum >/dev/null 2>&1; then
    printf '@@NOMD5\n'
    exit 0
fi
for f in "$@"; do
    if [ -f "$f" ]; then
        printf '@@MD5\t%s\t%s\n' "$f" "$(md5sum "$f" 2>/dev/null | awk '{print $1}')"
    else
        printf '@@MD5\t%s\t-\n' "$f"
    fi
done
printf '@@DONE\n'
EOS
)

# ---------------------------------------------------------------------------
# 6. 前置检查
# ---------------------------------------------------------------------------
hr
info "=============== diag_dump_log.sh 启动 ==============="
info " 执行主机   : $(hostname -s 2>/dev/null || hostname) / $(id -un)"
info " 取数目标   : ${DUMP_USER}@${DUMP_HOST}（${DUMP_HOSTNAME}）"
info " 远端目录   : ${REMOTE_DUMP_DIR}"
info " 日期口径   : $([ "$DDATE_GIVEN" = "1" ] && echo "指定 ${DDATE}" || echo "自动 = 远端目录最大日期")"
info " 配置文件   : ${CONFIG_ENV}$([ "$CONFIG_ENV_LOADED" = "1" ] || echo "（未加载）")"
info " 收件人     : ${RECP_CNT} 个（${RECP_TO:-未设置}）"
info " 运行模式   : $([ "$DRY_RUN" = "1" ] && echo "DRY-RUN（不发信）" || ([ "$DO_MAIL" = "1" ] && echo "采集 + 发信" || echo "仅采集（-m）"))"
hr

SMTP_SH=""
for cand in "${BIN_PATH}/smtp_send_mail.sh" "${_SELF_DIR}/smtp_send_mail.sh"; do
    [ -r "$cand" ] && { SMTP_SH="$cand"; break; }
done
if [ "$DO_MAIL" = "1" ] && [ "$DRY_RUN" != "1" ] && [ -z "$SMTP_SH" ]; then
    die "找不到发信脚本 smtp_send_mail.sh
     已查找：${BIN_PATH}/smtp_send_mail.sh 、${_SELF_DIR}/smtp_send_mail.sh
     请用 BIN_PATH 指定其所在目录"
fi

info "--- 检查 ssh 连通性（${DUMP_USER}@${DUMP_HOST}:${SSH_PORT}，超时 ${SSH_TIMEOUT}s）---"
if [ "$DRY_RUN" = "1" ]; then
    info "    [DRY-RUN] 将执行：ssh ${SSH_OPTS[*]} -p ${SSH_PORT} ${DUMP_USER}@${DUMP_HOST} 'true'"
elif ! "$SSH_BIN" "${SSH_OPTS[@]}" -p "$SSH_PORT" "${DUMP_USER}@${DUMP_HOST}" true >/dev/null 2>&1; then
    die "ssh 互信不通：${DUMP_USER}@${DUMP_HOST}
     修复（在 10.11.139.85 的 $(id -un) 用户下执行）：
         ssh-copy-id -p ${SSH_PORT} ${DUMP_USER}@${DUMP_HOST}
     自查：
         ssh -o BatchMode=yes -p ${SSH_PORT} ${DUMP_USER}@${DUMP_HOST} 'echo ok'"
else
    ok "ssh 可用"
fi

### 主机名校验：不一致只警告不中止（现场改过名、或走浮动 IP 时都应允许继续）
R_HOSTNAME=""
if [ "$DRY_RUN" != "1" ]; then
    R_HOSTNAME="$(run_remote 'set -u; printf "@@HOST\t%s\n" "$(hostname -s 2>/dev/null || hostname)"' 2>/dev/null \
                  | tr -d '\r' | awk -F'\t' 'index($1,"@@HOST")==1{h=$2} END{print h}')"
    if [ -n "$R_HOSTNAME" ]; then
        if [ "$R_HOSTNAME" = "$DUMP_HOSTNAME" ]; then
            ok "远端主机名核对一致：${R_HOSTNAME}"
        else
            warn "远端主机名 '${R_HOSTNAME}' 与期望 '${DUMP_HOSTNAME}' 不一致（继续执行）"
        fi
    else
        warn "无法读取远端主机名（不影响后续取数）"
    fi
fi

# ---------------------------------------------------------------------------
# 7. 远端列举 + 选日期
# ---------------------------------------------------------------------------
info "--- 列举远端 dump 日志 ---"
if [ "$DRY_RUN" = "1" ]; then
    info "    [DRY-RUN] 将执行：ssh ... 'cd ${REMOTE_DUMP_DIR} && ls *.log'（base64 摆渡）"
fi
LIST_RAW="$(run_remote "$REMOTE_LIST_CODE" "$REMOTE_DUMP_DIR" 2>&1)"
LIST_RC=$?
LIST_LINES="$(printf '%s\n' "$LIST_RAW" | grep -a '^@@FILE' || true)"

if printf '%s\n' "$LIST_RAW" | grep -aq '^@@ERR.*CD_FAIL'; then
    die "远端目录不可进入：${REMOTE_DUMP_DIR}
     （检查路径是否存在、${DUMP_USER} 是否有读权限）"
fi
if [ -z "$LIST_LINES" ]; then
    if printf '%s\n' "$LIST_RAW" | grep -aq '^@@EMPTY'; then
        warn "远端目录内没有符合命名规则的日志：${REMOTE_DUMP_DIR}"
    else
        warn "远端列举未返回任何文件（ssh rc=${LIST_RC}）"
        printf '%s\n' "$LIST_RAW" | grep -av '^@@' | sed 's/^/    /' | head -10
    fi
    if [ "$SEND_EMPTY" = "1" ] && [ "$DO_MAIL" = "1" ] && [ "$DRY_RUN" != "1" ]; then
        warn "--send-empty 已指定，继续生成「未发现日志」邮件"
        SEL_DATE="$(date '+%Y%m%d')"
        SEL_LINES=""
    else
        die "无可用日志文件，终止（如需照常发信，请加 --send-empty）"
    fi
else
    ALL_DATES="$(printf '%s\n' "$LIST_LINES" | awk -F'\t' '{print $3}' | sort -u)"
    MAX_DATE="$(printf '%s\n' "$ALL_DATES" | tail -1)"
    info "    远端可用日期：$(printf '%s' "$ALL_DATES" | tr '\n' ' ')"
    if [ "$DDATE_GIVEN" = "1" ]; then
        SEL_DATE="$DDATE"
        if ! printf '%s\n' "$ALL_DATES" | grep -qx "$SEL_DATE"; then
            if [ "$SEND_EMPTY" = "1" ] && [ "$DO_MAIL" = "1" ] && [ "$DRY_RUN" != "1" ]; then
                warn "指定日期 ${SEL_DATE} 无日志，--send-empty 生效，继续发「未发现日志」邮件"
                SEL_LINES=""
            else
                die "指定日期 ${SEL_DATE} 在远端不存在（可用：$(printf '%s' "$ALL_DATES" | tr '\n' ' ')）"
            fi
        fi
    else
        SEL_DATE="$MAX_DATE"
        info "    未指定日期，自动取最大日期：${SEL_DATE}"
    fi
    SEL_LINES="$(printf '%s\n' "$LIST_LINES" | awk -F'\t' -v d="$SEL_DATE" '$3==d')"
fi
[ -n "${SEL_LINES:-}" ] && ok "选定日期 ${SEL_DATE}，文件 $(printf '%s\n' "$SEL_LINES" | wc -l | tr -d ' ') 个"

# ---------------------------------------------------------------------------
# 8. 任务目录
# ---------------------------------------------------------------------------
TASKNAME="Dump_Diag_${SEL_DATE}"
LOCAL_DIR="${EMAIL_BASE}/${TASKNAME}"
LOG_DIR="${LOCAL_DIR}/log"
LOG_FILE="${LOG_DIR}/${TASKNAME}.log"
DUMP_DIR="${LOCAL_DIR}/dump"
HTML_PATH="${LOCAL_DIR}/diag_dump_log_email_${SEL_DATE}.html"
ZIP_PATH="${LOCAL_DIR}/${TASKNAME}.zip"
STATUS_TSV="${LOCAL_DIR}/status.tsv"

if [ "$DRY_RUN" = "1" ]; then
    info "    [DRY-RUN] 任务目录：${LOCAL_DIR}（不创建）"
else
    ### 同名目录默认清空重建，避免上一轮的旧日志混进本次附件（--keep-old 保留）
    if [ -d "$LOCAL_DIR" ] && [ "$CLEAN_DIR" = "1" ]; then
        PREV_DIR="${EMAIL_BASE%/}/.prevlog"
        mkdir -p "$PREV_DIR" 2>/dev/null
        [ -f "$LOG_FILE" ] && cp -f "$LOG_FILE" "${PREV_DIR}/${TASKNAME}.$(date '+%Y%m%d_%H%M%S').log" 2>/dev/null
        rm -rf -- "$LOCAL_DIR" 2>/dev/null || die "无法清理旧任务目录：$LOCAL_DIR"
        info "    已清空旧任务目录：${LOCAL_DIR}（旧日志已归档到 ${PREV_DIR}）"
    fi
    mkdir -p "$DUMP_DIR" "$LOG_DIR" 2>/dev/null \
        || die "无法创建任务目录：${DUMP_DIR}（权限？）"
    : > "$LOG_FILE" 2>/dev/null || warn "日志文件不可写：$LOG_FILE（仅屏幕输出）"
    MKLOG=1
    info "任务目录已建立：${LOCAL_DIR}"
fi

# ---------------------------------------------------------------------------
# 9. 回传 + 校验
# ---------------------------------------------------------------------------
FILES_OK=0; FILES_FAIL=0; FAIL_LIST=""; TOTAL_BYTES=0
### status.tsv 只在任务目录真实存在时初始化（DRY-RUN 下不建目录）
if [ "$MKLOG" = "1" ]; then : > "$STATUS_TSV" 2>/dev/null || true; fi

if [ -n "${SEL_LINES:-}" ]; then
    info "--- 回传日志文件 ---"
    if [ "$DRY_RUN" = "1" ]; then
        printf '%s\n' "$SEL_LINES" | while IFS=$'\t' read -r _tag _fn _fd _sz _mt _ln; do
            info "    [DRY-RUN] scp ${DUMP_USER}@${DUMP_HOST}:${REMOTE_DUMP_DIR}/${_fn} -> ${DUMP_DIR}/（$(hsize "$_sz")，${_ln} 行）"
        done
        FILES_OK="$(printf '%s\n' "$SEL_LINES" | wc -l | tr -d ' ')"
    else
        while IFS=$'\t' read -r _tag _fn _fd _sz _mt _ln; do
            [ "$_tag" = "@@FILE" ] || continue
            [ -n "$_fn" ] || continue
            _dst="${DUMP_DIR}/${_fn}"
            info "    回传 ${_fn}（$(hsize "${_sz:-0}")，${_ln:-0} 行，远端 $(fmt_ts "$_mt")）"
            if "$SCP_BIN" -q "${SSH_OPTS[@]}" -P "$SSH_PORT" \
                    "${DUMP_USER}@${DUMP_HOST}:${REMOTE_DUMP_DIR}/${_fn}" "$_dst" 2>/dev/null; then
                _lcls="$(stat -c %s "$_dst" 2>/dev/null || echo 0)"
                if [ "$_lcls" = "$_sz" ]; then
                    ok "    大小一致：${_lcls} bytes"
                else
                    warn "    大小不符：远端 ${_sz} / 本地 ${_lcls}（可能正在写入）"
                fi
                FILES_OK=$((FILES_OK + 1))
                TOTAL_BYTES=$((TOTAL_BYTES + _lcls))
                printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$_fn" "$_lcls" "${_ln:-0}" "$_mt" "-" "OK" >> "$STATUS_TSV"
            else
                err "    回传失败：${_fn}"
                FILES_FAIL=$((FILES_FAIL + 1))
                FAIL_LIST="${FAIL_LIST}${FAIL_LIST:+,}${_fn}"
                printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$_fn" "${_sz:-0}" "${_ln:-0}" "${_mt:-0}" "-" "SCP_FAIL" >> "$STATUS_TSV"
                rm -f -- "$_dst" 2>/dev/null
            fi
        done <<< "$SEL_LINES"
    fi
fi

### MD5 校验：仅对已成功回传的文件做；远端无 md5sum 时降级为「大小比对」（上文已做）
MD5_NOTE="未校验"
if [ "$DRY_RUN" != "1" ] && [ "$FILES_OK" -gt 0 ]; then
    info "--- MD5 校验 ---"
    _flist=()
    while IFS=$'\t' read -r _n _s _l _m _h _st; do
        [ "${_st:-}" = "OK" ] && _flist+=("$_n")
    done < "$STATUS_TSV"

    if [ "${#_flist[@]}" -eq 0 ]; then
        warn "    无可校验文件"
    else
        MD5_RAW="$(run_remote "$REMOTE_MD5_CODE" "$REMOTE_DUMP_DIR" "${_flist[@]}" 2>&1)"
        if printf '%s\n' "$MD5_RAW" | grep -aq '^@@NOMD5'; then
            MD5_NOTE="远端无 md5sum，已按文件大小比对"
            warn "    ${MD5_NOTE}"
        else
            MD5_BAD=0
            printf '%s\n' "$MD5_RAW" | awk -F'\t' 'index($1,"@@MD5")==1{print $2"\t"$3}' > /tmp/dump_md5_$$.tsv
            while IFS=$'\t' read -r _rn _rh; do
                [ -n "$_rn" ] || continue
                _local_path="${DUMP_DIR}/${_rn}"
                [ -f "$_local_path" ] || { warn "    本地缺失，跳过：${_rn}"; continue; }
                _lh="$(md5sum "$_local_path" 2>/dev/null | awk '{print $1}')"
                if [ "$_rh" = "$_lh" ] && [ -n "$_lh" ]; then
                    ok "    MD5 一致：${_rn}"
                    awk -F'\t' -v OFS='\t' -v n="$_rn" -v h="$_lh" \
                        '$1==n{$5=h; $6="OK(md5)"}1' "$STATUS_TSV" > "${STATUS_TSV}.tmp" \
                        && mv -f "${STATUS_TSV}.tmp" "$STATUS_TSV"
                else
                    MD5_BAD=$((MD5_BAD + 1))
                    err "    MD5 不符：${_rn}（远端 ${_rh:-空} / 本地 ${_lh:-空}）"
                    FAIL_LIST="${FAIL_LIST}${FAIL_LIST:+,}${_rn}(md5)"
                    awk -F'\t' -v OFS='\t' -v n="$_rn" \
                        '$1==n{$6="MD5_FAIL"}1' "$STATUS_TSV" > "${STATUS_TSV}.tmp" \
                        && mv -f "${STATUS_TSV}.tmp" "$STATUS_TSV"
                fi
            done < /tmp/dump_md5_$$.tsv
            rm -f "/tmp/dump_md5_$$.tsv"
            if [ "$MD5_BAD" -eq 0 ]; then
                MD5_NOTE="全部一致"
            else
                MD5_NOTE="${MD5_BAD} 个不符"
                FILES_FAIL=$((FILES_FAIL + MD5_BAD))
            fi
        fi
    fi
elif [ "$DRY_RUN" = "1" ]; then
    MD5_NOTE="DRY-RUN 未校验"
fi

# ---------------------------------------------------------------------------
# 10. 邮件正文（仅文件清单）
# ---------------------------------------------------------------------------
build_html() {
    local gen_ts; gen_ts="$(date '+%Y-%m-%d %H:%M:%S')"
    local i=0 fn sz ln mt md5 st szh sttxt
    {
        printf '<!DOCTYPE html>\n<html><head><meta charset="utf-8"><title>%s</title></head>\n' \
               "DUMP LOG ${SEL_DATE}"
        printf '<body style="margin:0;padding:0;background:#f5f6f8;">\n'
        printf '<div style="max-width:960px;margin:0 auto;padding:24px 20px;font-family:-apple-system,\x27Segoe UI\x27,\x27Microsoft YaHei\x27,Arial,sans-serif;color:#222;font-size:14px;line-height:1.6;">\n'
        printf '<h2 style="margin:0 0 4px;font-size:19px;color:#12325a;">A7 ZAIN CRM — Dump 日志回传清单</h2>\n'
        printf '<p style="margin:0 0 16px;color:#888;font-size:12px;">%s 自动生成</p>\n' "diag_dump_log.sh"
        printf '<table cellspacing="0" cellpadding="0" style="width:100%%;border-collapse:collapse;margin-bottom:16px;font-size:13px;">\n'
        printf '<tr><td style="padding:6px 10px;background:#eef2f7;border:1px solid #dbe3ec;width:110px;color:#44536b;">目标主机</td><td style="padding:6px 10px;border:1px solid #dbe3ec;">%s（%s）</td></tr>\n' \
               "$DUMP_HOSTNAME" "$DUMP_HOST"
        printf '<tr><td style="padding:6px 10px;background:#eef2f7;border:1px solid #dbe3ec;color:#44536b;">远端目录</td><td style="padding:6px 10px;border:1px solid #dbe3ec;">%s</td></tr>\n' \
               "$REMOTE_DUMP_DIR"
        printf '<tr><td style="padding:6px 10px;background:#eef2f7;border:1px solid #dbe3ec;color:#44536b;">采集日期</td><td style="padding:6px 10px;border:1px solid #dbe3ec;"><b>%s</b></td></tr>\n' \
               "$SEL_DATE"
        printf '<tr><td style="padding:6px 10px;background:#eef2f7;border:1px solid #dbe3ec;color:#44536b;">文件 / 大小</td><td style="padding:6px 10px;border:1px solid #dbe3ec;">%s 个 / %s</td></tr>\n' \
               "$FILES_OK" "$(hsize "$TOTAL_BYTES")"
        printf '<tr><td style="padding:6px 10px;background:#eef2f7;border:1px solid #dbe3ec;color:#44536b;">完整性</td><td style="padding:6px 10px;border:1px solid #dbe3ec;">%s</td></tr>\n' \
               "$MD5_NOTE"
        printf '<tr><td style="padding:6px 10px;background:#eef2f7;border:1px solid #dbe3ec;color:#44536b;">执行信息</td><td style="padding:6px 10px;border:1px solid #dbe3ec;">%s / %s / %s</td></tr>\n' \
               "$(hostname -s 2>/dev/null || hostname)" "$(id -un)" "$gen_ts"
        printf '</table>\n'

        if [ -s "${STATUS_TSV:-/dev/null}" ]; then
            printf '<table cellspacing="0" cellpadding="0" style="width:100%%;border-collapse:collapse;font-size:13px;">\n'
            printf '<tr style="background:#12325a;color:#fff;">'
            printf '<th style="padding:8px 10px;border:1px solid #12325a;width:38px;">#</th>'
            printf '<th style="padding:8px 10px;border:1px solid #12325a;text-align:left;">文件名</th>'
            printf '<th style="padding:8px 10px;border:1px solid #12325a;width:88px;">大小</th>'
            printf '<th style="padding:8px 10px;border:1px solid #12325a;width:78px;">行数</th>'
            printf '<th style="padding:8px 10px;border:1px solid #12325a;width:150px;">远端修改时间</th>'
            printf '<th style="padding:8px 10px;border:1px solid #12325a;width:170px;">MD5</th>'
            printf '<th style="padding:8px 10px;border:1px solid #12325a;width:80px;">状态</th>'
            printf '</tr>\n'
            while IFS=$'\t' read -r fn sz ln mt md5 st; do
                [ -n "$fn" ] || continue
                i=$((i + 1))
                szh="$(hsize "${sz:-0}")"
                case "${st:-}" in
                    OK*) sttxt="正常" ;;
                    SCP_FAIL) sttxt="回传失败" ;;
                    MD5_FAIL) sttxt="校验不符" ;;
                    *) sttxt="${st:-未知}" ;;
                esac
                printf '<tr>'
                printf '<td style="padding:6px 10px;border:1px solid #dbe3ec;text-align:center;color:#888;">%s</td>' "$i"
                printf '<td style="padding:6px 10px;border:1px solid #dbe3ec;word-break:break-all;">%s</td>' "$fn"
                printf '<td style="padding:6px 10px;border:1px solid #dbe3ec;text-align:right;">%s</td>' "$szh"
                printf '<td style="padding:6px 10px;border:1px solid #dbe3ec;text-align:right;">%s</td>' "${ln:-0}"
                printf '<td style="padding:6px 10px;border:1px solid #dbe3ec;text-align:center;">%s</td>' "$(fmt_ts "$mt")"
                printf '<td style="padding:6px 10px;border:1px solid #dbe3ec;font-family:Consolas,monospace;font-size:11px;word-break:break-all;">%s</td>' "${md5:-—}"
                printf '<td style="padding:6px 10px;border:1px solid #dbe3ec;text-align:center;">%s</td>' "$sttxt"
                printf '</tr>\n'
            done < "$STATUS_TSV"
            printf '</table>\n'
        else
            printf '<div style="padding:14px;border:1px solid #f0c36d;background:#fff8e5;color:#8a6100;">本次未发现或未成功回传任何日志文件。</div>\n'
        fi

        printf '<p style="margin:18px 0 0;padding-top:12px;border-top:1px solid #e3e8ef;color:#949ba6;font-size:12px;">'
        printf '原始日志已打包见附件；本脚本仅回传，不修改远端文件。如需指定日期重取：'
        printf '<code style="background:#f0f2f5;padding:1px 4px;">./diag_dump_log.sh -d yyyyMMdd</code>'
        printf '</p>\n'
        printf '</div>\n</body></html>\n'
    }
    return 0
}

if [ -s "${STATUS_TSV:-/dev/null}" ] || [ "$DRY_RUN" != "1" ]; then
    if [ "$DRY_RUN" = "1" ]; then
        info "    [DRY-RUN] 将生成正文：${HTML_PATH}"
    elif build_html > "$HTML_PATH" 2>/dev/null; then
        ok "正文已生成：${HTML_PATH}（$(hsize "$(stat -c %s "$HTML_PATH" 2>/dev/null || echo 0)")）"
    else
        warn "正文生成失败，改用纯文本正文"
    fi
fi

# ---------------------------------------------------------------------------
# 11. 打包
# ---------------------------------------------------------------------------
HAS_ATTACH=0
if [ "$DRY_RUN" = "1" ]; then
    info "    [DRY-RUN] 将打包：${ZIP_PATH}"
elif [ "$FILES_OK" -gt 0 ]; then
    info "--- 打包附件 ---"
    if command -v zip >/dev/null 2>&1; then
        ( cd "$DUMP_DIR" && zip -q -j "$ZIP_PATH" ./*.log ) 2>/dev/null
        [ -s "$ZIP_PATH" ] || warn "zip 未产出内容（可能 dump/ 为空）"
    else
        warn "未安装 zip，回退 tar.gz"
        ZIP_PATH="${LOCAL_DIR}/${TASKNAME}.tar.gz"
        tar czf "$ZIP_PATH" -C "$DUMP_DIR" . 2>/dev/null
    fi
    if [ -s "$ZIP_PATH" ]; then
        HAS_ATTACH=1
        ZIP_BYTES="$(stat -c %s "$ZIP_PATH" 2>/dev/null || echo 0)"
        ok "附件已生成：${ZIP_PATH}（$(hsize "$ZIP_BYTES")）"
        [ "$ZIP_BYTES" -gt 9961472 ] && \
            warn "附件接近 10MB 上限，SMTP 可能拒收（552）；建议用 -d 分日期取，或人工下载"
    else
        warn "附件生成失败，本次不带附件发信"
    fi
fi

# ---------------------------------------------------------------------------
# 12. 发送邮件（失败自动重试）
# ---------------------------------------------------------------------------
# 单次发信：跑一次 smtp_send_mail.sh，完整输出落进 LOG_FILE 的 SMTP 段，
#           屏幕上只摘关键行。返回其退出码：
#             0 成功 | 1 参数/环境错误 | 2 TCP 连接失败 | 3 SMTP 协议/传输失败 | 4 收件人全被拒
smtp_send_once() {
    local _out _rc
    _out="$(
        cd "$(dirname "$SMTP_SH")" || exit 90
        bash "./$(basename "$SMTP_SH")" 2>&1
    )"
    _rc=$?
    printf '\n===== SMTP %s =====\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$_out" >> "$LOG_FILE"
    printf '%s\n' "$_out" | grep -aE '收件人|附件|投递成功|投递失败|全部 .* 被拒|结果:' | sed 's/^/    /'
    SMTP_LAST_OUT="$_out"
    return "$_rc"
}

# 值得重试的失败：连接类与传输类，过几分钟通常自己好了
#   rc=2 TCP 连不上 | rc=3 连上但会话不走 | rc=4 全部收件人被拒（中继临时拒绝）
# 不值得重试：rc=1 参数/环境错误，重试多少次都一样
mail_retryable() {
    case "${1:-}" in
        2|3|4) return 0 ;;
        *)     return 1 ;;
    esac
}

probe_smtp_port() {
    command -v timeout >/dev/null 2>&1 || return 0
    local _h="${EMAIL_SERVER_IP:-}" _p="${EMAIL_SERVER_PORT:-25}"
    [ -n "$_h" ] || return 0
    if timeout 5 bash -c "exec 3<>/dev/tcp/${_h}/${_p}" 2>/dev/null; then
        info "    端口探测：${_h}:${_p} TCP 可连"
    else
        warn "    端口探测：${_h}:${_p} TCP 不可连（超时或被拒，网络侧问题居多）"
    fi
    return 0
}

case "${MAIL_RETRY_MAX:-}" in
    ''|*[!0-9]*) warn "MAIL_RETRY_MAX 非法（'${MAIL_RETRY_MAX:-}'），回落为 5"; MAIL_RETRY_MAX=5 ;;
esac
case "${MAIL_RETRY_INTERVAL:-}" in
    ''|*[!0-9]*) warn "MAIL_RETRY_INTERVAL 非法（'${MAIL_RETRY_INTERVAL:-}'），回落为 300"; MAIL_RETRY_INTERVAL=300 ;;
esac

export EMAIL_TITLE="A7 ZAIN CRM DUMP LOG ${SEL_DATE} @${DUMP_HOSTNAME}"
export EMAIL_CONTENT="$HTML_PATH"
export EMAIL_ATTACHMENT="$ZIP_PATH"
export EMAIL_LOGPATH="$LOG_DIR"
[ "$HAS_ATTACH" = "1" ] || export EMAIL_ATTACHMENT=""

MAIL_RC=0; MAIL_TRY=0; MAIL_NOTE=""; SMTP_LAST_OUT=""
if [ "$DO_MAIL" != "1" ]; then
    warn "已指定 -m，跳过发信"
elif [ "$DRY_RUN" = "1" ]; then
    info "DRY-RUN：将执行  cd $(dirname "${SMTP_SH:-$BIN_PATH/smtp_send_mail.sh}") && bash smtp_send_mail.sh"
    info "         标题：${EMAIL_TITLE}"
    info "         正文：${EMAIL_CONTENT}"
    info "         附件：${EMAIL_ATTACHMENT:-无}"
    info "         收件人：${RECP_TO}"
elif [ ! -s "$HTML_PATH" ]; then
    err "正文文件缺失，拒绝发送空邮件：$HTML_PATH"
    MAIL_RC=1; MAIL_NOTE="（正文缺失）"
else
    info "--- 发送邮件 ---"
    MAIL_MAX_TRY=$(( MAIL_RETRY_MAX + 1 ))
    if [ "$MAIL_RETRY_MAX" -gt 0 ]; then
        info "发信重试策略：失败后 ${MAIL_RETRY_INTERVAL} 秒重试，最多重试 ${MAIL_RETRY_MAX} 次（共 ${MAIL_MAX_TRY} 次尝试）"
    else
        info "发信重试策略：已关闭（--mail-retry 0），仅发送一次"
    fi

    while : ; do
        MAIL_TRY=$(( MAIL_TRY + 1 ))
        [ "$MAIL_TRY" -gt 1 ] && info "第 ${MAIL_TRY}/${MAIL_MAX_TRY} 次尝试 ..."

        smtp_send_once
        MAIL_RC=$?

        if [ "$MAIL_RC" -eq 0 ]; then
            if [ "$MAIL_TRY" -gt 1 ]; then
                ok "邮件发送成功（第 ${MAIL_TRY} 次尝试成功，${RECP_CNT} 个收件人）"
                MAIL_NOTE="（首发失败，第 ${MAIL_TRY} 次重试成功）"
            else
                ok "邮件发送成功（${RECP_CNT} 个收件人）"
            fi
            break
        fi

        if ! mail_retryable "$MAIL_RC"; then
            err "邮件发送失败，rc=${MAIL_RC}；该类错误重试无效（参数/环境问题），不再重试"
            err "    完整输出见 ${LOG_FILE} 的 SMTP 段"
            MAIL_NOTE="（不可重试的失败，rc=${MAIL_RC}）"
            break
        fi

        if [ "$MAIL_TRY" -ge "$MAIL_MAX_TRY" ]; then
            if [ "$MAIL_RETRY_MAX" -gt 0 ]; then
                err "邮件发送失败，已重试 ${MAIL_RETRY_MAX} 次仍未成功，rc=${MAIL_RC}"
                MAIL_NOTE="（重试 ${MAIL_RETRY_MAX} 次后仍失败，rc=${MAIL_RC}）"
            else
                err "邮件发送失败，rc=${MAIL_RC}（未开启重试）"
                MAIL_NOTE="（rc=${MAIL_RC}）"
            fi
            err "    完整输出见 ${LOG_FILE} 的 SMTP 段；日志与附件已保留在 ${LOCAL_DIR}，可手工补发"
            break
        fi

        warn "邮件发送失败 rc=${MAIL_RC}，${MAIL_RETRY_INTERVAL} 秒后重试（第 $(( MAIL_TRY + 1 ))/${MAIL_MAX_TRY} 次，剩余重试额度 $(( MAIL_MAX_TRY - MAIL_TRY ))）"
        probe_smtp_port
        sleep "$MAIL_RETRY_INTERVAL"
    done
    unset MAIL_MAX_TRY
fi
unset SMTP_LAST_OUT 2>/dev/null || true

# ---------------------------------------------------------------------------
# 13. 清理历史任务目录（默认保留 KEEP_DAYS 天，--no-prune 关闭）
# ---------------------------------------------------------------------------
PRUNE_PATTERN='Dump_Diag_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
if [ "$PRUNE_OLD" = "1" ] && [ "$DRY_RUN" != "1" ]; then
    info "--- 清理 ${KEEP_DAYS} 天前的历史目录（${EMAIL_BASE}）---"
    OLD_DIRS="$(find "$EMAIL_BASE" -mindepth 1 -maxdepth 1 -type d -name "$PRUNE_PATTERN" \
                    -mtime +"$KEEP_DAYS" 2>/dev/null | sort)"
    if [ -z "$OLD_DIRS" ]; then
        info "    无超过 ${KEEP_DAYS} 天的目录，无需清理"
    else
        printf '%s\n' "$OLD_DIRS" | while IFS= read -r d; do
            case "$d" in
                "${EMAIL_BASE%/}"/${PRUNE_PATTERN})
                    if [ "$(readlink -f "$d" 2>/dev/null)" = "$(readlink -f "$LOCAL_DIR" 2>/dev/null)" ]; then
                        warn "    跳过当前任务目录：$d"
                        continue
                    fi
                    D_SZ="$(du -sh "$d" 2>/dev/null | awk '{print $1}')"
                    if rm -rf -- "$d"; then
                        info "    已删除：$d（${D_SZ:-?}）"
                    else
                        warn "    删除失败（权限？）：$d"
                    fi
                    ;;
                *) warn "    跳过非预期路径：$d" ;;
            esac
        done
    fi

    PREV_DIR="${EMAIL_BASE%/}/.prevlog"
    if [ -d "$PREV_DIR" ]; then
        P_CNT="$(find "$PREV_DIR" -type f -name '*.log' -mtime +"$KEEP_DAYS" 2>/dev/null | wc -l | tr -d ' ')"
        if [ "${P_CNT:-0}" -gt 0 ]; then
            find "$PREV_DIR" -type f -name '*.log' -mtime +"$KEEP_DAYS" -delete 2>/dev/null \
                && info "    已清理 ${P_CNT} 个超期归档日志（${PREV_DIR}）"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 14. 汇总
# ---------------------------------------------------------------------------
T_ALL1=$(date +%s)
hr
info "=============== 任务结束 ==============="
info " 采集日期 : ${SEL_DATE}"
info " 文件结果 : 成功 ${FILES_OK} / 失败 ${FILES_FAIL}"
[ -n "$FAIL_LIST" ] && info " 失败文件 : ${FAIL_LIST}"
info " 数据大小 : $(hsize "$TOTAL_BYTES")"
info " 完整性   : ${MD5_NOTE}"
info " 任务目录 : ${LOCAL_DIR}"

if [ "$DRY_RUN" = "1" ]; then
    ATTACH_STATE="DRY-RUN，未打包"
elif [ "$HAS_ATTACH" = "1" ]; then
    ATTACH_STATE="${EMAIL_ATTACHMENT}（$(hsize "$(stat -c%s "$EMAIL_ATTACHMENT" 2>/dev/null || echo 0)")）"
else
    ATTACH_STATE="未生成"
fi
if [ "$DRY_RUN" = "1" ]; then
    MAIL_STATE="DRY-RUN，未发送"
elif [ "$DO_MAIL" != "1" ]; then
    MAIL_STATE="未发送（-m）"
elif [ "$MAIL_RC" -eq 0 ]; then
    MAIL_STATE="已发送 -> ${RECP_CNT} 个收件人（共尝试 ${MAIL_TRY:-1} 次）${MAIL_NOTE:-}"
else
    MAIL_STATE="发送失败，rc=${MAIL_RC}，共尝试 ${MAIL_TRY:-1} 次（见日志 SMTP 段）${MAIL_NOTE:-}"
fi
info " 附件     : ${ATTACH_STATE}"
info " 邮件     : ${MAIL_STATE}"
info " 总耗时   : $((T_ALL1 - T_ALL0)) 秒"
[ "$MKLOG" = "1" ] && info " 日志     : ${LOG_FILE}"
info "========================================"

[ "$DRY_RUN" = "1" ] && exit 0
[ "$MAIL_RC" -ne 0 ] && exit 3
[ "$FILES_OK" -eq 0 ] && [ "$SEND_EMPTY" != "1" ] && exit 2
[ "$FILES_FAIL" -gt 0 ] && exit 1
exit 0

#!/bin/bash
# =============================================================================
#  generatePRk8sLog.sh — CSAPP PR 环境 K8s 应用错误日志采集与分析（日报/按需）
#
#  执行环境 : pr-k8s01 (10.11.139.85)，用户 bservice
#  依赖     : ${BIN_PATH}/smtp_send_mail.sh   （纯 bash SMTP 发信）
#             ${BIN_PATH}/config.env          （收件人 RE/ SMTP 参数；收件人缺失直接退出）
#             远端 pr-k8m01 (10.11.139.80) 的 ${REMOTE_SCRIPT}（collect_k8s_ibs_err.sh）
#             ssh + scp；无免密时需 expect（自动回退，密码取 config.env 的 CHECK_PASS）
#
#  用法
#    ./generatePRk8sLog.sh                       # 采最近 6h，发邮件
#    ./generatePRk8sLog.sh -t 2h                 # 采最近 2 小时
#    ./generatePRk8sLog.sh -t ""                 # 全量日志（不加 --since，慎用）
#    ./generatePRk8sLog.sh -N ibs                # 指定命名空间（默认 ibs）
#    ./generatePRk8sLog.sh -n                    # 试运行：只打印将执行的命令
#    ./generatePRk8sLog.sh -m                    # 只采集+回传，不发邮件
#    ./generatePRk8sLog.sh -p 7                  # 历史任务目录保留 7 天（默认 3）
#    ./generatePRk8sLog.sh -h                    # 帮助
#
#  执行链路
#    ① 本机前置检查（ssh/scp/expect、smtp_send_mail.sh、config.env、远端脚本）
#    ② 探测登录方式：ssh 免密通 → 用 key；不通 → expect + CHECK_PASS
#    ③ ssh 到 pr-k8m01 执行 collect_k8s_ibs_err.sh（远端产出 log/tsv/zip）
#    ④ scp 把三个文件回传到 ${LOCAL_DIR}
#    ⑤ 解析 TSV + log，生成 HTML 邮件正文
#    ⑥ smtp_send_mail.sh → 163 邮箱（正文 html + zip 附件）
#
#  产出（${LOCAL_DIR} = ${EMAIL_BASE}/${TASKNAME}）
#    raw_data.zip             远端原始压缩包（与附件内容一致）
#    k8s_<ns>_errResult.log   原始日志（供本机解析与留档）
#    k8s_<ns>_errResult.tsv   机读明细（pod/status/restarts/matched/result/note）
#    k8s_<ns>_dbscan.log      数据库异常明细（SQL / GaussDB / 连接池 / 事务）
#    k8s_<ns>_dbscan.tsv      机读（pod/db_hits/updates_ok/updates_zero）
#    email_body.html          邮件正文
#    ${TASKNAME}.zip          邮件附件
#    log/${TASKNAME}.log      编排日志
#    remote_run.log           远端 stdout/stderr 全量
#    summary.txt              本次结论（一行一个指标）
#
#  退出码 : 0 成功 | 1 远端采集失败（仍发信告知） | 2 前置检查失败
#           3 回传/校验失败 | 4 发信失败
# =============================================================================

# 自举：保证跑在真 bash 里（sh 调用 / POSIX 模式都会重入）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# ---------------------------------------------------------------------------
# 0. 环境变量（全部可用外部环境变量覆盖）
# ---------------------------------------------------------------------------
export SCRIPT_PATH="${SCRIPT_PATH:-/home/bservice/email}"     # 任务目录 TASKDIR 建在这里
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"         # 辅助脚本实际所在位置

### 共享配置：收件人 / SMTP 参数唯一来源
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
    if . "$CONFIG_ENV"; then CONFIG_ENV_LOADED=1; else
        echo "警告：配置文件加载失败，改用内置默认值：$CONFIG_ENV" >&2
    fi
elif [ -e "$CONFIG_ENV" ]; then
    echo "警告：配置文件不可读（权限？），改用内置默认值：$CONFIG_ENV" >&2
fi

### 任务目录：TASKNAME = generatePRk8sLog_<yyyyMMdd>_<HHMMSS>
export RUN_STAMP="${RUN_STAMP:-$(date '+%Y%m%d_%H%M%S')}"
export TASKNAME="${TASKNAME:-generatePRk8sLog_${RUN_STAMP}}"
export EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"
export LOCAL_DIR="${LOCAL_DIR:-${EMAIL_BASE}/${TASKNAME}}"
export LOG_DIR="${LOCAL_DIR}/log"
export MAIN_LOG="${LOG_DIR}/${TASKNAME}.log"
export TASKDIR="${SCRIPT_PATH}/${TASKNAME}"
[ "${SCRIPT_PATH%/}" = "${EMAIL_BASE%/}" ] && TASKDIR="${LOCAL_DIR}"

### 邮件
export EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
export EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
export EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"
### 回复线程：在 config.env 填 K8S_REPLY_TO_MSGID（原始邮件的 Message-ID），
### 之后每期报告都带上 In-Reply-To/References，客户端会折叠进同一会话。
export K8S_REPLY_TO_MSGID="${K8S_REPLY_TO_MSGID:-}"
if [ -n "$K8S_REPLY_TO_MSGID" ]; then
    export EMAIL_TITLE="Re: A7 ZAIN CRM K8S ERR LOGS ${RUN_STAMP}"
    export EMAIL_IN_REPLY_TO="$K8S_REPLY_TO_MSGID"
    export EMAIL_REFERENCES="$K8S_REPLY_TO_MSGID"
else
    export EMAIL_TITLE="A7 ZAIN CRM K8S ERR LOGS ${RUN_STAMP}"
fi
export EMAIL_CONTENT="${LOCAL_DIR}/email_body.html"
export EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"
export EMAIL_LOGPATH="${LOG_DIR}"

### 收件人：唯一定义处是 config.env 的 RECP_LIST，脚本内不留副本
if [ -z "${RECP_LIST+x}" ]; then
    echo "错误：未从 ${CONFIG_ENV} 读取到 RECP_LIST（收件人清单只在 config.env 中定义）。" >&2
    echo "      或显式 export RECP_TO=\"a@x.com;b@y.com\"。" >&2
    exit 2
fi
RECP_TO_DEFAULT="$(IFS=';'; printf '%s' "${RECP_LIST[*]:-}")"
### 默认收件人 = config.env 的 RECP_LIST（与 generateWSRReport.sh 共用同一个变量）。
### 日报的 13 人名单不写进脚本，由 crontab 的 -r 参数传入（见 setup_k8s_report_cron.sh）。
### 优先级：命令行 -r  >  config.env 的 K8S_REPORT_TO（可选覆盖）  >  RECP_LIST
export RECP_TO="${RECP_TO:-${K8S_REPORT_TO:-${RECP_TO_DEFAULT}}}"
if [ -z "$RECP_TO" ]; then
    echo "错误：收件人为空，请检查 ${CONFIG_ENV} 的 RECP_LIST" >&2
    exit 2
fi

### 远端采集机
export REMOTE_HOST="${REMOTE_HOST:-10.11.139.80}"
export REMOTE_USER="${REMOTE_USER:-bservice}"
export REMOTE_DIR="${REMOTE_DIR:-/home/bservice}"
export REMOTE_SCRIPT="${REMOTE_SCRIPT:-${REMOTE_DIR}/collect_k8s_ibs_err.sh}"
export REMOTE_OUT="${REMOTE_OUT:-/home/bservice/k8s_err_collect}"
export SSH_PORT="${SSH_PORT:-22}"
export SSH_TIMEOUT="${SSH_TIMEOUT:-20}"        # 连接/tcp 超时
export SSH_TMO="${SSH_TMO:-900}"              # 远端采集整体超时（秒），大日志留足
export SSH_PASS="${SSH_PASS:-${CHECK_PASS:-}}" # expect 回退用，默认取 config.env CHECK_PASS

### 采集参数
NAMESPACE="${NAMESPACE:-ibs}"
SINCE="${SINCE-6h}"           # 空串 = 全量；默认 6h

### 其它
KEEP_DAYS="${KEEP_DAYS:-3}"
DO_MAIL=1
DRY_RUN=0
MAIL_RETRY_MAX="${MAIL_RETRY_MAX:-2}"
MAIL_RETRY_INTERVAL="${MAIL_RETRY_INTERVAL:-30}"
LOCK_FILE="/tmp/generatePRk8sLog.lock"
PRUNE_PATTERN='generatePRk8sLog_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]'

# ---------------------------------------------------------------------------
# 1. 基础函数
# ---------------------------------------------------------------------------
MKLOG=0
log() {
    local lvl="$1"; shift
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] [${lvl}] $*"
    printf '%s\n' "$line"
    [ "$MKLOG" = "1" ] && printf '%s\n' "$line" >> "$MAIN_LOG" 2>/dev/null
    return 0
}
info() { log INFO "$@"; }
ok()   { log OK   "$@"; }
warn() { log WARN "$@"; }
err()  { log FAIL "$@"; }
die()  { err "$*"; echo ""; echo "中止：$*" >&2; exit 2; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

usage() {
    awk 'NR>1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next } else { exit } }' "$0"
    exit 0
}

hsize() {
    local n="${1:-0}"
    if   [ "$n" -lt 1024 ];    then printf '%s B' "$n"
    elif [ "$n" -lt 1048576 ]; then printf '%s KB' "$(( (n + 512) / 1024 ))"
    else
        local t=$(( (n * 10 + 524288) / 1048576 ))
        printf '%s.%s MB' "$((t / 10))" "$((t % 10))"
    fi
}

html_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# ---------------------------------------------------------------------------
# 2. 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -t|--since)
            [ $# -ge 2 ] || die "$1 需要一个时间窗参数（如 6h / 2h / 24h / 7d；空串表示全量）"
            SINCE="$2"; shift 2 ;;
        -N|--ns)
            [ $# -ge 2 ] || die "$1 需要一个命名空间"
            NAMESPACE="$2"; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -m|--no-mail) DO_MAIL=0; shift ;;
        -r|--to)
            [ $# -ge 2 ] || die "$1 需要一个收件人（多个用分号分隔）"
            RECP_TO="$2"; shift 2 ;;
        -p|--keep-days)
            [ $# -ge 2 ] || die "$1 需要一个天数"
            case "$2" in ''|*[!0-9]*) die "保留天数必须是非负整数：'$2'" ;; esac
            KEEP_DAYS="$2"; shift 2 ;;
        --mail-retry)
            [ $# -ge 2 ] || die "$1 需要一个数字（重试次数，0=不重试）"
            MAIL_RETRY_MAX="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "未知参数：$1（-h 查看用法）" ;;
    esac
done

# 参数会影响任务名与路径的地方，统一重算（TASKNAME 已含时间戳，不需 -d）
[ -n "${RECP_TO:-}" ] || die "收件人为空（-r 未给值，且 ${CONFIG_ENV} 未定义 RECP_LIST）"
export RECP_TO NAMESPACE SINCE KEEP_DAYS TASKNAME LOCAL_DIR LOG_DIR MAIN_LOG TASKDIR
export EMAIL_CONTENT EMAIL_ATTACHMENT EMAIL_LOGPATH EMAIL_TITLE
export EMAIL_IN_REPLY_TO="${EMAIL_IN_REPLY_TO:-}"
export EMAIL_REFERENCES="${EMAIL_REFERENCES:-}"

# ---------------------------------------------------------------------------
# 3. 单实例锁
# ---------------------------------------------------------------------------
if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE" || die "无法创建锁文件：$LOCK_FILE"
    flock -n 9 || die "已有另一个 generatePRk8sLog.sh 实例在运行（锁：$LOCK_FILE）"
fi

# ---------------------------------------------------------------------------
# 4. 目录准备
# ---------------------------------------------------------------------------
mkdir -p "$LOCAL_DIR" "$LOG_DIR" || die "无法创建任务目录：$LOCAL_DIR"
MKLOG=1

REMOTE_RUN_LOG="${LOCAL_DIR}/remote_run.log"
SUMMARY="${LOCAL_DIR}/summary.txt"

info "==================== generatePRk8sLog 启动 ===================="
info "任务目录   : ${LOCAL_DIR}"
info "远端采集   : ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_SCRIPT}"
info "命名空间   : ${NAMESPACE}   时间窗 : ${SINCE:-全量}"
info "收件人     : ${RECP_TO}"
[ "$DRY_RUN" = "1" ] && warn "试运行模式（-n）：只打印，不实际执行"

# ---------------------------------------------------------------------------
# 5. 前置检查
# ---------------------------------------------------------------------------
command -v ssh >/dev/null 2>&1 || die "本机未安装 ssh 客户端"
command -v scp >/dev/null 2>&1 || die "本机未安装 scp"
[ -x "${BIN_PATH}/smtp_send_mail.sh" ] || [ -r "${BIN_PATH}/smtp_send_mail.sh" ] \
    || die "找不到发信脚本：${BIN_PATH}/smtp_send_mail.sh"
[ "$DO_MAIL" = "1" ] || warn "已指定 -m：本次不发邮件"

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout="$SSH_TIMEOUT")

# ---------------------------------------------------------------------------
# 6. 登录方式：免密优先，回退 expect + 密码
# ---------------------------------------------------------------------------
SSH_MODE=""
EXP_TMP=""
cleanup() { [ -n "$EXP_TMP" ] && rm -f "$EXP_TMP" 2>/dev/null; return 0; }
trap cleanup EXIT

detect_mode() {
    if ssh -p "$SSH_PORT" "${SSH_OPTS[@]}" -o BatchMode=yes \
           "${REMOTE_USER}@${REMOTE_HOST}" true >/dev/null 2>&1; then
        SSH_MODE="key"
        ok "登录方式：ssh 免密（公钥已配）"
        return 0
    fi
    if command -v expect >/dev/null 2>&1 && [ -n "$SSH_PASS" ]; then
        SSH_MODE="expect"
        ok "登录方式：expect + 密码（免密不通，回退）"
        return 0
    fi
    err "两种登录方式都不可用：免密 ssh 失败，且本机无 expect 或未取到密码（config.env CHECK_PASS）"
    return 1
}

### expect 助手：一条脚本同时支持 ssh 执行与 scp 回传
_write_exp() {
    EXP_TMP="$(mktemp /tmp/generatePRk8sLog.exp.XXXXXX)" || die "无法创建临时 expect 脚本"
    cat > "$EXP_TMP" <<'EOT'
set timeout $env(PRK_TMO)
set pw   $env(PRK_PW)
set user $env(PRK_USER)
set host $env(PRK_HOST)
set port $env(PRK_PORT)
set rcmd $env(PRK_RCMD)
set rfile $env(PRK_RFILE)
set lfile $env(PRK_LFILE)
set mode $env(PRK_MODE)
if {$mode eq "ssh"} {
    log_user 1
    spawn ssh -p $port -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=20 -o NumberOfPasswordPrompts=1 \
        $user@$host $rcmd
} else {
    log_user 0
    spawn scp -P $port -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=20 -o NumberOfPasswordPrompts=1 \
        $user@$host:$rfile $lfile
}
expect {
    -re "(?i)are you sure you want to continue connecting" { send "yes\r"; exp_continue }
    -re "(?i)password:" { send -- "$pw\r"; exp_continue }
    -re "(?i)permission denied" { puts stderr "PRK_AUTH_FAILED"; exit 5 }
    timeout { puts stderr "PRK_TIMEOUT"; exit 6 }
    eof {}
}
catch wait result
set rc [lindex $result 3]
if {$mode eq "scp"} {
    if {$rc == 0} { puts "PRK_SCP_OK" } else { puts stderr "PRK_SCP_FAIL rc=$rc" }
}
exit $rc
EOT
}

### 远端执行（stdout/stderr 由调用方重定向）
run_remote() {
    local cmd="$1"
    export PRK_TMO="$SSH_TMO" PRK_PW="$SSH_PASS" PRK_USER="$REMOTE_USER"
    export PRK_HOST="$REMOTE_HOST" PRK_PORT="$SSH_PORT"
    export PRK_MODE="ssh" PRK_RCMD="$cmd" PRK_RFILE="" PRK_LFILE=""
    if [ -z "$EXP_TMP" ]; then _write_exp; fi
    expect -f "$EXP_TMP"
}

### 从远端拉文件
fetch_file() {
    local rfile="$1" lfile="$2"
    rm -f "$lfile"
    if [ "$SSH_MODE" = "key" ]; then
        scp -P "$SSH_PORT" "${SSH_OPTS[@]}" \
            "${REMOTE_USER}@${REMOTE_HOST}:${rfile}" "$lfile" >/dev/null 2>&1
        return $?
    fi
    export PRK_TMO=300 PRK_PW="$SSH_PASS" PRK_USER="$REMOTE_USER"
    export PRK_HOST="$REMOTE_HOST" PRK_PORT="$SSH_PORT"
    export PRK_MODE="scp" PRK_RCMD="" PRK_RFILE="$rfile" PRK_LFILE="$lfile"
    if [ -z "$EXP_TMP" ]; then _write_exp; fi
    expect -f "$EXP_TMP" >/dev/null 2>&1
}

if [ "$DRY_RUN" = "1" ]; then
    hr
    info "[dry-run] 将执行："
    info "  远端命令 : bash ${REMOTE_SCRIPT} -n ${NAMESPACE} ${SINCE:+-t ${SINCE}} -o ${REMOTE_OUT}"
    info "  回传     : ${REMOTE_OUT}/k8s_${NAMESPACE}_*.{log,tsv}（含 dbscan）+ 压缩包 → ${LOCAL_DIR}/"
    info "  发信     : ${BIN_PATH}/smtp_send_mail.sh → ${RECP_TO}"
    info "  邮件标题 : ${EMAIL_TITLE}"
    info "  回复线程 : ${EMAIL_IN_REPLY_TO:-（独立新邮件）}"
    exit 0
fi

detect_mode || exit 2

# 远端环境检查：脚本存在 + kubectl 可用
hr
info "检查远端环境 ..."
rcheck_cmd="test -r ${REMOTE_SCRIPT} && echo SCRIPT_OK || echo SCRIPT_MISSING; "
rcheck_cmd="${rcheck_cmd}command -v kubectl >/dev/null 2>&1 && echo KUBECTL_OK || echo KUBECTL_MISSING"
if [ "$SSH_MODE" = "key" ]; then
    rcheck="$(ssh -p "$SSH_PORT" "${SSH_OPTS[@]}" "${REMOTE_USER}@${REMOTE_HOST}" "$rcheck_cmd" 2>&1)"
else
    rcheck="$(run_remote "$rcheck_cmd" 2>&1)"
fi
printf '%s\n' "$rcheck" >> "$MAIN_LOG"
case "$rcheck" in
    *SCRIPT_OK*) ok "远端采集脚本存在：${REMOTE_SCRIPT}" ;;
    *) err "远端脚本不可读：${REMOTE_SCRIPT}"; printf '%s\n' "$rcheck"; exit 2 ;;
esac
case "$rcheck" in
    *KUBECTL_OK*) ok "远端 kubectl 可用" ;;
    *) err "远端 ${REMOTE_USER}@${REMOTE_HOST} 的 kubectl 不可用（PATH / kubeconfig）"; exit 2 ;;
esac

# ---------------------------------------------------------------------------
# 7. 远端采集
# ---------------------------------------------------------------------------
hr
runcmd="bash ${REMOTE_SCRIPT} -n ${NAMESPACE} -o ${REMOTE_OUT}"
[ -n "$SINCE" ] && runcmd="${runcmd} -t ${SINCE}"
info "远端执行：${runcmd}"
info "（日志量大时耗时较久，整体超时 ${SSH_TMO}s）"

t_start=$SECONDS
if [ "$SSH_MODE" = "key" ]; then
    ssh -p "$SSH_PORT" "${SSH_OPTS[@]}" "${REMOTE_USER}@${REMOTE_HOST}" "$runcmd" \
        > "$REMOTE_RUN_LOG" 2>&1
    RRC=$?
else
    run_remote "$runcmd" > "$REMOTE_RUN_LOG" 2>&1
    RRC=$?
fi
t_cost=$(( SECONDS - t_start ))

if [ $RRC -ne 0 ]; then
    warn "远端采集返回 rc=${RRC}（耗时 ${t_cost}s），仍尝试回收已有产物"
else
    ok "远端采集完成（耗时 ${t_cost}s）"
fi

### 解析远端产物路径（stdout 里 OUT_XXX= 是约定）
r_log="$(sed -n 's/^OUT_LOG=//p' "$REMOTE_RUN_LOG" | tail -1)"
r_tsv="$(sed -n 's/^OUT_TSV=//p' "$REMOTE_RUN_LOG" | tail -1)"
r_zip="$(sed -n 's/^OUT_ZIP=//p' "$REMOTE_RUN_LOG" | tail -1)"
r_dbscan="$(sed -n 's/^OUT_DBSCAN=//p' "$REMOTE_RUN_LOG" | tail -1)"
r_dbscan_tsv="$(sed -n 's/^OUT_DBSCAN_TSV=//p' "$REMOTE_RUN_LOG" | tail -1)"
[ -n "$r_log" ] || r_log="${REMOTE_OUT}/k8s_${NAMESPACE}_errResult.log"
[ -n "$r_tsv" ] || r_tsv="${REMOTE_OUT}/k8s_${NAMESPACE}_errResult.tsv"
[ -n "$r_dbscan" ] || r_dbscan="${REMOTE_OUT}/k8s_${NAMESPACE}_dbscan.log"
[ -n "$r_dbscan_tsv" ] || r_dbscan_tsv="${REMOTE_OUT}/k8s_${NAMESPACE}_dbscan.tsv"
if [ -z "$r_zip" ]; then
    r_zip="${REMOTE_OUT}/k8s_${NAMESPACE}_errResult.zip"
fi
info "远端产物：${r_zip}"

# ---------------------------------------------------------------------------
# 8. 回传与校验
# ---------------------------------------------------------------------------
hr
LOCAL_RAW_ZIP="${LOCAL_DIR}/raw_data.${r_zip##*.}"
LOCAL_LOG="${LOCAL_DIR}/$(basename "$r_log")"
LOCAL_TSV="${LOCAL_DIR}/$(basename "$r_tsv")"
LOCAL_DBSCAN="${LOCAL_DIR}/$(basename "$r_dbscan")"
LOCAL_DBSCAN_TSV="${LOCAL_DIR}/$(basename "$r_dbscan_tsv")"

fetch_file "$r_zip" "$LOCAL_RAW_ZIP"; ZRC=$?
[ -s "$LOCAL_RAW_ZIP" ] || ZRC=1
if [ $ZRC -ne 0 ]; then
    err "回传压缩包失败：${r_zip} → ${LOCAL_RAW_ZIP}"
    DO_MAIL=1   # 失败也要让人知道
else
    ok "压缩包已回传：$(hsize "$(wc -c < "$LOCAL_RAW_ZIP" | tr -d ' ')")"
    # 魔数校验：zip=PK / gzip=1f8b
    magic="$(head -c 2 "$LOCAL_RAW_ZIP" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    case "$magic" in
        504b*) ok "压缩包格式校验：zip (PK)" ; ZIP_KIND="zip" ;;
        1f8b*) ok "压缩包格式校验：gzip (1f8b)" ; ZIP_KIND="tar.gz" ;;
        *)     warn "压缩包格式异常（magic=${magic}），可能为空或损坏" ; ZIP_KIND="unknown" ;;
    esac
    # 附件扩展名必须跟随真实格式：远端没有 zip 时会回退 tar.gz，
    # 若还硬叫 .zip，收件人双击打不开（本项目已踩过一次）。
    if [ "$ZIP_KIND" = "tar.gz" ]; then
        EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.tar.gz"
    fi
fi

fetch_file "$r_log" "$LOCAL_LOG" >/dev/null 2>&1 || true
fetch_file "$r_tsv" "$LOCAL_TSV" >/dev/null 2>&1 || true
[ -s "$LOCAL_LOG" ] && ok "日志已回传：$(hsize "$(wc -c < "$LOCAL_LOG" | tr -d ' ')")" \
                    || warn "日志未能回传（${r_log}），邮件正文将只含基本统计"
[ -s "$LOCAL_TSV" ] && ok "明细 TSV 已回传" || warn "TSV 未能回传，Pod 明细表将为空"
fetch_file "$r_dbscan" "$LOCAL_DBSCAN" >/dev/null 2>&1 || true
fetch_file "$r_dbscan_tsv" "$LOCAL_DBSCAN_TSV" >/dev/null 2>&1 || true
if [ -s "$LOCAL_DBSCAN_TSV" ]; then
    ok "数据库异常扫描已回传（$(($(wc -l < "$LOCAL_DBSCAN_TSV" | tr -d ' ')-1)) 个 Pod）"
else
    warn "数据库异常扫描未回传（远端脚本可能是旧版，未带 dbscan 功能）"
fi

# 附件统一命名（内容不变，便于归档识别）
if [ -s "$LOCAL_RAW_ZIP" ] && [ $ZRC -eq 0 ]; then
    cp -f "$LOCAL_RAW_ZIP" "$EMAIL_ATTACHMENT" && ok "附件就绪：$(basename "$EMAIL_ATTACHMENT")"
else
    EMAIL_ATTACHMENT=""
    warn "无附件可发"
fi

# ---------------------------------------------------------------------------
# 9. 生成 HTML 邮件正文
# ---------------------------------------------------------------------------
hr
info "生成邮件正文 ..."

# 优先走 Python 完整报告（与本机演示邮件完全同款：GaussException 完整 SQL +
# 错误签名带后 3 行上下文）。服务器没有 python3>=3.6 或脚本缺失时，
# 自动回退到下面的 bash 摘要版，保证 cron 不会因为环境问题不发信。
REPORT_OK=0
WIN_DESC="最近 ${SINCE:-全量}（截至 $(date '+%Y-%m-%d %H:%M')）"
PY3=""
if command -v python3 >/dev/null 2>&1; then PY3="python3"
elif command -v python >/dev/null 2>&1; then PY3="python"; fi
### 报告脚本目录：服务器上跟 smtp_send_mail.sh 同放 BIN_PATH，
### 工作区里在 scripts/ 子目录，两处都找一下
REPORT_PY_DIR=""
for _d in "${BIN_PATH}" "${_SELF_DIR:-}" "${_SELF_DIR:-}/scripts"; do
    [ -n "$_d" ] || continue
    if [ -r "$_d/analyze_prk8s_err.py" ] && [ -r "$_d/gen_prk8s_report.py" ]; then
        REPORT_PY_DIR="$_d"; break
    fi
done
if [ -n "$PY3" ] && [ -n "$REPORT_PY_DIR" ] \
   && "$PY3" -c 'import sys; sys.exit(0 if sys.version_info >= (3,6) else 1)' 2>/dev/null; then
    info "检测到 ${PY3} $("$PY3" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null)，生成完整分析报告 ..."
    if "$PY3" "${REPORT_PY_DIR}/analyze_prk8s_err.py" --dir "$LOCAL_DIR" --ns "$NAMESPACE" \
             --json "${LOCAL_DIR}/stats.json" > "${LOG_DIR}/analyze.log" 2>&1 \
       && "$PY3" "${REPORT_PY_DIR}/gen_prk8s_report.py" --json "${LOCAL_DIR}/stats.json" \
             --out "$EMAIL_CONTENT" --window "$WIN_DESC" \
             --generated "$(date '+%Y-%m-%d %H:%M:%S')" > "${LOG_DIR}/report.log" 2>&1 \
       && [ -s "$EMAIL_CONTENT" ]; then
        REPORT_OK=1
        ok "完整报告已生成：$(hsize "$(wc -c < "$EMAIL_CONTENT" | tr -d ' ')")"
    else
        warn "Python 报告生成失败，回退摘要版（详见 log/analyze.log、log/report.log）"
    fi
else
    info "无 python3>=3.6 或报告脚本缺失，使用 bash 摘要版正文"
fi

gen_body() {
    local tsv="$1" logf="$2" dbtsv="${3:-}" dbdet="${4:-}"
    local ns="$NAMESPACE" since="${SINCE:-全量}" stamp ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"

    # 汇总数字（TSV 不存在时全 0）
    local n_total=0 n_bad=0 n_fail=0 n_err=0 n_lines=0 top_restart=""
    if [ -s "$tsv" ]; then
        read -r n_total n_bad n_fail n_err n_lines <<<"$(awk -F'\t' '
            NR>1 {
                total++
                isbad = 0
                if ($2 !~ /^(Running|Completed|Succeeded)$/) isbad = 1
                if ($3 ~ /^[0-9]+$/ && $3+0 > 0) isbad = 1
                if (isbad) bad++
                if ($5 == "FAIL") fail++
                if ($4 ~ /^[0-9]+$/ && $4+0 > 0) { errpod++; lines += $4 }
            }
            END {
                printf "%d %d %d %d %d\n", total, bad+0, fail+0, errpod+0, lines+0
            }' "$tsv")"
    fi

    local zipdesc="无附件"
    if [ -n "$EMAIL_ATTACHMENT" ] && [ -f "$EMAIL_ATTACHMENT" ]; then
        zipdesc="$(basename "$EMAIL_ATTACHMENT") · $(hsize "$(wc -c < "$EMAIL_ATTACHMENT" | tr -d ' ')")"
    fi

    # 数据库异常扫描汇总
    local n_db=0 n_upd_ok=0 n_upd_zero=0 n_dbpod=0
    if [ -s "$dbtsv" ]; then
        read -r n_db n_upd_ok n_upd_zero n_dbpod <<<"$(awk -F'\t' '
            NR>1 {
                if ($2 ~ /^[0-9]+$/) { hits += $2; if ($2+0 > 0) pods++ }
                if ($3 ~ /^[0-9]+$/) u1 += $3
                if ($4 ~ /^[0-9]+$/) u0 += $4
            }
            END { printf "%d %d %d %d\n", hits+0, u1+0, u0+0, pods+0 }' "$dbtsv")"
        [ -n "$n_db" ] || n_db=0
    fi

    {
        cat <<HTML
<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>PR K8s 应用错误日志 ${RUN_STAMP}</title>
<style>
body{font-family:-apple-system,"Segoe UI","Microsoft YaHei",Arial,sans-serif;color:#1f2328;background:#f6f8fa;padding:18px;}
.wrap{max-width:1000px;margin:0 auto;background:#fff;border:1px solid #d0d7de;border-radius:8px;overflow:hidden;}
.hd{background:#0d3b66;color:#fff;padding:16px 22px;}
.hd h1{margin:0;font-size:19px;font-weight:600;}
.hd .sub{font-size:12px;opacity:.85;margin-top:6px;}
.meta{padding:14px 22px;border-bottom:1px solid #eaeef2;font-size:13px;line-height:1.9;color:#424a53;}
.meta b{color:#1f2328;display:inline-block;min-width:76px;}
.cards{display:flex;gap:10px;padding:14px 22px;flex-wrap:wrap;border-bottom:1px solid #eaeef2;}
.card{flex:1;min-width:110px;border:1px solid #d0d7de;border-radius:6px;padding:10px 12px;text-align:center;background:#fbfcfd;}
.card .n{font-size:22px;font-weight:700;line-height:1.2;}
.card .l{font-size:11px;color:#656d76;margin-top:4px;}
.c-red .n{color:#cf222e}.c-org .n{color:#bc4c00}.c-blu .n{color:#0969da}.c-gry .n{color:#1f2328}
h2{font-size:14px;margin:20px 22px 8px;padding-left:9px;border-left:3px solid #0d3b66;color:#0d3b66;}
table{width:calc(100% - 44px);margin:0 22px 8px;border-collapse:collapse;font-size:12px;}
th{background:#eef2f6;color:#424a53;text-align:left;padding:7px 9px;border:1px solid #d0d7de;font-weight:600;}
td{padding:6px 9px;border:1px solid #d0d7de;vertical-align:top;word-break:break-all;}
tr:nth-child(even) td{background:#fafbfc;}
.bad td{background:#fff5f5;}
.tag{display:inline-block;padding:1px 6px;border-radius:9px;font-size:11px;line-height:1.6;}
.t-err{background:#ffebe9;color:#cf222e;}
.t-warn{background:#fff8c5;color:#9a6700;}
.t-ok{background:#dafbe1;color:#1a7f37;}
pre{margin:0 22px 16px;padding:10px;background:#f6f8fa;border:1px solid #d0d7de;border-radius:6px;font-size:11px;line-height:1.55;overflow-x:auto;white-space:pre-wrap;word-break:break-all;}
.note{margin:0 22px 22px;font-size:12px;color:#656d76;line-height:1.9;}
.ft{padding:12px 22px;background:#f6f8fa;border-top:1px solid #eaeef2;font-size:11px;color:#8b949e;}
</style></head><body><div class="wrap">
<div class="hd"><h1>PR 环境 K8s 应用错误日志采集</h1>
<div class="sub">任务 ${TASKNAME} · 生成于 ${ts}</div></div>
<div class="meta">
<b>命名空间</b>${ns}<br>
<b>日志时间窗</b>${since}<br>
<b>采集来源</b>${REMOTE_USER}@${REMOTE_HOST} (${REMOTE_SCRIPT})<br>
<b>附件</b>${zipdesc}<br>
<b>远端退出码</b>${RRC}（0=正常，1=有 Pod 采集失败）
</div>
<div class="cards">
<div class="card c-blu"><div class="n">${n_total}</div><div class="l">Pod 总数</div></div>
<div class="card c-org"><div class="n">${n_bad}</div><div class="l">异常/重启</div></div>
<div class="card c-red"><div class="n">${n_err}</div><div class="l">有 ERROR 的 Pod</div></div>
<div class="card c-gry"><div class="n">${n_lines}</div><div class="l">匹配行数</div></div>
<div class="card c-red"><div class="n">${n_db}</div><div class="l">数据库异常行</div></div>
<div class="card c-red"><div class="n">${n_fail}</div><div class="l">采集失败</div></div>
</div>
HTML

        # --- 一、异常 Pod ---
        echo '<h2>一、异常 Pod（非 Running / 有重启 / 采集失败）</h2>'
        if [ -s "$tsv" ] && awk -F'\t' 'NR>1 && ($2 !~ /^(Running|Completed|Succeeded)$/ || ($3 ~ /^[0-9]+$/ && $3+0>0) || $5=="FAIL")' "$tsv" | grep -q .; then
            echo '<table><tr><th>Pod</th><th>状态</th><th>重启</th><th>匹配行数</th><th>采集结果</th><th>备注</th></tr>'
            awk -F'\t' 'NR>1 && ($2 !~ /^(Running|Completed|Succeeded)$/ || ($3 ~ /^[0-9]+$/ && $3+0>0) || $5=="FAIL") {
                cls = " class=\"bad\""
                if ($5 == "FAIL")
                    tag = "<span class=\"tag t-err\">FAIL</span>"
                else if ($2 !~ /^(Running|Completed|Succeeded)$/)
                    tag = "<span class=\"tag t-warn\">" $2 "</span>"
                else
                    tag = "<span class=\"tag t-warn\">重启 " $3 " 次</span>"
                printf "<tr%s><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n", cls,$1,tag,$3,$4,$5,$6
            }' "$tsv"
            echo '</table>'
        else
            echo '<p class="note">无异常 Pod。</p>'
        fi

        # --- 二、全部 Pod 明细 ---
        echo '<h2>二、全部 Pod 采集明细（按匹配行数降序）</h2>'
        if [ -s "$tsv" ]; then
            echo '<table><tr><th>Pod</th><th>状态</th><th>重启</th><th>匹配行数</th><th>采集结果</th></tr>'
            awk -F'\t' 'NR>1 {
                n = ($4 ~ /^[0-9]+$/) ? $4+0 : -1
                if ($5=="FAIL") n = -2
                printf "%d\t%s\t%s\t%s\t%s\t%s\n", n,$1,$2,$3,$4,$5
            }' "$tsv" | sort -rn | awk -F'\t' '{
                tag = ($6=="FAIL") ? "<span class=\"tag t-err\">FAIL</span>" : (($5+0>0) ? "<span class=\"tag t-warn\">有 ERROR</span>" : "<span class=\"tag t-ok\">正常</span>")
                printf "<tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n", $2,$3,$4,$5,tag
            }'
            echo '</table>'
        else
            echo '<p class="note">未回传到 TSV，无法列出明细。</p>'
        fi

        # --- 三、数据库异常专项 ---
        echo '<h2>三、数据库异常专项扫描（SQL / GaussDB / 连接池）</h2>'
        if [ ! -s "$dbtsv" ]; then
            echo '<p class="note">未回传数据库扫描结果（远端采集脚本可能是旧版，不含 dbscan 功能）。</p>'
        elif [ "$n_db" -eq 0 ]; then
            echo '<p class="note" style="border-left-color:#1a7f37;background:#f0fbf3;border-color:#bfe6cb">'
            echo "<b>未发现数据库异常。</b>${n_total} 个 Pod 中，SQLException / SQLSyntaxErrorException / "
            echo "GS-xxxxx 错误码 / ORA-xxxxx 错误码 / 连接池耗尽 / 死锁 / 事务回滚 命中均为 0 行。<br>"
            echo "MyBatis DML 执行记录：<b>Updates: 1 = ${n_upd_ok}</b> 条（成功），"
            echo "<b>Updates: 0 = ${n_upd_zero}</b> 条（影响零行）。数据库层健康。</p>"
        else
            echo "<p class=\"note\" style=\"border-left-color:#cf222e;background:#fff5f5;border-color:#f5c2c0\">"
            echo "命中 <b style=\"color:#cf222e\">${n_db}</b> 行数据库异常特征，涉及 <b>${n_dbpod}</b> 个 Pod。"
            echo "DML 执行：Updates: 1 = ${n_upd_ok} 条，Updates: 0 = ${n_upd_zero} 条。</p>"
            echo '<table><tr><th>Pod</th><th>DB 异常行</th><th>DML 成功</th><th>影响 0 行</th></tr>'
            awk -F'\t' 'NR>1 && $2 ~ /^[0-9]+$/ && $2+0 > 0 { printf "%d\t%s\t%s\t%s\t%s\n", $2+0,$1,$2,$3,$4 }' "$dbtsv" \
                | sort -rn \
                | awk -F'\t' '{ printf "<tr><td class=\"mono\">%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n", $2,$3,$4,$5 }'
            echo '</table>'
            if [ -s "$dbdet" ]; then
                echo '<h3 style="font-size:13px;margin:16px 0 6px;color:#5b6673">明细样本（前 20 行）</h3>'
                echo '<div style="padding:10px;background:#f6f8fa;border:1px solid #d0d7de;border-radius:6px;font-family:ui-monospace,Consolas,monospace;font-size:11px;line-height:1.6;white-space:pre-wrap;word-break:break-all;max-height:360px;overflow:auto">'
                head -20 "$dbdet" | html_escape
                echo '</div>'
            fi
        fi

        # --- 四、Top 高频错误 ---
        echo '<h2>四、高频错误行 Top 10（已剥离时间戳与状态行）</h2>'
        local topf="${LOG_DIR}/.top_err.$$"
        if [ -s "$logf" ]; then
            grep -i 'error' "$logf" 2>/dev/null \
                | grep -vE '^(#|【当前Pod】|\[采集状态\]|-{5,}|={5,}|过滤规则|-----|\(无 ERROR)' \
                | sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9:.,+-]+[[:space:]]*//' \
                | cut -c1-120 \
                | sort | uniq -c | sort -rn | head -10 > "$topf"
        fi
        if [ -s "$topf" ]; then
            echo '<table><tr><th style="width:60px">次数</th><th>错误摘要</th></tr>'
            # 只转义摘要字段，不能对整行做 html_escape，否则 <tr> 也被转义、表格塌成文本
            awk '{
                c=$1; $1=""; sub(/^ /,"")
                s=$0
                gsub(/&/,"\\&amp;",s); gsub(/</,"\\&lt;",s); gsub(/>/,"\\&gt;",s)
                printf "<tr><td>%s</td><td>%s</td></tr>\n", c, s
            }' "$topf"
            echo '</table>'
        else
            echo '<p class="note">无 ERROR 行可统计。</p>'
        fi
        rm -f "$topf" 2>/dev/null

        cat <<HTML
<h2>五、口径说明</h2>
<div class="note">
1. 过滤规则：匹配 <code>ERROR</code>（大小写无关），保留前后 5 行上下文，排除 <code>wrapError</code> / <code>ErrorReportValve</code> / <code>ERROR-level</code> / <code>HeapDumpOnOutOfMemoryError</code>。<br>
2. 「匹配行数」是<strong>含上下文</strong>的过滤后行数，不等于 ERROR 条数。<br>
3. 重启次数取自 <code>kubectl get po</code> 的 RESTARTS 列，包含历史累计。<br>
4. 完整原始日志与机读明细在附件内：<code>k8s_${ns}_errResult.log</code> / <code>.tsv</code>。<br>
5. 采集失败（FAIL）表示 <code>kubectl logs</code> 取不到日志，通常是容器未启动完、已退出或权限问题，<strong>不代表没有错误</strong>。<br>
6. <b>数据库异常扫描</b>基于<strong>原始日志</strong>（不是 ERROR 过滤结果），单次遍历统计 SQLException / GaussDB <code>GS-xxxxx</code> / Oracle <code>ORA-xxxxx</code> / 连接池 / 死锁 / 事务回滚，并统计 MyBatis 的 <code>Updates: 1</code>（成功）与 <code>Updates: 0</code>（影响零行）。<br>
7. 扫描刻意<strong>排除</strong> <code>GaussConnectionImpl</code> / <code>HikariProxyConnection</code> / <code>JDBC Connection ... will not be managed</code> 这类正常日志——它们每条 SQL 都会打印，误判会把成功的 INSERT 全部算成异常。
</div>
<div class="ft">本邮件由 pr-k8s01:/home/bservice/scripts/generatePRk8sLog.sh 自动生成 · 任务目录 ${LOCAL_DIR}</div>
</div></body></html>
HTML
    } > "$EMAIL_CONTENT"
}

if [ "$REPORT_OK" = "1" ]; then
    ok "正文采用完整分析报告"
else
    gen_body "$LOCAL_TSV" "$LOCAL_LOG" "$LOCAL_DBSCAN_TSV" "$LOCAL_DBSCAN"
    ok "邮件正文已生成（摘要版）：$(hsize "$(wc -c < "$EMAIL_CONTENT" | tr -d ' ')")"
fi

# 结论落盘
{
    echo "taskname=${TASKNAME}"
    echo "namespace=${NAMESPACE}"
    echo "since=${SINCE:-full}"
    echo "remote=${REMOTE_USER}@${REMOTE_HOST}"
    echo "ssh_mode=${SSH_MODE}"
    echo "remote_rc=${RRC}"
    echo "remote_cost_s=${t_cost}"
    echo "zip=${EMAIL_ATTACHMENT:-none}"
    echo "zip_size=${EMAIL_ATTACHMENT:+$(wc -c < "$EMAIL_ATTACHMENT" 2>/dev/null | tr -d ' ')}"
    echo "log_size=$(wc -c < "$LOCAL_LOG" 2>/dev/null | tr -d ' ' || echo 0)"
} > "$SUMMARY" 2>/dev/null

# ---------------------------------------------------------------------------
# 10. 发信
# ---------------------------------------------------------------------------
MAIL_RC=0
if [ "$DO_MAIL" = "1" ]; then
    hr
    info "发送邮件 → ${RECP_TO}"
    attempt=0
    while : ; do
        attempt=$((attempt+1))
        info "发信尝试 ${attempt}/$((MAIL_RETRY_MAX+1))"
        bash "${BIN_PATH}/smtp_send_mail.sh"
        MAIL_RC=$?
        if [ $MAIL_RC -eq 0 ]; then
            ok "邮件已发送"
            break
        fi
        err "发信失败 rc=${MAIL_RC}"
        # 仅对连接/传输类失败重试；rc=1 参数错误重试也不会成功
        case "$MAIL_RC" in
            2|3|4) ;;
            *) warn "rc=${MAIL_RC} 属参数/环境类错误，不重试"; break ;;
        esac
        if [ "$attempt" -gt "$MAIL_RETRY_MAX" ]; then
            err "已达最大重试次数（$MAIL_RETRY_MAX），放弃"
            break
        fi
        warn "等待 ${MAIL_RETRY_INTERVAL}s 后重试 ..."
        sleep "$MAIL_RETRY_INTERVAL"
    done
else
    info "已指定 -m，跳过发信"
fi

# ---------------------------------------------------------------------------
# 11. 清理历史任务目录
# ---------------------------------------------------------------------------
if [ "$KEEP_DAYS" -gt 0 ] 2>/dev/null; then
    pruned=0
    while IFS= read -r d; do
        [ -z "$d" ] && continue
        [ "${d%/}" = "${LOCAL_DIR%/}" ] && continue
        rm -rf "$d" && pruned=$((pruned+1))
    done < <(find "$EMAIL_BASE" -maxdepth 1 -mindepth 1 -type d \
                 -name "$PRUNE_PATTERN" -mtime +"$((KEEP_DAYS-1))" 2>/dev/null)
    [ "$pruned" -gt 0 ] && info "已清理 ${pruned} 个超过 ${KEEP_DAYS} 天的历史任务目录"
fi

# ---------------------------------------------------------------------------
# 12. 收尾
# ---------------------------------------------------------------------------
hr
info "==================== 完成 ===================="
info "任务目录 : ${LOCAL_DIR}"
info "附件     : ${EMAIL_ATTACHMENT:-无}"
info "退出码   : remote=${RRC} mail=${MAIL_RC}"

if [ $RRC -ne 0 ]; then
    err "远端采集存在失败项（rc=${RRC}），请检查邮件与 remote_run.log"
    exit 1
fi
if [ $ZRC -ne 0 ]; then
    err "回传或校验失败"
    exit 3
fi
if [ "$DO_MAIL" = "1" ] && [ "$MAIL_RC" -ne 0 ]; then
    err "邮件发送失败"
    exit 4
fi
ok "全部成功"
exit 0

#!/bin/bash
# =============================================================================
#  check_ldap_status.sh — LDAP 服务可用性巡检（独立脚本，不涉及磁盘）
#
#  执行环境 : 10.11.139.85（pr-k8s01），用户 bservice
#  依赖     : ${BIN_PATH}/func_check_ldaps.sh   （LDAPS 三层检测：TCP / TLS / Bind）
#             ${BIN_PATH}/smtp_send_mail.sh     （纯 bash SMTP 发信）
#             ${BIN_PATH}/config.env            （共享配置：收件人、SMTP；收件人缺失则报错退出）
#             bash 4+ / awk / sed / date / ssh / zip（缺失回退 tar.gz）
#
#  用法
#    ./check_ldap_status.sh                    # 检测 + 生成报告 + 发邮件
#    ./check_ldap_status.sh -m                 # 只检测并生成报告，不发信
#    ./check_ldap_status.sh --mail-on-alarm    # 仅在存在不可用地址或采集失败时发信
#    ./check_ldap_status.sh -n                 # 试运行：只打印将执行的命令
#    ./check_ldap_status.sh -k 3               # 历史任务目录保留天数（默认 3，config.env KEEP_DAYS 可调）
#    ./check_ldap_status.sh --no-prune         # 不清理历史目录
#    ./check_ldap_status.sh --keep-old         # 不清空同名任务目录
#    ./check_ldap_status.sh -h                 # 帮助
#
#  配置（环境变量或 config.env 覆盖）
#    LDAP_NODES                 CRM 数据库节点，默认 "pr-db-smc-a pr-db-smc-b"，依次尝试
#    LDAP_SSH_USER / LDAP_SSH_PORT  免密登录用户与端口，默认 omm / 22
#    LDAP_DB_LOGIN              zsql 登录串，默认 "/ as SYSDBA"
#    LDAP_CHECK_TIMEOUT         单地址 TCP/TLS 超时，默认 3s
#    LDAP_BIND_TIMEOUT          单地址 Bind 超时，默认 2s
#    LDAP_MASK_SECRET=1         ldap.env 中口令类配置脱敏（文件随附件外发，建议保持 1）
#    LDAP_RECP_TO / LDAP_EMAIL_TITLE   收件人与标题，不设则复用 config.env 的 RECP_LIST
#
#  流程
#    ① ssh 免密登录数据库节点 → zsql 查 INGP_AUTH.SYS_SETTING 的 ldap.* → 落地 ldap.env
#    ② 取 ldap.url 与 ldap.backupUrls，逐地址 func_check_ldaps.sh --insecure 探测
#    ③ 生成 ldap_check.html（地址明细 + 配置摘要）
#    ④ 打包附件 + 发信
#
#  产出（${EMAIL_BASE}/${TASKNAME} 下）
#    ldap_check.html              邮件正文
#    ldap.env                     采集到的 ldap.* 配置（口令已脱敏）
#    log/${TASKNAME}.log          编排日志
#    log/ldap_query_raw.log       zsql 原始输出（仅在解析失败时产生）
#    ${TASKNAME}.zip              附件
#
#  判定口径
#    ldap.url 与 ldap.backupUrls 逐个探测，任一地址不可用即计为故障；
#    ldap.enabled=false（业务侧未启用 LDAP）时仅记录，不判定为故障。
#
#  退出码 : 0 全部可用 | 1 存在不可用地址 | 2 配置采集失败 | 3 邮件发送失败
# =============================================================================

# 自举：保证跑在「真正的 bash」里（dash / SUSE 的 sh POSIX 模式都会吃掉部分语法）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# ---------------------------------------------------------------------------
# 0. 环境变量（全部可用外部环境变量覆盖）
# ---------------------------------------------------------------------------
### 辅助脚本目录（func_check_ldaps.sh / smtp_send_mail.sh 所在）
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"

### 共享配置：收件人清单、SMTP 参数等，与磁盘巡检脚本共用同一份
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
elif [ -e "$CONFIG_ENV" ]; then
    echo "警告：配置文件不可读（权限？），改用脚本内置默认值：$CONFIG_ENV" >&2
fi

### 任务目录
export EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"
export TASKNAME="${TASKNAME:-LDAPCheck_$(date +%Y%m%d%H%M%S)}"
export LOCAL_DIR="${LOCAL_DIR:-${EMAIL_BASE}/${TASKNAME}}"
export LOG_DIR="${LOCAL_DIR}/log"
export RUN_LOG="${LOG_DIR}/${TASKNAME}.log"
export EMAIL_CONTENT="${LOCAL_DIR}/ldap_check.html"
export EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"
export LDAP_ENV_FILE="${LDAP_ENV_FILE:-${LOCAL_DIR}/ldap.env}"

### LDAP 采集与检测参数
export LDAP_NODES="${LDAP_NODES:-pr-db-smc-a pr-db-smc-b}"
export LDAP_SSH_USER="${LDAP_SSH_USER:-omm}"
export LDAP_SSH_PORT="${LDAP_SSH_PORT:-22}"
export LDAP_DB_LOGIN="${LDAP_DB_LOGIN:-/ as SYSDBA}"
export LDAP_CHECK_TIMEOUT="${LDAP_CHECK_TIMEOUT:-3}"
export LDAP_BIND_TIMEOUT="${LDAP_BIND_TIMEOUT:-2}"
export LDAP_MASK_SECRET="${LDAP_MASK_SECRET:-1}"

### 邮件环境变量（与磁盘巡检日报同一套 SMTP）
export EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
export EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
export EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"
export EMAIL_TITLE="${LDAP_EMAIL_TITLE:-A7 ZAIN CRM LDAP Service Check $(date '+%Y-%m-%d')}"
export EMAIL_LOGPATH="${EMAIL_LOGPATH:-${EMAIL_BASE}/log}"

### 收件人清单：唯一定义处是 config.env 的 RECP_LIST，脚本内不再保留副本。
### 未加载到配置时直接报错，避免"改了 config.env 却仍在发旧地址"这种不一致。
if [ -z "${RECP_LIST+x}" ]; then
    echo "错误：未从 ${CONFIG_ENV} 读取到 RECP_LIST（收件人清单只在 config.env 中定义）。" >&2
    echo "      请确认配置文件存在且可读，或显式 export RECP_TO=\"a@x.com;b@y.com\"。" >&2
    exit 2
fi
RECP_TO_DEFAULT="$(IFS=';'; printf '%s' "${RECP_LIST[*]:-}")"
if [ -z "$RECP_TO_DEFAULT" ] && [ -z "${LDAP_RECP_TO:-}" ] && [ -z "${RECP_TO:-}" ]; then
    echo "错误：收件人为空，请在 ${CONFIG_ENV} 的 RECP_LIST 中至少配置一人。" >&2
    exit 2
fi
export RECP_TO="${LDAP_RECP_TO:-${RECP_TO:-${RECP_TO_DEFAULT}}}"
if [ -z "$RECP_TO" ]; then
    echo "错误：收件人为空，请检查 ${CONFIG_ENV} 的 RECP_LIST，或显式 export RECP_TO" >&2
    exit 2
fi
RECP_CNT=$(( $(printf '%s' "$RECP_TO" | tr -cd ';' | wc -c) + 1 ))
export RECP_CNT

### 运行开关
DO_MAIL=1; DRY_RUN=0; PRUNE_OLD=1; CLEAN_DIR=1
MAIL_ON_ALARM=0
KEEP_DAYS="${KEEP_DAYS:-3}"
LOCK_FILE="/tmp/.check_ldap_status.lock"

# ---------------------------------------------------------------------------
# 1. 基础函数
# ---------------------------------------------------------------------------
MKLOG=0
log() {
    local lvl="$1"; shift
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] [${lvl}] $*"
    printf '%s\n' "$line"
    [ "$MKLOG" = "1" ] && printf '%s\n' "$line" >> "$RUN_LOG" 2>/dev/null
    return 0
}
info() { log INFO "$@"; }
ok()   { log OK   "$@"; }
warn() { log WARN "$@"; }
err()  { log FAIL "$@"; }
die()  { err "$*"; echo ""; echo "中止：$*" >&2; exit 2; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

usage() {
    awk 'NR>1 {
        if ($0 ~ /^# ={10,}/) next
        if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next }
        exit
    }' "$0"
    exit 0
}

hsize() {
    local n="${1:-0}" t
    if   [ "$n" -lt 1024 ];    then printf '%s B' "$n"
    elif [ "$n" -lt 1048576 ]; then printf '%s KB' "$(( (n + 512) / 1024 ))"
    else
        t=$(( (n * 10 + 524288) / 1048576 ))
        printf '%s.%s MB' "$((t / 10))" "$((t % 10))"
    fi
}

h_esc() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

### ldaps://10.11.228.201:636 → "10.11.228.201 636"
ldap_url_hostport() {
    local u="$1" hp
    u="${u#ldaps://}"; u="${u#ldap://}"
    hp="${u%%/*}"
    case "$hp" in
        *:*) printf '%s %s' "${hp%:*}" "${hp##*:}" ;;
        *)   printf '%s 636' "$hp" ;;
    esac
}

find_helper() {
    local name="$1" d self_dir
    self_dir="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
    for d in "$BIN_PATH" "$(dirname "$0")" "$self_dir" /home/bservice/scripts; do
        [ -n "$d" ] && [ -f "${d}/${name}" ] && { printf '%s' "${d}/${name}"; return 0; }
    done
    return 1
}

# ---------------------------------------------------------------------------
# 2. 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -m|--no-mail)     DO_MAIL=0; shift ;;
        -n|--dry-run)     DRY_RUN=1; shift ;;
        --mail-on-alarm)  MAIL_ON_ALARM=1; shift ;;
        -k|--keep-days)
            [ $# -ge 2 ] || die "$1 需要保留天数"
            case "$2" in ''|*[!0-9]*) die "保留天数必须是整数：$2" ;; esac
            KEEP_DAYS="$2"; shift 2 ;;
        --no-prune)       PRUNE_OLD=0; shift ;;
        --keep-old)       CLEAN_DIR=0; shift ;;
        -h|--help)        usage ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

# ---------------------------------------------------------------------------
# 3. 单实例锁
# ---------------------------------------------------------------------------
if command -v flock >/dev/null 2>&1 && [ "$DRY_RUN" = "0" ]; then
    exec 9>"$LOCK_FILE" || die "无法创建锁文件：$LOCK_FILE"
    flock -n 9 || die "已有另一个 check_ldap_status.sh 在实例运行（锁：$LOCK_FILE）"
fi

# ---------------------------------------------------------------------------
# 4. 目录准备
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "0" ]; then
    if [ -d "$LOCAL_DIR" ] && [ "$CLEAN_DIR" = "1" ]; then
        find "$LOCAL_DIR" -mindepth 1 -delete 2>/dev/null \
            || warn "同名任务目录清空未完全成功，检查属主：$LOCAL_DIR"
    fi
    mkdir -p "$LOCAL_DIR" "$LOG_DIR" "$EMAIL_LOGPATH" 2>/dev/null \
        || die "目录创建失败：$LOCAL_DIR / $LOG_DIR / $EMAIL_LOGPATH"
    [ -w "$LOCAL_DIR" ] && [ -w "$LOG_DIR" ] || die "目录不可写（检查属主）：$LOCAL_DIR"
    : > "$RUN_LOG" 2>/dev/null || die "日志文件不可写：$RUN_LOG"
    MKLOG=1

    info "=========================================================="
    info " A7 ZAIN CRM LDAP 服务可用性巡检"
    info " 执行主机   : $(hostname) ($(whoami))"
    info " 任务名     : ${TASKNAME}"
    info " 输出目录   : ${LOCAL_DIR}"
    info " 数据库节点 : ${LDAP_NODES}（${LDAP_SSH_USER} 免密登录）"
    info " 检测脚本   : ${BIN_PATH}/func_check_ldaps.sh"
    info " 配置文件   : ${CONFIG_ENV}$( [ "$CONFIG_ENV_LOADED" = "1" ] && echo "（已加载）" || echo "（未找到，使用脚本内置默认值）" )"
    info " 收件人     : ${RECP_CNT} 个"
    info "=========================================================="
fi

# ---------------------------------------------------------------------------
# 5. 前置检查
# ---------------------------------------------------------------------------
LDAP_CHECK_SH="$(find_helper func_check_ldaps.sh)"
SMTP_SH="$(find_helper smtp_send_mail.sh)"

if [ "$DRY_RUN" = "1" ]; then
    hr
    info "DRY-RUN 将要执行："
    info "  1) LDAP 检测：ssh ${LDAP_SSH_USER}@<候选节点：[${LDAP_NODES}]> → zsql '${LDAP_DB_LOGIN}' 查 ldap.* → ldap.env"
    info "  2) 逐地址探测：${LDAP_CHECK_SH:-<未找到 func_check_ldaps.sh>} --insecure"
    info "  3) 生成报告 -> ${EMAIL_CONTENT}"
    info "  4) 打包 -> ${EMAIL_ATTACHMENT}"
    info "  5) $([ "$DO_MAIL" = "1" ] && echo "发信：bash ${SMTP_SH##*/}（${RECP_CNT} 个收件人）" || echo "跳过发信（-m）")"
    exit 0
fi

info "--- 前置检查 ---"
[ -n "$LDAP_CHECK_SH" ] || die "找不到 func_check_ldaps.sh
       已查找：${BIN_PATH} / $(dirname "$0") / /home/bservice/scripts
       请把它放到 ${BIN_PATH} 并 chmod 755，或用 BIN_PATH=/path 指定。"
[ -r "$LDAP_CHECK_SH" ] || die "检测脚本不可读：$LDAP_CHECK_SH"
ok "检测脚本：$LDAP_CHECK_SH"

command -v ssh >/dev/null 2>&1 || die "本机未安装 ssh 客户端"

if [ "$DO_MAIL" = "1" ]; then
    [ -n "$SMTP_SH" ] || die "找不到发信脚本 smtp_send_mail.sh（已查找：${BIN_PATH} / $(dirname "$0")）"
    ok "发信脚本：$SMTP_SH"
fi

ARCHIVER="zip"
if ! command -v zip >/dev/null 2>&1; then
    ARCHIVER="tar"; warn "未找到 zip，改用 tar.gz 打包"
    EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.tar.gz"
    export EMAIL_ATTACHMENT
fi
hr

# ---------------------------------------------------------------------------
# 6. 采集 LDAP 配置（ssh + zsql）
# ---------------------------------------------------------------------------
LDAP_TOTAL=0; LDAP_OK_N=0; LDAP_FAIL_N=0
LDAP_BAD=0; LDAP_COLLECTED=0; LDAP_COLLECT_ERR=""
LDAP_SRC_NODE=""; LDAP_ENABLED=""; LDAP_REPORT=""

T_ALL0=$(date +%s)

info "--- 采集 LDAP 配置 ---"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

LDAP_NODE=""; REMOTE_ZSQL=""; LDAP_SSH_HINT=""
for nd in $LDAP_NODES; do
    ssh_err="$(ssh "${SSH_OPTS[@]}" -p "$LDAP_SSH_PORT" "${LDAP_SSH_USER}@${nd}" true 2>&1 >/dev/null)"
    ssh_rc=$?
    if [ "$ssh_rc" -eq 0 ]; then
        rz="$(ssh "${SSH_OPTS[@]}" -p "$LDAP_SSH_PORT" "${LDAP_SSH_USER}@${nd}" \
              "bash -lc 'command -v zsql'" 2>/dev/null | tr -d '\r' | tail -1)"
        if [ -n "$rz" ]; then
            LDAP_NODE="$nd"; REMOTE_ZSQL="$rz"
            ok "数据库节点：${nd}（zsql: ${rz}）"
            break
        fi
        LDAP_SSH_HINT="${nd} 可登录但 shell 内未找到 zsql（检查 omm 的 ~/.bashrc 是否 export GSDB_HOME）"
        warn "$LDAP_SSH_HINT"
    else
        case "$ssh_err" in
            *"Host key verification"*)      LDAP_SSH_HINT="known_hosts 未收录该主机" ;;
            *"Permission denied"*)          LDAP_SSH_HINT="公钥认证失败（免密未配置）" ;;
            *"Connection timed out"*|*"Connection refused"*) LDAP_SSH_HINT="端口 ${LDAP_SSH_PORT} 不可达" ;;
            *"No route to host"*)           LDAP_SSH_HINT="路由不可达" ;;
            *"Could not resolve"*|*"Name or service not known"*) LDAP_SSH_HINT="主机名无法解析" ;;
            "")                             LDAP_SSH_HINT="ssh 返回非零且无输出（rc=${ssh_rc}）" ;;
            *)                              LDAP_SSH_HINT="$(printf '%s' "$ssh_err" | tr '\n' ' ' | cut -c1-120)" ;;
        esac
        warn "${nd} 免密登录失败：${LDAP_SSH_HINT}"
        case "$LDAP_SSH_HINT" in
            *known_hosts*) info "      修复：ssh-keyscan -H ${nd} >> ~/.ssh/known_hosts" ;;
            *公钥*)        info "      修复：ssh-copy-id -i ~/.ssh/id_rsa.pub ${LDAP_SSH_USER}@${nd}" ;;
            *zsql*)        info "      修复：确认 ${LDAP_SSH_USER} 登录 shell 的 PATH，或用 LDAP_SSH_USER 换账号" ;;
        esac
    fi
done

if [ -z "$LDAP_NODE" ]; then
    LDAP_COLLECT_ERR="${LDAP_NODES} 均不可用：${LDAP_SSH_HINT:-未知原因}"
    warn "LDAP 配置采集失败：${LDAP_COLLECT_ERR}"
else
    LDAP_SRC_NODE="$LDAP_NODE"
    # ldap.backupUrls 等多值配置在库中以「地址, + 换行」形式存储，值内含 CR/LF，
    # 必须在 SQL 侧压平，否则行式解析只能拿到第一个地址。
    LDAP_SQL="SELECT t.SETTING_CODE || '|' ||
       REPLACE(REPLACE(COALESCE(t.SETTING_VAL, ''), CHR(13), ''), CHR(10), '')
  FROM INGP_AUTH.SYS_SETTING t
 WHERE t.SETTING_CODE LIKE 'ldap.%'
 ORDER BY t.SETTING_CODE ASC;"
    LDAP_SQL_PLAIN="SELECT t.SETTING_CODE || '|' || COALESCE(t.SETTING_VAL, '')
  FROM INGP_AUTH.SYS_SETTING t
 WHERE t.SETTING_CODE LIKE 'ldap.%'
 ORDER BY t.SETTING_CODE ASC;"

    ldap_query() {
        printf '%s\n' "$1" \
            | ssh "${SSH_OPTS[@]}" -p "$LDAP_SSH_PORT" "${LDAP_SSH_USER}@${LDAP_NODE}" \
                  "${REMOTE_ZSQL} '${LDAP_DB_LOGIN}'" 2>&1 | tr -d '\r'
    }

    info "    查询 INGP_AUTH.SYS_SETTING（ldap.%）..."
    LDAP_RAW="$(ldap_query "$LDAP_SQL")"
    if printf '%s' "$LDAP_RAW" | grep -qE 'GS-[0-9]{5}'; then
        warn "压平换行的查询失败（实例可能不支持 CHR/REPLACE），回退基础查询并启用续行合并"
        LDAP_RAW="$(ldap_query "$LDAP_SQL_PLAIN")"
    fi

    printf '%s\n' "$LDAP_RAW" | awk -v mask="${LDAP_MASK_SECRET:-1}" '
        # zsql 的表头/统计行，不能并入上一条记录
        # 注意：awk 不支持 /re/i 标志，大小写无关一律用 tolower()
        function noise(s,   t) {
            t = tolower(s)
            return (s ~ /^[[:space:]]*$/) \
                || (s ~ /^\(?[0-9]+ rows?/) \
                || (t ~ /^total (query )?time/) \
                || (t ~ /^time:/) \
                || (s ~ /^[-+ |]+$/) \
                || (s ~ /^\?column\?/) \
                || (s ~ /^SETTING_CODE/)
        }
        function emit(k, v) {
            # ldap.env 随附件邮件外发，凭据类配置默认脱敏（LDAP_MASK_SECRET=0 可关闭）
            if (mask == "1" && tolower(k) ~ /password|passwd|secret|token/) {
                v = (length(v) > 3 ? substr(v, 1, 3) "******" : "******") "（已脱敏）"
            }
            print k "=" v
        }
        {
            line = $0
            if (match(line, /^ldap\.[A-Za-z0-9_.]+\|/)) {
                if (curk != "") emit(curk, curv)
                curk = substr(line, 1, RLENGTH - 1)
                curv = substr(line, RLENGTH + 1)
            } else if (curk != "" && !noise(line)) {
                sub(/^[[:space:]]+/, "", line)
                curv = curv line
            }
        }
        END { if (curk != "") emit(curk, curv) }
    ' > "$LDAP_ENV_FILE" 2>/dev/null

    if printf '%s' "$LDAP_RAW" | grep -qE 'GS-[0-9]{5}'; then
        LDAP_COLLECT_ERR="zsql 返回错误：$(printf '%s' "$LDAP_RAW" | grep -oE 'GS-[0-9]{5}[^ ]*' | head -1)"
        warn "LDAP 配置采集失败：${LDAP_COLLECT_ERR}"
        printf '%s\n' "$LDAP_RAW" > "${LOG_DIR}/ldap_query_raw.log" 2>/dev/null || true
    elif [ ! -s "$LDAP_ENV_FILE" ]; then
        LDAP_COLLECT_ERR="SYS_SETTING 中未查到 ldap.* 有效记录"
        warn "LDAP 配置采集失败：${LDAP_COLLECT_ERR}"
        printf '%s\n' "$LDAP_RAW" > "${LOG_DIR}/ldap_query_raw.log" 2>/dev/null || true
    else
        LDAP_COLLECTED=1
        ok "ldap.env 已生成：$(grep -c . "$LDAP_ENV_FILE") 项（来源 ${LDAP_SRC_NODE}）→ ${LDAP_ENV_FILE##*/}"
    fi
fi

# ---------------------------------------------------------------------------
# 7. 逐地址检测
# ---------------------------------------------------------------------------
if [ "$LDAP_COLLECTED" = "1" ]; then
    info "--- LDAP 地址探测 ---"
    LDAP_ENABLED="$(sed -n 's/^ldap\.enabled=//p'  "$LDAP_ENV_FILE" | head -1)"
    URL_MAIN="$(sed -n 's/^ldap\.url=//p'          "$LDAP_ENV_FILE" | head -1)"
    URL_BK="$(sed -n 's/^ldap\.backupUrls=//p'     "$LDAP_ENV_FILE" | head -1)"
    ALL_URLS="${URL_MAIN}${URL_BK:+,${URL_BK}}"
    URL_LIST="$(printf '%s' "$ALL_URLS" | tr ',' '\n' | tr -d ' \t' | grep -v '^$' | awk '!s[$0]++')"

    if [ -z "$URL_LIST" ]; then
        LDAP_COLLECT_ERR="ldap.url 与 ldap.backupUrls 均为空"
        warn "LDAP 配置采集失败：${LDAP_COLLECT_ERR}"
        LDAP_COLLECTED=0
    else
        info "    待检测地址：$(printf '%s' "$URL_LIST" | tr '\n' ' ')"
        while IFS= read -r u; do
            [ -z "$u" ] && continue
            hp="$(ldap_url_hostport "$u")"
            lh="${hp%% *}"; lp="${hp##* }"
            t0=$(date +%s)
            BIND_TIMEOUT="$LDAP_BIND_TIMEOUT" bash "$LDAP_CHECK_SH" \
                -H "$lh" -p "$lp" --insecure --timeout "$LDAP_CHECK_TIMEOUT" >/dev/null 2>&1
            lrc=$?
            t1=$(date +%s)
            case "$lrc" in
                0) st="可用";   lc="#1a7f37"; dt="TCP + TLS + Bind 全通"
                   LDAP_OK_N=$((LDAP_OK_N + 1)) ;;
                1) st="不可用"; lc="#c62828"; dt="TCP 端口不可达（网络 / 防火墙）"
                   LDAP_FAIL_N=$((LDAP_FAIL_N + 1)); LDAP_BAD=1 ;;
                2) st="异常";   lc="#c62828"; dt="TLS 握手或证书链异常"
                   LDAP_FAIL_N=$((LDAP_FAIL_N + 1)); LDAP_BAD=1 ;;
                3) st="异常";   lc="#c62828"; dt="LDAP Bind 未通过（认证 / 协议层）"
                   LDAP_FAIL_N=$((LDAP_FAIL_N + 1)); LDAP_BAD=1 ;;
                *) st="未知";   lc="#b26a00"; dt="检测返回码 ${lrc}"
                   LDAP_FAIL_N=$((LDAP_FAIL_N + 1)); LDAP_BAD=1 ;;
            esac
            LDAP_TOTAL=$((LDAP_TOTAL + 1))
            LDAP_REPORT="${LDAP_REPORT}${u}"$'\t'"${st}"$'\t'"${dt}"$'\t'"$((t1 - t0))s"$'\t'"${lc}"$'\n'
        done <<< "$URL_LIST"

        info "    检测结果：可用 ${LDAP_OK_N} / 共 ${LDAP_TOTAL}"

        if [ "${LDAP_ENABLED:-}" = "false" ] && [ "$LDAP_FAIL_N" -gt 0 ]; then
            warn "ldap.enabled=false：业务侧未启用 LDAP，本次 ${LDAP_FAIL_N} 个地址故障不计入判定"
            LDAP_BAD=0
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 8. 生成报告（HTML）
# ---------------------------------------------------------------------------
### 地址明细行
LDAP_ROWS=""
if [ -n "$LDAP_REPORT" ]; then
    while IFS=$'\t' read -r lurl lst ldt lms lcolor; do
        [ -z "$lurl" ] && continue
        LDAP_ROWS="${LDAP_ROWS}<tr>
      <td style=\"padding:9px 10px;border-bottom:1px solid #e6e6e6;color:#222;font-family:Consolas,Menlo,monospace;font-size:12px;word-break:break-all\">$(h_esc "$lurl")</td>
      <td style=\"padding:9px 10px;border-bottom:1px solid #e6e6e6;white-space:nowrap\"><b style=\"color:${lcolor}\">$(h_esc "$lst")</b></td>
      <td style=\"padding:9px 10px;border-bottom:1px solid #e6e6e6;color:#555\">$(h_esc "$ldt")</td>
      <td style=\"padding:9px 10px;border-bottom:1px solid #e6e6e6;text-align:right;color:#8a949e;white-space:nowrap\">$(h_esc "$lms")</td>
    </tr>
"
    done <<< "$LDAP_REPORT"
else
    LDAP_ROWS="<tr><td colspan=\"4\" style=\"padding:14px 10px;color:#b26a00;text-align:center\">未获取到可检测的 LDAP 地址：$(h_esc "${LDAP_COLLECT_ERR:-未知原因}")</td></tr>
"
fi

### LDAP 配置摘要行（关键项，口令已脱敏）
CFG_ROWS=""
if [ -s "$LDAP_ENV_FILE" ]; then
    while IFS='=' read -r ck cv; do
        [ -z "$ck" ] && continue
        case "$ck" in
            ldap.url|ldap.backupUrls|ldap.enabled|ldap.bindDn|ldap.userSearchDn|ldap.ignoreCert|ldap.ignoreHostname|ldap.loginNameAttr|ldap.realNameAttr|ldap.ssoSync)
                CFG_ROWS="${CFG_ROWS}<tr>
      <td style=\"padding:7px 10px;border-bottom:1px solid #eef0f2;color:#12395c;font-family:Consolas,Menlo,monospace;font-size:12px;white-space:nowrap\">$(h_esc "$ck")</td>
      <td style=\"padding:7px 10px;border-bottom:1px solid #eef0f2;color:#444;font-family:Consolas,Menlo,monospace;font-size:12px;word-break:break-all\">$(h_esc "$cv")</td>
    </tr>
" ;;
        esac
    done < "$LDAP_ENV_FILE"
fi
[ -z "$CFG_ROWS" ] && CFG_ROWS="<tr><td colspan=\"2\" style=\"padding:12px 10px;color:#9aa0a6;text-align:center\">配置未采集</td></tr>
"

### 横幅
if [ "$LDAP_COLLECTED" != "1" ]; then
    BANNER_BG="#fdf6e3"; BANNER_TX="#8a6d3b"
    BANNER="配置采集失败：${LDAP_COLLECT_ERR:-未知原因}"
elif [ "${LDAP_BAD:-0}" = "1" ]; then
    BANNER_BG="#fdf0f0"; BANNER_TX="#a12020"
    BANNER="需要关注：${LDAP_FAIL_N} 个 LDAP 地址不可用（可用 ${LDAP_OK_N}/${LDAP_TOTAL}）"
else
    BANNER_BG="#eef8f1"; BANNER_TX="#1a7f37"
    BANNER="LDAP 服务正常：全部 ${LDAP_TOTAL} 个地址可用"
fi

DUR_S=$(( $(date +%s) - T_ALL0 ))

cat > "$EMAIL_CONTENT" <<EOF
<!DOCTYPE html>
<html><head><meta charset="UTF-8"><title>${TASKNAME}</title></head>
<body style="margin:0;padding:0;background:#f4f5f7;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f5f7;padding:24px 0;">
<tr><td align="center">
<table role="presentation" width="860" cellpadding="0" cellspacing="0" style="background:#ffffff;border:1px solid #e3e5e8;border-radius:6px;font-family:'Microsoft YaHei',Arial,sans-serif;font-size:13px;color:#333;">

  <tr><td style="background:#12395c;padding:18px 24px;border-radius:6px 6px 0 0;">
    <div style="color:#ffffff;font-size:18px;font-weight:bold;">A7 ZAIN CRM &nbsp;|&nbsp; LDAP Service Availability</div>
    <div style="color:#bcd0e4;font-size:12px;margin-top:6px;">$(date '+%Y-%m-%d %H:%M') &nbsp;·&nbsp; 检测 ${LDAP_TOTAL} 个地址 &nbsp;·&nbsp; 耗时 ${DUR_S}s</div>
  </td></tr>

  <tr><td style="padding:18px 24px 6px 24px;">
    <div style="background:${BANNER_BG};color:${BANNER_TX};padding:10px 14px;border-radius:4px;font-weight:bold;">${BANNER}</div>
  </td></tr>

  <tr><td style="padding:12px 24px 0 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:separate;border-spacing:8px 0;font-size:12px;">
      <tr>
        <td width="25%" style="background:#f7f9fc;border:1px solid #e6ebf2;border-radius:5px;padding:12px 10px;text-align:center;">
          <div style="color:#12395c;font-size:22px;font-weight:bold;">${LDAP_TOTAL}</div><div style="color:#8a949e;margin-top:4px;">检测地址</div></td>
        <td width="25%" style="background:#f6fbf7;border:1px solid #e2f0e6;border-radius:5px;padding:12px 10px;text-align:center;">
          <div style="color:#1a7f37;font-size:22px;font-weight:bold;">${LDAP_OK_N}</div><div style="color:#8a949e;margin-top:4px;">可用</div></td>
        <td width="25%" style="background:#fdf6f6;border:1px solid #f5e2e2;border-radius:5px;padding:12px 10px;text-align:center;">
          <div style="color:#c62828;font-size:22px;font-weight:bold;">${LDAP_FAIL_N}</div><div style="color:#8a949e;margin-top:4px;">不可用</div></td>
        <td width="25%" style="background:#fdf8ef;border:1px solid #f4e8d3;border-radius:5px;padding:12px 10px;text-align:center;">
          <div style="color:#b26a00;font-size:22px;font-weight:bold;">${DUR_S}s</div><div style="color:#8a949e;margin-top:4px;">检测耗时</div></td>
      </tr>
    </table>
  </td></tr>

  <tr><td style="padding:14px 24px 0 24px;">
    <div style="font-weight:bold;color:#12395c;font-size:13px;margin-bottom:8px;">一、地址检测明细</div>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12.5px;">
      <tr style="background:#f0f3f7;">
        <th align="left" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">LDAP 地址</th>
        <th align="left" width="80" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">状态</th>
        <th align="left" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">说明</th>
        <th align="right" width="62" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">耗时</th>
      </tr>
${LDAP_ROWS}    </table>
  </td></tr>

  <tr><td style="padding:18px 24px 0 24px;">
    <div style="font-weight:bold;color:#12395c;font-size:13px;margin-bottom:8px;">二、LDAP 配置摘要</div>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12.5px;">
      <tr style="background:#f0f3f7;">
        <th align="left" width="200" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">配置项</th>
        <th align="left" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">值</th>
      </tr>
${CFG_ROWS}    </table>
    <div style="font-size:11.5px;color:#9aa0a6;padding-top:6px;">来源：${LDAP_SRC_NODE:-—} · INGP_AUTH.SYS_SETTING；口令类配置已脱敏，完整内容见附件 ldap.env。</div>
  </td></tr>

  <tr><td style="padding:16px 24px 4px 24px;font-size:12px;color:#666;line-height:1.9;">
    <div>· 检测方式：func_check_ldaps.sh --insecure 匿名 Bind，逐地址覆盖 TCP / TLS / Bind 三层。</div>
    <div>· ldap.url 为主地址，ldap.backupUrls 为备用地址，任一不可用即计为故障。</div>
    <div>· 若 ldap.enabled=false（业务侧未启用 LDAP），地址故障仅记录不判定为异常。</div>
  </td></tr>

  <tr><td style="padding:14px 24px 22px 24px;">
    <div style="border-top:1px solid #eceef1;padding-top:12px;font-size:11.5px;color:#9aa0a6;">
      本邮件由 check_ldap_status.sh 自动生成并发送，请勿直接回复。<br>
      Inspur &nbsp;|&nbsp; A7 ZAIN CRM Delivery Team &nbsp;|&nbsp; 任务 ${TASKNAME}
    </div>
  </td></tr>

</table>
</td></tr>
</table>
</body></html>
EOF

if [ -s "$EMAIL_CONTENT" ]; then
    ok "报告已生成：${EMAIL_CONTENT}（$(hsize "$(stat -c%s "$EMAIL_CONTENT" 2>/dev/null || echo 0)")）"
else
    die "报告生成失败：${EMAIL_CONTENT}"
fi

# ---------------------------------------------------------------------------
# 9. 按需免打扰：--mail-on-alarm 且无故障时跳过打包与发信
# ---------------------------------------------------------------------------
if [ "$MAIL_ON_ALARM" = "1" ] && [ "$DO_MAIL" = "1" ] \
   && [ "$LDAP_BAD" = "0" ] && [ "$LDAP_COLLECTED" = "1" ]; then
    warn "全部 ${LDAP_TOTAL} 个地址可用：按 --mail-on-alarm 跳过打包与发信（报告已落盘：${LOCAL_DIR}）"
    DO_MAIL=0
    HAS_ATTACH=0
    SKIP_MAIL_NOTE=1
fi

# ---------------------------------------------------------------------------
# 10. 打包附件
# ---------------------------------------------------------------------------
if [ "${SKIP_MAIL_NOTE:-0}" = "1" ]; then
    HAS_ATTACH=0
    unset EMAIL_ATTACHMENT
else
HAS_ATTACH=1
TMP_PKG="$(mktemp "/tmp/${TASKNAME}.XXXXXX")" || die "无法创建临时文件"
rm -f "$TMP_PKG"
if [ "$ARCHIVER" = "zip" ]; then
    ( cd "$LOCAL_DIR" || exit 90
      zip -r -q "$TMP_PKG" . -x "$(basename "$EMAIL_ATTACHMENT")" )
    PKG_RC=$?
else
    tar -czf "$TMP_PKG" -C "$LOCAL_DIR" --exclude="$(basename "$EMAIL_ATTACHMENT")" . 2>/dev/null
    PKG_RC=$?
fi
if [ "$PKG_RC" -ne 0 ] || [ ! -s "$TMP_PKG" ]; then
    rm -f "$TMP_PKG"; HAS_ATTACH=0
    warn "打包失败（rc=${PKG_RC}），本次仅发送正文"
    unset EMAIL_ATTACHMENT
else
    mv -f "$TMP_PKG" "$EMAIL_ATTACHMENT" || die "附件移动失败：$EMAIL_ATTACHMENT"
    chmod 644 "$EMAIL_ATTACHMENT" 2>/dev/null || true
    ok "附件：${EMAIL_ATTACHMENT}（$(hsize "$(stat -c%s "$EMAIL_ATTACHMENT" 2>/dev/null || echo 0)")）"
fi
unset TMP_PKG PKG_RC
fi

# ---------------------------------------------------------------------------
# 11. 发送邮件
# ---------------------------------------------------------------------------
MAIL_RC=0
if [ "${SKIP_MAIL_NOTE:-0}" = "1" ]; then
    info "按 --mail-on-alarm 跳过发信（本轮地址全部可用）"
elif [ "$DO_MAIL" != "1" ]; then
    warn "已指定 -m，跳过发信"
    [ "$HAS_ATTACH" = "0" ] && unset EMAIL_ATTACHMENT
elif [ "$HAS_ATTACH" = "0" ]; then
    unset EMAIL_ATTACHMENT
fi

if [ "$DO_MAIL" = "1" ]; then
    info "--- 发送邮件 ---"
    SMTP_OUT="$(
        cd "$(dirname "$SMTP_SH")" || exit 90
        bash "./$(basename "$SMTP_SH")" 2>&1
    )"
    MAIL_RC=$?
    printf '\n===== SMTP %s =====\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$SMTP_OUT" >> "$RUN_LOG"
    printf '%s\n' "$SMTP_OUT" | grep -aE '收件人|附件|投递成功|投递失败|全部 .* 被拒|结果:' | sed 's/^/    /' || true
    if [ "$MAIL_RC" -eq 0 ]; then
        ok "邮件发送成功（${RECP_CNT} 个收件人）"
    else
        err "邮件发送失败，rc=${MAIL_RC}（完整输出见 ${RUN_LOG} 的 SMTP 段）"
    fi
    unset SMTP_OUT
fi

# ---------------------------------------------------------------------------
# 12. 清理历史任务目录
# ---------------------------------------------------------------------------
if [ "$PRUNE_OLD" = "1" ]; then
    info "--- 清理 ${KEEP_DAYS} 天前的历史任务目录 ---"
    OLD_DIRS="$(find "$EMAIL_BASE" -mindepth 1 -maxdepth 1 -type d -name 'LDAPCheck_*' \
                    -mtime +"$KEEP_DAYS" 2>/dev/null | sort)"
    if [ -z "$OLD_DIRS" ]; then
        info "    无超过 ${KEEP_DAYS} 天的目录，无需清理"
    else
        printf '%s\n' "$OLD_DIRS" | while IFS= read -r d; do
            case "$d" in
                "${EMAIL_BASE%/}"/LDAPCheck_*)
                    if [ "$(readlink -f "$d" 2>/dev/null)" = "$(readlink -f "$LOCAL_DIR" 2>/dev/null)" ]; then
                        warn "    跳过当前任务目录：$d"; continue
                    fi
                    D_SZ="$(du -sh "$d" 2>/dev/null | awk '{print $1}')"
                    if rm -rf -- "$d"; then info "    已删除：$d（${D_SZ:-?}）"
                    else warn "    删除失败（权限？）：$d"; fi
                    ;;
                *) warn "    跳过非预期路径：$d" ;;
            esac
        done
    fi
fi

# ---------------------------------------------------------------------------
# 13. 汇总
# ---------------------------------------------------------------------------
T_ALL1=$(date +%s)
hr
info "=============== 任务结束 ==============="
if [ "$LDAP_COLLECTED" = "1" ]; then
    info " 检测结果 : 可用 ${LDAP_OK_N} / 共 ${LDAP_TOTAL}$([ "${LDAP_BAD:-0}" = "1" ] && echo "（存在故障地址）" || echo "")"
    info " 配置来源 : ${LDAP_SRC_NODE}（ldap.enabled=${LDAP_ENABLED:-未知}）"
else
    info " 检测结果 : 未采集（${LDAP_COLLECT_ERR:-未知原因}）"
fi
info " 报告目录 : ${LOCAL_DIR}"
if [ "${SKIP_MAIL_NOTE:-0}" = "1" ]; then
    ATTACH_STATE="未生成（本轮未发信）"
elif [ "$HAS_ATTACH" = "1" ]; then
    ATTACH_STATE="$(basename "$EMAIL_ATTACHMENT")"
else
    ATTACH_STATE="未生成（见上方告警）"
fi
if [ "${SKIP_MAIL_NOTE:-0}" = "1" ]; then
    MAIL_STATE="未发送（无故障，--mail-on-alarm）"
elif [ "$DO_MAIL" != "1" ]; then
    MAIL_STATE="未发送（-m）"
elif [ "$MAIL_RC" -eq 0 ]; then
    MAIL_STATE="已发送 -> ${RECP_CNT} 个收件人"
else
    MAIL_STATE="发送失败，rc=${MAIL_RC}（见日志 SMTP 段）"
fi
info " 附件     : ${ATTACH_STATE}"
info " 邮件     : ${MAIL_STATE}"
info " 总耗时   : $((T_ALL1 - T_ALL0)) 秒"
info " 日志     : ${RUN_LOG}"
info "========================================"

[ "$MAIL_RC" -ne 0 ] && exit 3
[ "$LDAP_COLLECTED" != "1" ] && exit 2
[ "${LDAP_BAD:-0}" = "1" ] && exit 1
exit 0

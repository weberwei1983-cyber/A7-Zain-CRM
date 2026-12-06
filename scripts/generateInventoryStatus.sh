#!/bin/bash
# =============================================================================
#  generateInventoryStatus.sh — Client Inventory 接口可用性巡检（状态机 + HTML 告警）
#
#  执行环境 : 10.11.139.85（pr-k8s01），用户 bservice，默认执行目录 /home/bservice/scripts
#  依赖     : ${BIN_PATH}/smtp_send_mail.sh   （纯 bash SMTP 发信）
#             ${BIN_PATH}/config.env          （共享配置：收件人、SMTP；收件人缺失则报错退出）
#             bash 4+ / awk / ssh / grep / sed / date(GNU) / flock(可选)
#
#  用法
#    ./generateInventoryStatus.sh                 # 巡检 + 按需发告警/恢复邮件
#    ./generateInventoryStatus.sh -m              # 只巡检、生成 HTML，不发信
#    ./generateInventoryStatus.sh -n              # 试运行：只打印将执行的命令
#    ./generateInventoryStatus.sh -f a.csv        # 用本地 CSV 跑判定（跳过数据库导出，便于验证规则）
#    ./generateInventoryStatus.sh --always-mail   # 无论正常与否都发一封状态邮件
#    ./generateInventoryStatus.sh --repeat-hours 3  # 告警持续时每 3 小时重复提醒（0=每轮都发，默认 6）
#    ./generateInventoryStatus.sh --reset-state   # 清空告警状态（下一轮重新判定首告警）
#    ./generateInventoryStatus.sh --no-attach     # 告警邮件不带 CSV 附件
#    ./generateInventoryStatus.sh -k 7            # 产物保留 7 天（任务目录 + 数据文件，默认 3，config.env 可调）
#    ./generateInventoryStatus.sh --csv-keep 30   # 只改数据文件保留天数（任务目录仍按 -k）
#    ./generateInventoryStatus.sh --no-prune      # 本次不清理任何历史产物
#    ./generateInventoryStatus.sh -h              # 帮助
#
#  产物清理（每轮巡检末尾自动执行，参照 generateWSRReport.sh）
#    ① 任务目录 ${EMAIL_BASE}/InventoryCheck_*        按 -k N 天
#    ② 本机数据文件 ${INV_DATA_PATH}/db-data-...csv    按 -k N 天（--csv-keep 可单独覆盖）
#    ③ 节点数据文件 节点:${INV_DATA_PATH}/db-data-…csv 按 -k N 天 —— 每轮都会写一份，
#       不清理会在数据库节点 /tmp 里无限堆积
#    保护：当前任务目录与本轮刚生成的 CSV 永不删除；--no-prune 三者全跳过
#
#  ---------------------------------------------------------------------------
#  数据链路（对应需求 1~3）
#    ① 变量：INV_DATA_FILE=db-data-IM_RMW-INVENTORY_LOGS-<yyyyMMddhh24miss>.csv
#            INV_DATA_PATH=/tmp
#            REMOTE_INV_DATA_FILE_PATH=${INV_DATA_PATH}/${INV_DATA_FILE}   （数据库节点上）
#            LOCAL_INV_DATA_FILE_PATH=${INV_DATA_PATH}/${INV_DATA_FILE}    （本机 85 上）
#    ② 本机 bservice 免密 ssh 到 pr-db-plt-b（探活失败自动切 pr-db-plt-a）的 omm 用户
#       探活 = 能登录 + 有 zsql + 真跑通一次 SELECT（只看 command -v 会把"实例挂了"误判成可用）
#    ③ 取数方式与 check_ldap_status.sh 完全一致——SQL 走 stdin 直送 zsql，不落远端临时文件：
#         printf SQL | ssh omm@node "/opt/.../zsql '/ as SYSDBA'"
#       刻意不套 bash -lc：登录 shell 里的 GSDB_DATA 可能指向旧实例，会报 GS-00332 uds_emerg
#    ④ 查询：IM_RMW.INVENTORY_LOGS WHERE wsdl='stockPkg' AND CREATE_TIME>=sysdate-6/24
#             ORDER BY CREATE_TIME DESC LIMIT 30，库侧直接拼成 CSV 行
#    ⑤ 结果落本机 → ${LOCAL_INV_DATA_FILE_PATH}；再回写一份到节点 ${REMOTE_INV_DATA_FILE_PATH}
#
#  ---------------------------------------------------------------------------
#  判定口径（对应需求 4、5）
#    · 数据按 CREATE_TIME 倒序（第 1 行最新）
#    · ERR  行：RSP_PARAM 同时含 "Internal Server Error" 且 "status":500
#    · OK   行：RSP_PARAM 含 "result":"True"（即 {"result":"True","errorDesc":"","data":{...}} 形态）
#    · OTHER 行：业务类失败（如 the sim is sold / ORA-01403），不计入接口故障
#
#    取「最新的 ERR 行」，再看它之后（时间更新、即文件中排在它上面）有没有 OK 行：
#      没有 → ERROR      Client Inventory System Can not be accessed.  → 发告警
#      有   → RECOVERED  接口已恢复                                   → 若此前告警过，发解除通知
#      窗口内无 ERR 行 → OK
#
#    状态机（状态文件 ${STATE_DIR}/inventory_api.state，跨轮持久化）
#      OK/未告警    + ERROR     → 发【ALARM】    ，落状态 ALARM
#      ALARM        + ERROR     → 不重复轰炸；距上次通知 ≥ REPEAT_HOURS 才再发一次提醒
#      ALARM        + OK/RECOVERED → 发【RECOVERED】，落状态 OK
#      OK           + OK        → 静默（--always-mail 时才发状态邮件）
#      任一轮采集失败（连不上库/导出空）→ 只发【WARN】采集失败，**不改判定状态**
#      → 避免"采集故障"被误判成"接口异常"，也避免真告警被采集抖动冲掉
#
#  退出码 : 0 正常 | 1 接口异常（已告警） | 2 采集/解析失败 | 3 邮件发送失败 | 4 参数错误
# =============================================================================

# 自举：保证跑在「真正的 bash」里（dash / SUSE 的 sh POSIX 模式都会吃掉部分语法）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# ---------------------------------------------------------------------------
# 1. 变量定义
# ---------------------------------------------------------------------------
### 定义脚本目录（任务目录 TASKDIR 建在这里）
export SCRIPT_PATH="${SCRIPT_PATH:-/home/bservice/scripts}"
### 辅助脚本目录：smtp_send_mail.sh 实际所在位置（可与 SCRIPT_PATH 不同）
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"

### 共享配置文件：收件人清单、SMTP 参数（与 generateWSRReport.sh 共用同一份）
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
        echo "警告：配置文件加载失败，除收件人外改用脚本内置默认值（收件人缺失将报错退出）：$CONFIG_ENV" >&2
    fi
elif [ -e "$CONFIG_ENV" ]; then
    echo "警告：配置文件不可读（权限？），改用脚本内置默认值：$CONFIG_ENV" >&2
fi

# --- 需求 1：数据文件与路径 ---------------------------------------------------
### 文件名时间戳：yyyyMMddhh24miss
INV_TS_STAMP="${INV_TS_STAMP:-$(date '+%Y%m%d%H%M%S')}"
export INV_DATA_PATH="${INV_DATA_PATH:-/tmp}"
export INV_DATA_FILE="${INV_DATA_FILE:-db-data-IM_RMW-INVENTORY_LOGS-${INV_TS_STAMP}.csv}"
export REMOTE_INV_DATA_FILE_PATH="${REMOTE_INV_DATA_FILE_PATH:-${INV_DATA_PATH}/${INV_DATA_FILE}}"
export LOCAL_INV_DATA_FILE_PATH="${LOCAL_INV_DATA_FILE_PATH:-${INV_DATA_PATH}/${INV_DATA_FILE}}"

# --- 数据库侧 ----------------------------------------------------------------
### 数据库节点（按顺序尝试，第一个能 ssh 且找得到 zsql 的胜出）
# plt 库优先主节点 b：a(10.11.139.117) 为备机，本地 sysdba 应急连接被拒（GS-00332）
INV_DB_NODES="${INV_DB_NODES:-pr-db-plt-b pr-db-plt-a}"
### 免密登录账号与端口（bservice → omm）
export INV_SSH_USER="${INV_SSH_USER:-omm}"
export INV_SSH_PORT="${INV_SSH_PORT:-22}"
### 单次 ssh 命令执行超时（秒，含 zsql 查询耗时；TCP 连接超时另有 ConnectTimeout=8）
export INV_SSH_TIMEOUT="${INV_SSH_TIMEOUT:-60}"
### zsql 登录串
export INV_DB_LOGIN="${INV_DB_LOGIN:-/ as SYSDBA}"
### zsql 额外参数（默认空）。本地 UDS 连不上、只允许 TCP 登录时用，例如：
###   export INV_ZSQL_ARGS="-H 10.11.139.118 -p 5432"
### 也支持改用别的登录串：export INV_DB_LOGIN="..." 
export INV_ZSQL_ARGS="${INV_ZSQL_ARGS:-}"

### 巡检对象
export INV_SCHEMA="${INV_SCHEMA:-IM_RMW}"
export INV_TABLE="${INV_TABLE:-${INV_SCHEMA}.INVENTORY_LOGS}"
export INV_WSDL="${INV_WSDL:-stockPkg}"
### 时间窗口（小时，库里写作 sysdate-N/24）与取样行数
export INV_WINDOW_HOURS="${INV_WINDOW_HOURS:-6}"
export INV_LIMIT="${INV_LIMIT:-30}"
### 节点探活 SQL：只用来确认"能不能连"，结果不参与判定
### 若该实例不支持 DUAL，可改 export INV_PROBE_SQL="SELECT 1"
export INV_PROBE_SQL="${INV_PROBE_SQL:-SELECT 1 FROM DUAL;}"
### 输出控制语法：sqlplus=用 SET（默认，zsql 的提示符是 SQL>，属 SQL*Plus 兼容）
###               plain  =不发 SET（仅当该 zsql 连 SET 都不认时应急，解析会更脆弱）
export INV_SQL_STYLE="${INV_SQL_STYLE:-sqlplus}"
### 调试级别：1=只打摘要（默认） 2=额外打印 zsql 原始输出片段
export INV_DEBUG="${INV_DEBUG:-1}"

# --- 告警策略 ----------------------------------------------------------------
### 告警持续时重复提醒的间隔小时数（0 = 每轮都发）
export ALARM_REPEAT_HOURS="${ALARM_REPEAT_HOURS:-6}"
### 采集失败邮件的重复提醒间隔（小时）
export COLLECT_REPEAT_HOURS="${COLLECT_REPEAT_HOURS:-3}"

# --- 邮件 --------------------------------------------------------------------
export EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
export EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
export EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"

### 收件人清单：唯一定义处是 config.env 的 RECP_LIST，脚本内不再保留副本。
### 优先链：INV_RECP_TO > RECP_TO > config.env 的 RECP_LIST
### 未加载到配置时直接报错，避免"改了 config.env 却仍在发旧地址"这种不一致。
if [ -z "${RECP_LIST+x}" ]; then
    echo "错误：未从 ${CONFIG_ENV} 读取到 RECP_LIST（收件人清单只在 config.env 中定义）。" >&2
    echo "      请确认配置文件存在且可读，或显式 export RECP_TO=\"a@x.com;b@y.com\"。" >&2
    exit 4
fi
RECP_TO_DEFAULT="$(IFS=';'; printf '%s' "${RECP_LIST[*]:-}")"
export RECP_TO="${INV_RECP_TO:-${RECP_TO:-${RECP_TO_DEFAULT}}}"
if [ -z "$RECP_TO" ]; then
    echo "错误：收件人为空，请检查 ${CONFIG_ENV} 的 RECP_LIST，或显式 export RECP_TO" >&2
    exit 4
fi
RECP_CNT=$(( $(printf '%s' "$RECP_TO" | tr -cd ';' | wc -c) + 1 ))
export RECP_CNT

# --- 任务目录 / 状态 ---------------------------------------------------------
export EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"
export TASKNAME="${TASKNAME:-InventoryCheck_${INV_TS_STAMP}}"
export LOCAL_DIR="${LOCAL_DIR:-${EMAIL_BASE}/${TASKNAME}}"
export LOG_DIR="${LOCAL_DIR}/log"
export RUN_LOG="${LOG_DIR}/${TASKNAME}.log"
export STATE_DIR="${STATE_DIR:-${EMAIL_BASE}/.state}"
export STATE_FILE="${STATE_DIR}/inventory_api.state"
export LOCK_FILE="${STATE_DIR}/.generateInventoryStatus.lock"
### 保留天数：-k N 同时作用于「任务目录」与「数据文件（CSV）」
### 数据文件另可用 --csv-keep N / INV_CSV_KEEP_DAYS 单独指定
export KEEP_DAYS="${KEEP_DAYS:-3}"
export CSV_KEEP_DAYS="${CSV_KEEP_DAYS:-${INV_CSV_KEEP_DAYS:-${KEEP_DAYS}}}"
### 数据文件名模式（本机与节点一致）
export CSV_PATTERN="${CSV_PATTERN:-db-data-IM_RMW-INVENTORY_LOGS-*.csv}"

# ---------------------------------------------------------------------------
# 2. 参数解析
# ---------------------------------------------------------------------------
DRY_RUN=0
DO_MAIL=1
DO_ATTACH=1
ALWAYS_MAIL=0
RESET_STATE=0
PRUNE_OLD=1
CSV_KEEP_SET=0      # 是否显式给了 --csv-keep（决定 -k 是否连带改数据文件天数）
INPUT_CSV=""
MKLOG=0

usage() {
    # 打印头部注释（shebang 之后到第二条 ==== 分隔线之前），改文档不用再同步行号
    awk 'NR==1 {next} /^# ={20,}/ {c++; if (c==2) exit} {print}' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run)     DRY_RUN=1 ;;
        -m|--no-mail)     DO_MAIL=0 ;;
        -f|--file)        INPUT_CSV="${2:-}"; [ -n "$INPUT_CSV" ] || { echo "错误：-f 需要 CSV 路径" >&2; exit 4; }; shift ;;
        --always-mail)    ALWAYS_MAIL=1 ;;
        --no-attach)      DO_ATTACH=0 ;;
        --reset-state)    RESET_STATE=1 ;;
        --repeat-hours)   ALARM_REPEAT_HOURS="${2:-}"; shift ;;
        --no-prune)       PRUNE_OLD=0 ;;
        -k|--keep)        KEEP_DAYS="${2:-${KEEP_DAYS}}"; shift ;;
        --csv-keep)       CSV_KEEP_DAYS="${2:-}"; CSV_KEEP_SET=1; shift ;;
        -h|--help)        usage ;;
        *) echo "错误：未知参数 $1（-h 查看帮助）" >&2; exit 4 ;;
    esac
    shift
done

case "$ALARM_REPEAT_HOURS" in
    ''|*[!0-9]*) echo "错误：--repeat-hours 需为非负整数" >&2; exit 4 ;;
esac
case "$KEEP_DAYS" in
    ''|*[!0-9]*) echo "错误：-k 需为非负整数" >&2; exit 4 ;;
esac
case "$CSV_KEEP_DAYS" in
    ''|*[!0-9]*) echo "错误：--csv-keep 需为非负整数" >&2; exit 4 ;;
esac
### 没显式给 --csv-keep 时，数据文件跟随 -k（与参数先后顺序无关）
[ "$CSV_KEEP_SET" = "0" ] && CSV_KEEP_DAYS="$KEEP_DAYS"
export CSV_KEEP_DAYS

# ---------------------------------------------------------------------------
# 3. 日志
# ---------------------------------------------------------------------------
log() {
    local lvl="$1"; shift
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [${lvl}] $*"
    printf '%s\n' "$line"
    [ "$MKLOG" = "1" ] && [ -n "${RUN_LOG:-}" ] && printf '%s\n' "$line" >> "$RUN_LOG" 2>/dev/null
    return 0
}
info() { log INFO "$@"; }
ok()   { log OK   "$@"; }
warn() { log WARN "$@"; }
err()  { log FAIL "$@"; }
die()  { err "$*"; echo ""; echo "中止：$*" >&2; exit 2; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

# HTML 转义（RSP_PARAM 里可能出现 < > & ）
html_esc() { printf '%s' "${1:-}" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# 秒 → 人类可读时长
dhms() {
    local s="${1:-0}"
    case "$s" in ''|*[!0-9]*) s=0 ;; esac
    printf '%dd %dh %dm' $(( s / 86400 )) $(( s % 86400 / 3600 )) $(( s % 3600 / 60 ))
}

# KB → 人类可读（清理统计用）
hsize_kb() {
    local kb="${1:-0}"
    case "$kb" in ''|*[!0-9]*) kb=0 ;; esac
    if   [ "$kb" -ge 1048576 ]; then awk -v k="$kb" 'BEGIN{printf "%.1f GB", k/1048576}'
    elif [ "$kb" -ge 1024 ];    then awk -v k="$kb" 'BEGIN{printf "%.1f MB", k/1024}'
    else                             printf '%d KB' "$kb"
    fi
}

# 库侧时间戳（YYYY-MM-DD HH:MM:SS[.fff]）→ 距今秒数
#   不用 awk 的 mktime：SUSE 上 /usr/bin/awk 可能是 mawk，没有该函数
age_of() {
    local t="${1:-}" e
    [ -z "$t" ] && { echo 0; return; }
    e="$(date -d "${t%%.*}" +%s 2>/dev/null)" || { echo 0; return; }
    case "$e" in ''|*[!0-9]*) echo 0; return ;; esac
    [ "$e" -gt "$NOW_EPOCH" ] && { echo 0; return; }
    echo $(( NOW_EPOCH - e ))
}

# ---------------------------------------------------------------------------
# 4. 前置检查
# ---------------------------------------------------------------------------
command -v ssh >/dev/null 2>&1 || die "本机未安装 ssh 客户端"
command -v awk >/dev/null 2>&1 || die "本机未安装 awk"

SMTP_SH=""
for _p in "${BIN_PATH}/smtp_send_mail.sh" "${_SELF_DIR}/smtp_send_mail.sh" "/home/bservice/scripts/smtp_send_mail.sh"; do
    if [ -r "$_p" ]; then SMTP_SH="$_p"; break; fi
done
if [ "$DO_MAIL" = "1" ] && [ "$DRY_RUN" = "0" ] && [ -z "$SMTP_SH" ]; then
    die "找不到发信脚本 smtp_send_mail.sh（查过 ${BIN_PATH} 与脚本所在目录）；可用 -m 只巡检不发信"
fi

# ---------------------------------------------------------------------------
# 5. 单实例锁
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "0" ]; then
    mkdir -p "$STATE_DIR" 2>/dev/null || die "状态目录创建失败：$STATE_DIR"
    if command -v flock >/dev/null 2>&1; then
        exec 9>"$LOCK_FILE" || die "无法创建锁文件：$LOCK_FILE"
        flock -n 9 || die "已有另一个 generateInventoryStatus.sh 在实例运行（锁：$LOCK_FILE）"
    fi
fi

# ---------------------------------------------------------------------------
# 6. 目录准备
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "0" ]; then
    mkdir -p "$LOCAL_DIR" "$LOG_DIR" 2>/dev/null \
        || die "目录创建失败：$LOCAL_DIR / $LOG_DIR"
    [ -w "$LOG_DIR" ] || die "目录不可写（检查属主）：$LOG_DIR"
    : > "$RUN_LOG" 2>/dev/null || die "日志文件不可写：$RUN_LOG"
    MKLOG=1
fi

# ---------------------------------------------------------------------------
# 7. 读取告警状态（跨轮持久化）
# ---------------------------------------------------------------------------
ST_STATE="OK"; ST_SINCE=""; ST_SINCE_EPOCH=0; ST_LAST_NOTIFY=""; ST_LAST_NOTIFY_EPOCH=0
ST_CONSEC=0; ST_LAST_VERDICT=""; ST_LAST_COLLECT_NOTIFY_EPOCH=0; ST_LAST_NODE=""

if [ "$RESET_STATE" = "1" ]; then
    if [ "$DRY_RUN" = "0" ]; then
        rm -f "$STATE_FILE" 2>/dev/null
        info "已清空告警状态：$STATE_FILE"
    fi
elif [ -r "$STATE_FILE" ]; then
    while IFS= read -r kv; do
        case "$kv" in
            STATE=*)                    ST_STATE="${kv#*=}" ;;
            SINCE=*)                    ST_SINCE="${kv#*=}" ;;
            SINCE_EPOCH=*)              ST_SINCE_EPOCH="${kv#*=}" ;;
            LAST_NOTIFY=*)              ST_LAST_NOTIFY="${kv#*=}" ;;
            LAST_NOTIFY_EPOCH=*)        ST_LAST_NOTIFY_EPOCH="${kv#*=}" ;;
            CONSEC_ERROR=*)             ST_CONSEC="${kv#*=}" ;;
            LAST_VERDICT=*)             ST_LAST_VERDICT="${kv#*=}" ;;
            LAST_NODE=*)                ST_LAST_NODE="${kv#*=}" ;;
            LAST_COLLECT_NOTIFY_EPOCH=*) ST_LAST_COLLECT_NOTIFY_EPOCH="${kv#*=}" ;;
        esac
    done < "$STATE_FILE"
fi
ST_STATE="${ST_STATE:-OK}"
case "$ST_STATE" in OK|ALARM) ;; *) ST_STATE="OK" ;; esac
case "$ST_CONSEC" in ''|*[!0-9]*) ST_CONSEC=0 ;; esac
case "$ST_SINCE_EPOCH" in ''|*[!0-9]*) ST_SINCE_EPOCH=0 ;; esac
case "$ST_LAST_NOTIFY_EPOCH" in ''|*[!0-9]*) ST_LAST_NOTIFY_EPOCH=0 ;; esac
case "$ST_LAST_COLLECT_NOTIFY_EPOCH" in ''|*[!0-9]*) ST_LAST_COLLECT_NOTIFY_EPOCH=0 ;; esac

NOW_EPOCH="$(date +%s)"
RUN_HUMAN="$(date '+%Y-%m-%d %H:%M:%S %Z')"

hr
info "=========================================================="
info " Client Inventory 接口可用性巡检 / generateInventoryStatus.sh"
info "=========================================================="
info " 执行主机   : $(hostname) / $(hostname -I 2>/dev/null | awk '{print $1}')"
info " 执行用户   : $(id -un)"
info " 开始时间   : ${RUN_HUMAN}"
info " 巡检目标   : ${INV_TABLE}（wsdl='${INV_WSDL}'，近 ${INV_WINDOW_HOURS}h，最多 ${INV_LIMIT} 行）"
info " 数据文件   : 远端 ${REMOTE_INV_DATA_FILE_PATH}  →  本地 ${LOCAL_INV_DATA_FILE_PATH}"
info " 当前状态   : ${ST_STATE}$([ -n "$ST_SINCE" ] && echo "（自 ${ST_SINCE}）")${ST_CONSEC:+，连续异常 ${ST_CONSEC} 轮}"
info " 收件人     : ${RECP_CNT} 个$( [ "$CONFIG_ENV_LOADED" = "1" ] && echo "（配置 ${CONFIG_ENV}）" || echo "（未加载 config.env，用内置默认）" )"
hr

# ---------------------------------------------------------------------------
# 8. 取数：本地文件 / 远程导出
# ---------------------------------------------------------------------------
COLLECT_ERR=""
INV_NODE=""
REMOTE_ZSQL=""

# --- 8.1 指定本地 CSV：跳过导出，直接判定（用于规则验证）---------------------
if [ -n "$INPUT_CSV" ]; then
    [ -r "$INPUT_CSV" ] || die "指定的 CSV 不可读：$INPUT_CSV"
    LOCAL_INV_DATA_FILE_PATH="$INPUT_CSV"
    info "--- 使用本地 CSV（跳过数据库导出）---"
    ok "输入文件：${INPUT_CSV}（$(grep -c . "$INPUT_CSV" 2>/dev/null || echo 0) 行）"
    INV_NODE="(local-file)"
    export LOCAL_INV_DATA_FILE_PATH INV_NODE
fi

# --- 8.2 选节点 + 导出 ------------------------------------------------------
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
[ -n "${INV_SSH_KEY:-}" ] && SSH_OPTS+=(-i "$INV_SSH_KEY")

ssh_run() {
    local node="$1"; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$INV_SSH_TIMEOUT" ssh "${SSH_OPTS[@]}" -p "$INV_SSH_PORT" "${INV_SSH_USER}@${node}" "$@"
    else
        ssh "${SSH_OPTS[@]}" -p "$INV_SSH_PORT" "${INV_SSH_USER}@${node}" "$@"
    fi
}

# ---------------------------------------------------------------------------
# 统一的 zsql 调用 —— 与 check_ldap_status.sh 完全一致的做法
#   SQL 从 stdin 管道直送远端 zsql，远端命令就是 `${zsql路径} '登录串'`
#
#   两个刻意的选择（对比最初版本的"下发 SQL 文件 + 下发执行脚本 + bash -lc 执行"）：
#   ① 不落盘：少两次 ssh 往返，不依赖远端 /tmp 权限，也不会留下需要清理的中间文件
#   ② **不套 bash -lc**：登录 shell 会加载 ~/.bash_profile，一旦里面 export 了旧实例的
#      GSDB_DATA/GSDB_HOME，zsql 就会去连不存在的实例，报
#      GS-00332 ... uds_emerg.server, OS errno:111, Connection refused
#      直接命令方式沿用 sshd 给 omm 的环境，与手工执行 `zsql '/ as SYSDBA'` 一致
# ---------------------------------------------------------------------------
zsql_call() {
    # $1 = 节点   $2 = zsql 绝对路径   $3 = SQL 文本；输出 = zsql 的 stdout+stderr（已去 CR）
    printf '%s\n' "$3" \
        | ssh_run "$1" "$2${INV_ZSQL_ARGS:+ ${INV_ZSQL_ARGS}} '${INV_DB_LOGIN}'" 2>&1 | tr -d '\r'
}

# SQL：在库侧直接拼成 CSV 行（逗号/引号不会破坏列结构）
#   列顺序 = CREATE_TIME, ID, WSDL, RSP_PARAM（RSP_PARAM 放最后，值内的逗号不影响前 3 列定位）
#
#   ⚠️ 输出控制必须用 SQL*Plus 的 SET —— zsql 不是 psql
#      它的提示符是 `SQL>`、连接后打 `connected.`，属 SQL*Plus 兼容。
#      用 psql 的 `\pset` 会被当成非法 SQL 累积，最后报 GS-00601（11-18 现场）。
#   ⚠️ 整条 SELECT 压成一行：单行+分号才会立即执行，多行会在 `SQL> 2 3 4…` 里累积
# ---------------------------------------------------------------------------
build_sql() {
    local where_l="t.WSDL = '${INV_WSDL}'"
    [ "${INV_WSDL_CASE_INSENSITIVE:-1}" = "1" ] && where_l="LOWER(t.WSDL) = LOWER('${INV_WSDL}')"
    local sel
    sel="SELECT '\"' || TO_CHAR(t.CREATE_TIME, 'YYYY-MM-DD HH24:MI:SS') || '\",\"'"
    sel="${sel} || t.ID || '\",\"' || t.WSDL || '\",\"'"
    sel="${sel} || REPLACE(REPLACE(REPLACE(t.RSP_PARAM, '\"', '\"\"'), CHR(10), ' '), CHR(13), ' ')"
    sel="${sel} || '\"' FROM ${INV_TABLE} t WHERE ${where_l}"
    sel="${sel} AND t.CREATE_TIME >= SYSDATE - ${INV_WINDOW_HOURS}/24"
    sel="${sel} ORDER BY t.CREATE_TIME DESC LIMIT ${INV_LIMIT};"

    # INV_SQL_STYLE=plain 时不发 SET（仅供该 zsql 不认 SET 语法时应急，默认不用）
    if [ "${INV_SQL_STYLE:-sqlplus}" = "sqlplus" ]; then
        printf '%s\n' "SET HEADING OFF" "SET PAGESIZE 0" "SET LINESIZE 32767" "SET FEEDBACK OFF" "SET TRIMSPOOL ON"
    fi
    printf '%s\n' "$sel"
}

if [ -z "$INPUT_CSV" ] && [ "$DRY_RUN" = "1" ]; then
    info "--- DRY-RUN：以下为将执行的取数动作 ---"
    info "  1) ssh ${INV_SSH_USER}@<${INV_DB_NODES}> 试探 + command -v zsql + 实例探活（SELECT 1）"
    info "  2) 取数：printf SQL | ssh … \"${REMOTE_ZSQL:-zsql}${INV_ZSQL_ARGS:+ ${INV_ZSQL_ARGS}} '${INV_DB_LOGIN}'\""
    info "     数据直接落到 ${LOCAL_INV_DATA_FILE_PATH}，再回写节点 ${REMOTE_INV_DATA_FILE_PATH}"
    info "  3) awk 解析判定 + 按需生成 HTML + 发信（${RECP_CNT} 个收件人）"
    info "  SQL："
    build_sql | sed 's/^/      /'
    hr
    info "DRY-RUN 结束（未连库、未写文件、未发信）"
    exit 0
fi

if [ -z "$INPUT_CSV" ]; then
    info "--- 选取数据库节点 ---"

    # zsql 报错 → 运维能直接动手的结论
    #   GS-00332 = 本地 UDS 应急连接被拒（DN 没起 / env 的 GSDB_DATA 指向错实例 / 该节点不是主）
    conn_hint() {
        case "$1" in
            *uds_emerg*|*GS-00332*|*Failed\ to\ establish*|*errno:\ 111*|*Connection\ refused*)
                echo "本地 UDS 应急连接被拒：该节点 DN 未运行、或 GSDB_DATA 指向了非活动实例、或本节点不是主节点" ;;
            *GS-00023*|*not\ running*|*has\ not\ been\ started*|*instance\ is\ not*) echo "实例未启动" ;;
            *GS-00314*|*GS-00401*|*authentication*|*password*) echo "SYSDBA 本地登录被拒（认证/权限）" ;;
            *"cannot open shared object"*|*"error while loading shared libraries"*) echo "zsql 依赖库缺失（LD_LIBRARY_PATH 未设置）" ;;
            *"command not found"*) echo "zsql 不在 PATH" ;;
            "")                    echo "zsql 无任何输出即退出" ;;
            *)                     echo "$(printf '%s' "$1" | tr '\n' ' ' | cut -c1-140)" ;;
        esac
    }

    # 真建一次连接：只看 command -v 会把"实例挂了"误判成"节点可用"（11-18 现场即此坑）
    # 探活与正式取数走同一个 zsql_call，所以"探活通过"就等于"取数能通"
    # 判据只认连接类错误；SELECT 语句本身的报错（表不存在等）不算节点不可用
    zsql_probe() {
        local node="$1" zpath="$2" out
        out="$(zsql_call "$node" "$zpath" "$INV_PROBE_SQL")"
        PROBE_OUT="$out"
        case "$out" in
            *uds_emerg*|*GS-00332*|*"Failed to establish"*|*"errno: 111"*|*"Connection refused"*|\
            *GS-00023*|*GS-00314*|*GS-00401*|*"error while loading shared libraries"*|*"command not found"*)
                return 1 ;;
        esac
        [ -z "$(printf '%s' "$out" | tr -d '[:space:]')" ] && return 1
        return 0
    }

    # 上一轮成功的节点优先（省一次探测；节点切换后仍会重新验证）
    NODE_ORDER="$INV_DB_NODES"
    if [ -n "${ST_LAST_NODE:-}" ]; then
        for nd in $INV_DB_NODES; do
            [ "$nd" = "$ST_LAST_NODE" ] && NODE_ORDER="$nd $(printf '%s' "$INV_DB_NODES" | tr ' ' '\n' | grep -vx "$nd" | tr '\n' ' ')"
        done
    fi

    SSH_ERR_HINT=""; PROBE_ERR_HINT=""; PROBE_OUT=""
    for nd in $NODE_ORDER; do
        ssh_err="$(ssh_run "$nd" true 2>&1 >/dev/null)"
        ssh_rc=$?
        if [ "$ssh_rc" -ne 0 ]; then
            case "$ssh_err" in
                *"Host key verification"*)  SSH_ERR_HINT="known_hosts 未收录" ;;
                *"Permission denied"*)      SSH_ERR_HINT="公钥认证失败（免密未配）" ;;
                *"Connection timed out"*|*"Connection refused"*) SSH_ERR_HINT="端口 ${INV_SSH_PORT} 不可达" ;;
                *"Could not resolve"*)      SSH_ERR_HINT="主机名无法解析" ;;
                *)                          SSH_ERR_HINT="$(printf '%s' "$ssh_err" | tr '\n' ' ' | cut -c1-100)" ;;
            esac
            warn "${nd} 登录失败：${SSH_ERR_HINT}（rc=${ssh_rc}）"
            continue
        fi
        rz="$(ssh_run "$nd" "bash -lc 'command -v zsql'" 2>/dev/null | tr -d '\r' | tail -1)"
        if [ -z "$rz" ]; then
            warn "${nd} 可登录但 shell 内找不到 zsql（检查 ${INV_SSH_USER} 的 ~/.bashrc 是否 export GSDB_HOME）"
            SSH_ERR_HINT="可登录但无 zsql"
            continue
        fi
        # zsql 找到了，还要能真的连上实例
        if zsql_probe "$nd" "$rz"; then
            INV_NODE="$nd"; REMOTE_ZSQL="$rz"
            ok "数据库节点：${nd}（zsql: ${rz}，实例连通）"
            break
        fi
        PROBE_ERR_HINT="$(conn_hint "$PROBE_OUT")"
        PROBE_GS="$(printf '%s' "$PROBE_OUT" | grep -aoE 'GS-[0-9]{5}' | head -1)"
        warn "${nd} 连不上实例：${PROBE_ERR_HINT}${PROBE_GS:+（${PROBE_GS}）}"
        [ "${INV_DEBUG:-1}" -ge 2 ] 2>/dev/null && printf '%s\n' "$PROBE_OUT" | head -4 | sed 's/^/      | /'
    done

    if [ -z "$INV_NODE" ]; then
        if [ -n "$PROBE_ERR_HINT" ]; then
            COLLECT_ERR="zsql 无法连接实例（${PROBE_ERR_HINT}）：${INV_DB_NODES}"
            warn "采集失败：${COLLECT_ERR}"
            warn "提示：本脚本只会用 \`zsql '${INV_DB_LOGIN}'\` 本地连接；若目标库只允许 TCP 方式，"
            warn "      需要补 -H/-p 参数，把这几个环境变量告诉我即可适配"
        else
            COLLECT_ERR="${INV_DB_NODES} 均不可用：${SSH_ERR_HINT:-未知原因}"
            warn "采集失败：${COLLECT_ERR}"
        fi
    fi

    # 说明：不再需要远端临时文件（SQL/脚本/中间输出），SQL 走 stdin 直送 zsql
fi

# --- 8.3 取数 ----------------------------------------------------------------
# 数据流：zsql stdout → log/zsql.raw（留档）→ 提取数据行 → ${LOCAL_INV_DATA_FILE_PATH}
#         → 回写一份到节点 ${REMOTE_INV_DATA_FILE_PATH}（按需求保留远端留档）
export_data() {
    local raw="${LOG_DIR}/zsql.raw"
    local outf="${LOCAL_INV_DATA_FILE_PATH}.part"
    local gs n

    zsql_call "$INV_NODE" "$REMOTE_ZSQL" "$(build_sql)" > "$raw" 2>&1

    # 只认 GS 错误码那一行；SQL> 提示、行号、connected. 之类都是噪声，不打进日志
    gs="$(grep -aoE 'GS-[0-9]{5}[^,]*' "$raw" | head -1)"
    if [ -n "$gs" ]; then
        COLLECT_ERR="zsql 报错：${gs}"
        warn "    ${COLLECT_ERR}"
        [ "${INV_DEBUG:-1}" -ge 2 ] 2>/dev/null && grep -a 'GS-' "$raw" | head -3 | sed 's/^/      | /'
        case "$gs" in
            *GS-00601*|*GS-00600*)
                warn "    该 zsql 未接受 SET 语法；若确认它不支持 SET，用 INV_SQL_STYLE=plain 再试" ;;
        esac
        return 1
    fi

    # 数据行：库侧拼好的每行都以 " 开头；SQL*Plus 输出可能带前导空格，先 trim
    sed -n 's/^[[:space:]]*\(".*\)$/\1/p' "$raw" > "$outf" 2>/dev/null
    n="$(wc -l < "$outf" 2>/dev/null | tr -d ' ')"
    if [ "${n:-0}" -gt 0 ]; then
        mv -f "$outf" "$LOCAL_INV_DATA_FILE_PATH"
        info "    取到 ${n} 行 → ${LOCAL_INV_DATA_FILE_PATH}（原始输出 log/zsql.raw）"
        return 0
    fi

    rm -f "$outf" 2>/dev/null
    COLLECT_ERR="zsql 返回 0 行（未见以引号开头的 CSV 行，原始输出 log/zsql.raw）"
    return 1
}

if [ -z "$INPUT_CSV" ] && [ -z "$COLLECT_ERR" ]; then
    info "--- 取数 ---"
    if export_data; then
        # 数据已在手，按要求在数据库节点上也留一份同名文件（失败不阻断判定）
        # 先写 .part 再 mv：避免"读本地文件、写远端同名文件"在路径字符串相同时互相截断
        if ssh_run "$INV_NODE" "cat > '${REMOTE_INV_DATA_FILE_PATH}.part' && mv -f '${REMOTE_INV_DATA_FILE_PATH}.part' '${REMOTE_INV_DATA_FILE_PATH}'" \
               < "$LOCAL_INV_DATA_FILE_PATH" 2>/dev/null; then
            info "    节点侧留档：${REMOTE_INV_DATA_FILE_PATH}（$(wc -l < "$LOCAL_INV_DATA_FILE_PATH" 2>/dev/null | tr -d ' ') 行）"
        else
            warn "节点侧留档失败（不影响本轮判定）：${REMOTE_INV_DATA_FILE_PATH}"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 9. 解析 + 判定
# ---------------------------------------------------------------------------
ROWS_TSV="${LOG_DIR}/rows.tsv"
KV_FILE="${LOG_DIR}/verdict.kv"

TOTAL=0; OK_ROWS=0; ERR_ROWS=0; OTHER_ROWS=0
LATEST_TIME=""; LATEST_KIND=""; E_TIME=""; E_ID=""; E_IDX=0; NEWER_OK=0
ORDER_WARN=0; E_AGE_S=0; LATEST_AGE_S=0; VERDICT=""; PARSE_ERR=""; E_RSP=""
FIRST_OK_AFTER_TIME=""; FIRST_OK_AFTER_ID=""
### 展示用变量一律先给默认值：采集/解析被跳过时 HTML 仍要能渲染
### （set -u 下少一个变量，heredoc 重定向就会先建空文件再中止，表现为"正文 0 字节"）
E_IDX_TXT=""; NEWER_OTHER=0; PARSE_BAD=0; HTML_FILE=""

: > "$ROWS_TSV" 2>/dev/null
: > "$KV_FILE" 2>/dev/null

if [ -z "$COLLECT_ERR" ]; then
    info "--- 解析与判定 ---"
    [ -r "$LOCAL_INV_DATA_FILE_PATH" ] || COLLECT_ERR="本地 CSV 不存在：${LOCAL_INV_DATA_FILE_PATH}"
fi

if [ -z "$COLLECT_ERR" ]; then
    awk -v rows="$ROWS_TSV" -v kv="$KV_FILE" '
        BEGIN { printf "" > rows; printf "" > kv; total=0; okc=0; errs=0; others=0
                eidx=0; newerok=0; newerother=0; orderwarn=0; prevt=""; map_ok=0; hdr_done=0 }

        # RFC4180 单行解析：支持双引号包裹、内部连写双引号、字段内逗号
        # （awk 不支持 /re/i 标志，大小写无关一律 tolower()）
        function csvparse(line, A,   n,i,c,q,f,nx) {
            n=0; f=""; q=0
            for (i=1; i<=length(line); i++) {
                c = substr(line,i,1)
                if (q) {
                    if (c == "\"") {
                        nx = substr(line,i+1,1)
                        if (nx == "\"") { f = f "\""; i++ } else { q = 0 }
                    } else { f = f c }
                } else {
                    if (c == "\"") { q = 1 }
                    else if (c == ",") { A[++n] = f; f = "" }
                    else { f = f c }
                }
            }
            A[++n] = f
            return n
        }
        function clean(s,   t) { t = s; gsub(/[\r\n\t]+/, " ", t); return t }

        {
            line = $0
            sub(/\r$/, "", line)
            if (line ~ /^[[:space:]]*$/) next
            nc = csvparse(line, F)

            if (!hdr_done) {
                hdr_done = 1
                u1 = toupper(F[1])
                if (u1 == "ID" || u1 == "CREATE_TIME" || u1 == "INVENTORY_LOGS:ID") {
                    ci=0; ri=0; ii=0
                    for (k=1; k<=nc; k++) {
                        u = toupper(F[k])
                        if (u == "CREATE_TIME") ci = k
                        else if (u == "RSP_PARAM") ri = k
                        else if (u == "ID") ii = k
                    }
                    if (ci && ri) { map_ok = 1; next }
                    print "PARSE_ERR=表头缺少 CREATE_TIME 或 RSP_PARAM 列（共 " nc " 列）" > kv
                    exit 1
                }
                # 无表头：本脚本自身导出的固定列序 CREATE_TIME,ID,WSDL,RSP_PARAM
                if (nc == 4)      { ci=1; ii=2; ri=4; map_ok=1 }
                else if (nc == 3) { ci=1; ii=2; ri=3; map_ok=1 }
                else {
                    print "PARSE_ERR=无表头且列数为 " nc "，无法定位列（本脚本导出为 4 列 CSV，或带表头的 SELECT *）" > kv
                    exit 1
                }
            }
            if (!map_ok) exit 1
            if (nc < ri) { parsebad++; next }

            t   = clean(F[ci])
            sub(/\.0+$/, "", t)          # 去掉库侧毫秒后缀，展示更干净
            idv = clean(F[ii])
            rsp = clean(F[ri])

            total++
            kind = "OTHER"
            low = tolower(rsp)
            if (index(low, "internal server error") > 0 && rsp ~ /"status"[[:space:]]*:[[:space:]]*500/)
                kind = "ERR"
            else if (rsp ~ /"result"[[:space:]]*:[[:space:]]*"True"/)
                kind = "OK"

            if (total == 1) { latest_t = t; latest_kind = kind }
            if (prevt != "" && t > prevt) orderwarn++
            prevt = t

            if (kind == "ERR") {
                errs++
                if (eidx == 0) {           # 首个 = 最新的异常行
                    eidx = total; e_t = t; e_id = idv; e_rsp = rsp
                    # 只有排在它上面（时间更新）的行才算"之后的新记录"
                    newerok = okc; newerother = others
                    firstok_t = lastok_t; firstok_id = lastok_id
                }
            } else if (kind == "OK") {
                okc++
                lastok_t = t; lastok_id = idv      # 供异常行取"之后最近一条成功"
                if (eidx == 0) { firstok_t = t; firstok_id = idv }
            } else {
                others++
            }

            short = rsp
            if (length(short) > 130) short = substr(short, 1, 130) "..."
            print total "\t" t "\t" kind "\t" idv "\t" short > rows
        }

        END {
            if (!map_ok) exit 1
            print "TOTAL=" total                > kv
            print "OK_ROWS=" okc                > kv
            print "ERR_ROWS=" errs              > kv
            print "OTHER_ROWS=" others          > kv
            print "PARSE_BAD=" parsebad+0       > kv
            print "LATEST_TIME=" latest_t       > kv
            print "LATEST_KIND=" latest_kind    > kv
            print "E_IDX=" eidx                 > kv
            print "E_TIME=" e_t                 > kv
            print "E_ID=" e_id                  > kv
            print "E_RSP=" e_rsp                > kv
            print "NEWER_OK=" newerok           > kv
            print "NEWER_OTHER=" newerother     > kv
            print "FIRST_OK_AFTER_TIME=" firstok_t > kv
            print "FIRST_OK_AFTER_ID=" firstok_id  > kv
            print "ORDER_WARN=" orderwarn       > kv

            if (total == 0)          v = "NO_DATA"
            else if (eidx == 0)      v = "OK"
            else if (newerok > 0)    v = "RECOVERED"
            else                     v = "ERROR"
            print "VERDICT=" v                  > kv
        }
    ' "$LOCAL_INV_DATA_FILE_PATH" 2>"${LOG_DIR}/awk.err"
    awk_rc=$?

    if [ -s "${LOG_DIR}/awk.err" ]; then
        warn "解析器 stderr：$(tr '\n' ' ' < "${LOG_DIR}/awk.err" | cut -c1-200)"
    fi

    while IFS= read -r kv; do
        case "$kv" in
            TOTAL=*)               TOTAL="${kv#*=}" ;;
            OK_ROWS=*)             OK_ROWS="${kv#*=}" ;;
            ERR_ROWS=*)            ERR_ROWS="${kv#*=}" ;;
            OTHER_ROWS=*)          OTHER_ROWS="${kv#*=}" ;;
            PARSE_BAD=*)           PARSE_BAD="${kv#*=}" ;;
            LATEST_TIME=*)         LATEST_TIME="${kv#*=}" ;;
            LATEST_KIND=*)         LATEST_KIND="${kv#*=}" ;;
            E_IDX=*)               E_IDX="${kv#*=}" ;;
            E_TIME=*)              E_TIME="${kv#*=}" ;;
            E_ID=*)                E_ID="${kv#*=}" ;;
            E_RSP=*)               E_RSP="${kv#*=}" ;;
            NEWER_OK=*)            NEWER_OK="${kv#*=}" ;;
            NEWER_OTHER=*)         NEWER_OTHER="${kv#*=}" ;;
            FIRST_OK_AFTER_TIME=*) FIRST_OK_AFTER_TIME="${kv#*=}" ;;
            FIRST_OK_AFTER_ID=*)   FIRST_OK_AFTER_ID="${kv#*=}" ;;
            ORDER_WARN=*)          ORDER_WARN="${kv#*=}" ;;
            E_AGE_S=*)             E_AGE_S="${kv#*=}" ;;
            LATEST_AGE_S=*)        LATEST_AGE_S="${kv#*=}" ;;
            VERDICT=*)             VERDICT="${kv#*=}" ;;
            PARSE_ERR=*)           PARSE_ERR="${kv#*=}" ;;
        esac
    done < "$KV_FILE"

    if [ -n "$PARSE_ERR" ]; then
        COLLECT_ERR="解析失败：${PARSE_ERR}"
    elif [ "$awk_rc" -ne 0 ] && [ -z "$VERDICT" ]; then
        COLLECT_ERR="解析失败：awk 退出码 ${awk_rc}（见 ${LOG_DIR}/awk.err）"
    fi

    # 时间差放在 shell 里算（GNU date），不依赖 awk 的 mktime
    E_AGE_S="$(age_of "$E_TIME")"
    LATEST_AGE_S="$(age_of "$LATEST_TIME")"
    E_IDX_TXT=""
    [ "${E_IDX:-0}" -gt 0 ] 2>/dev/null && E_IDX_TXT="（第 ${E_IDX} 行）"
fi

# --- 判定结果日志 -----------------------------------------------------------
if [ -z "$COLLECT_ERR" ] && [ -n "$VERDICT" ]; then
    info "    样本行数     : ${TOTAL}（正常 ${OK_ROWS} / 异常 ${ERR_ROWS} / 业务失败 ${OTHER_ROWS}）"
    info "    最新一条记录 : ${LATEST_TIME:-无}（${LATEST_KIND:-无}）"
    if [ "$ERR_ROWS" -gt 0 ]; then
        info "    最新异常行   : ${E_TIME}（第 ${E_IDX} 行，全窗口共 ${ERR_ROWS} 条异常）"
        info "    其后成功记录 : ${NEWER_OK:-0} 条${FIRST_OK_AFTER_TIME:+（最近一条 ${FIRST_OK_AFTER_TIME}）}"
        info "    异常距今     : $(dhms "$E_AGE_S")（依数据库节点时钟）"
    fi
    [ "${ORDER_WARN:-0}" -gt 0 ] && warn "样本未严格按 CREATE_TIME 倒序（${ORDER_WARN} 处逆序），判定按文件顺序，建议核对排序"
    case "$VERDICT" in
        OK)        ok   "判定：正常（近 ${INV_WINDOW_HOURS}h 无 Internal Server Error）" ;;
        RECOVERED) ok   "判定：已恢复（最新异常 ${E_TIME} 之后出现过成功记录）" ;;
        ERROR)     err  "判定：接口异常 —— Client Inventory System Can not be accessed." ;;
        NO_DATA)   warn "判定：样本为空（近 ${INV_WINDOW_HOURS}h 无 stockPkg 调用记录），不足以判定" ;;
        *)         warn "判定：${VERDICT:-未知}" ;;
    esac
fi

# ---------------------------------------------------------------------------
# 10. 决策：是否发信、发哪种
# ---------------------------------------------------------------------------
ACTION="NONE"         # NONE | ALARM | ALARM_REPEAT | RECOVERED | COLLECT_FAIL | STATUS_OK
NEW_STATE="$ST_STATE"
NEW_SINCE="$ST_SINCE"
NEW_SINCE_EPOCH="$ST_SINCE_EPOCH"
NEW_CONSEC="$ST_CONSEC"
NEW_LAST_NOTIFY="$ST_LAST_NOTIFY"
NEW_LAST_NOTIFY_EPOCH="$ST_LAST_NOTIFY_EPOCH"
NEW_LAST_COLLECT_NOTIFY_EPOCH="$ST_LAST_COLLECT_NOTIFY_EPOCH"

if [ -n "$COLLECT_ERR" ]; then
    NEW_LAST_VERDICT="COLLECT_FAIL"
    if [ "$ALWAYS_MAIL" = "1" ]; then
        ACTION="COLLECT_FAIL"
    elif [ $(( NOW_EPOCH - ST_LAST_COLLECT_NOTIFY_EPOCH )) -ge $(( COLLECT_REPEAT_HOURS * 3600 )) ]; then
        ACTION="COLLECT_FAIL"
    else
        info "采集失败，但距上次同类通知不足 ${COLLECT_REPEAT_HOURS}h，本轮不重复发信"
    fi
else
    NEW_LAST_VERDICT="$VERDICT"
    case "$VERDICT" in
        ERROR)
            if [ "$ST_STATE" != "ALARM" ]; then
                ACTION="ALARM"
                NEW_STATE="ALARM"
                NEW_SINCE="$(date '+%Y-%m-%d %H:%M:%S')"
                NEW_SINCE_EPOCH="$NOW_EPOCH"
                NEW_CONSEC=1
            else
                NEW_CONSEC=$(( ST_CONSEC + 1 ))
                if [ "$ALARM_REPEAT_HOURS" -eq 0 ]; then
                    ACTION="ALARM_REPEAT"
                elif [ $(( NOW_EPOCH - ST_LAST_NOTIFY_EPOCH )) -ge $(( ALARM_REPEAT_HOURS * 3600 )) ]; then
                    ACTION="ALARM_REPEAT"
                else
                    info "告警持续中（已连续 ${NEW_CONSEC} 轮），距上次通知不足 ${ALARM_REPEAT_HOURS}h，本轮不再重复发信"
                fi
            fi
            ;;
        OK|RECOVERED)
            NEW_CONSEC=0
            if [ "$ST_STATE" = "ALARM" ]; then
                ACTION="RECOVERED"
                NEW_STATE="OK"
                NEW_SINCE=""
                NEW_SINCE_EPOCH=0
            elif [ "$ALWAYS_MAIL" = "1" ]; then
                ACTION="STATUS_OK"
            fi
            ;;
        NO_DATA)
            # 样本为空：不改状态（既不能证明恢复，也不能证明异常），仅记录
            warn "样本为空，保持当前状态不变（${ST_STATE}）"
            [ "$ALWAYS_MAIL" = "1" ] && ACTION="STATUS_OK"
            ;;
        *)
            warn "判定结果未知（${VERDICT}），保持当前状态不变"
            ;;
    esac
fi

# ---------------------------------------------------------------------------
# 11. 生成 HTML
# ---------------------------------------------------------------------------
case "$ACTION" in
    ALARM|ALARM_REPEAT|COLLECT_FAIL|RECOVERED|STATUS_OK) ;;
    *) ACTION="" ;;
esac

MAIL_RC=0
if [ -n "$ACTION" ]; then
    # --- 顶部横幅与标题 -----------------------------------------------------
    case "$ACTION" in
        ALARM|ALARM_REPEAT)
            M_SUBJ="[ALARM] A7 ZAIN CRM | Client Inventory System Can not be accessed. (${INV_TS_STAMP})"
            M_TITLE="Client Inventory System Can not be accessed."
            M_SUB="接口不可用：stockPkg 返回 Internal Server Error"
            B_BG="#fdf0f0"; B_TX="#a12020"; B_ICON="!"; B_TXT="异常：Client Inventory System Can not be accessed."
            M_ACCENT="#a12020"
            ;;
        RECOVERED)
            M_SUBJ="[RECOVERED] A7 ZAIN CRM | Client Inventory API has been restored (${INV_TS_STAMP})"
            M_TITLE="Client Inventory API has been restored."
            M_SUB="接口恢复正常：stockPkg 已重新返回成功结果"
            B_BG="#eef8f1"; B_TX="#1a7f37"; B_ICON="v"; B_TXT="恢复：接口已返回正常结果，本次为告警解除通知。"
            M_ACCENT="#1a7f37"
            ;;
        COLLECT_FAIL)
            M_SUBJ="[WARN] A7 ZAIN CRM | Inventory 巡检采集失败 (${INV_TS_STAMP})"
            M_TITLE="Inventory 巡检采集失败（非接口故障判定）"
            M_SUB="无法取得 INVENTORY_LOGS 样本，本轮不改变告警状态"
            B_BG="#fff7e6"; B_TX="#8a5a00"; B_ICON="?"; B_TXT="采集失败：请检查数据库节点连通性与 zsql 环境，本轮不参与告警判定。"
            M_ACCENT="#b26a00"
            ;;
        STATUS_OK)
            M_SUBJ="[OK] A7 ZAIN CRM | Inventory 接口巡检正常 (${INV_TS_STAMP})"
            M_TITLE="Client Inventory 接口巡检正常"
            M_SUB="近 ${INV_WINDOW_HOURS}h 未出现 Internal Server Error"
            B_BG="#eef8f1"; B_TX="#1a7f37"; B_ICON="v"; B_TXT="正常：未发现接口异常。"
            M_ACCENT="#1a7f37"
            ;;
    esac

    # --- 明细表（最近 10 行）------------------------------------------------
    ROW_HTML=""
    if [ -r "$ROWS_TSV" ]; then
        ROW_HTML="$(
            head -10 "$ROWS_TSV" | while IFS=$'\t' read -r idx t kind rid short; do
                case "$kind" in
                    ERR)   KC="<span style=\"color:#a12020;font-weight:bold\">异常 ERR</span>"; BG="#fdf6f6" ;;
                    OK)    KC="<span style=\"color:#1a7f37\">正常 OK</span>";             BG="#ffffff" ;;
                    OTHER) KC="<span style=\"color:#8a6d00\">业务失败</span>";             BG="#fcfbf6" ;;
                    *)     KC="<span style=\"color:#888\">未知</span>";                    BG="#ffffff" ;;
                esac
                printf '<tr style="background:%s">\n' "$BG"
                printf '  <td style="padding:7px 10px;border-bottom:1px solid #eceef1;color:#888;text-align:center">%s</td>\n' "$idx"
                printf '  <td style="padding:7px 10px;border-bottom:1px solid #eceef1;color:#333;white-space:nowrap">%s</td>\n' "$t"
                printf '  <td style="padding:7px 10px;border-bottom:1px solid #eceef1;text-align:center">%s</td>\n' "$KC"
                printf '  <td style="padding:7px 10px;border-bottom:1px solid #eceef1;color:#666;font-family:Consolas,Menlo,monospace;font-size:11px;word-break:break-all">%s</td>\n' "$(html_esc "$short")"
                printf '</tr>\n'
            done
        )"
    fi

    # --- 异常行完整 RSP_PARAM ------------------------------------------------
    E_BLOCK=""
    if [ -n "$E_RSP" ] && { [ "$ACTION" = "ALARM" ] || [ "$ACTION" = "ALARM_REPEAT" ] || [ "$ACTION" = "RECOVERED" ]; }; then
        E_BLOCK="<tr><td style=\"padding:12px 24px 0 24px;\">
    <div style=\"font-size:12px;color:#555;font-weight:bold;margin-bottom:6px;\">最新异常行的 RSP_PARAM（第 ${E_IDX} 行 / ${E_TIME}）</div>
    <div style=\"background:#fbf3f3;border:1px solid #f0d6d6;border-left:3px solid #a12020;border-radius:4px;padding:10px 12px;font-family:Consolas,Menlo,monospace;font-size:11.5px;color:#7a1f1f;word-wrap:break-word;overflow-wrap:anywhere;line-height:1.7;\">$(html_esc "$E_RSP")</div>
    <div style=\"font-size:11px;color:#999;margin-top:5px;\">记录 ID：$(html_esc "$E_ID")</div>
  </td></tr>"
    fi

    # --- 采集失败详情 -------------------------------------------------------
    COLLECT_BLOCK=""
    if [ "$ACTION" = "COLLECT_FAIL" ]; then
        COLLECT_BLOCK="<tr><td style=\"padding:12px 24px 0 24px;\">
    <div style=\"font-size:12px;color:#555;font-weight:bold;margin-bottom:6px;\">失败原因</div>
    <div style=\"background:#fffdf5;border:1px solid #f0e3c0;border-left:3px solid #b26a00;border-radius:4px;padding:10px 12px;font-family:Consolas,Menlo,monospace;font-size:11.5px;color:#7a5200;word-break:break-all;line-height:1.7;\">$(html_esc "$COLLECT_ERR")</div>
    <div style=\"font-size:11.5px;color:#666;margin-top:10px;line-height:1.9;\">
      · 常见原因：bservice → ${INV_SSH_USER} 免密失效 / 节点 ${INV_DB_NODES} 不可达 / ${INV_SSH_USER} 环境里没有 zsql / <b>节点上实例未运行或非主节点（GS-00332 uds_emerg）</b> / SQL 权限不足 / 时间窗口内无数据。<br>
      · 手工复现：<code style=\"background:#f3f4f6;padding:1px 5px;border-radius:3px;\">ssh ${INV_SSH_USER}@${INV_NODE:-pr-db-plt-b} &quot;${REMOTE_ZSQL:-zsql} '${INV_DB_LOGIN}'&quot;</code>，粘入下方 SQL 即可。<br>
      · 本轮<b>不改变</b>外部告警状态：采集失败不等于接口异常，避免误报与漏报互相覆盖。
    </div>
  </td></tr>"
    fi

    # --- 处置建议（仅告警）--------------------------------------------------
    ADVICE_BLOCK=""
    if [ "$ACTION" = "ALARM" ] || [ "$ACTION" = "ALARM_REPEAT" ]; then
        ADVICE_BLOCK="<tr><td style=\"padding:12px 24px 0 24px;\">
    <div style=\"font-size:12px;color:#555;font-weight:bold;margin-bottom:6px;\">建议处置顺序</div>
    <div style=\"font-size:12px;color:#444;line-height:1.95;\">
      1. 在应用侧确认 <code style=\"background:#f3f4f6;padding:1px 5px;border-radius:3px;\">/csApp/InventoryServices/stockPkg</code> 是否仅个别请求失败（样本中其它业务失败如 the sim is sold 属业务规则，不计入本告警）。<br>
      2. 核对 csApp → Client Inventory 的连通性与证书：从应用节点 <code style=\"background:#f3f4f6;padding:1px 5px;border-radius:3px;\">curl -kv &lt;inventory host&gt;/api-inv/resourceManagement/status/update</code>。<br>
      3. 查对方系统状态与网关日志，确认 500 是其内部错误（而非我方超时/鉴权）。<br>
      4. 若连续 ${ALARM_REPEAT_HOURS}h 未恢复，升级至 Client Inventory 对接人；恢复后本脚本会自动发出解除通知。
    </div>
  </td></tr>"
    fi

    HTML_FILE="${LOCAL_DIR}/inventory_${ACTION,,}_${INV_TS_STAMP}.html"
    cat > "$HTML_FILE" <<EOF
<!DOCTYPE html>
<html><head><meta charset="UTF-8"><title>${M_TITLE}</title></head>
<body style="margin:0;padding:0;background:#f4f5f7;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f5f7;padding:24px 0;">
<tr><td align="center">
<table role="presentation" width="880" cellpadding="0" cellspacing="0" style="background:#ffffff;border:1px solid #e3e5e8;border-radius:6px;font-family:'Microsoft YaHei',Arial,sans-serif;font-size:13px;color:#333;">

  <tr><td style="background:#12395c;padding:18px 24px;border-radius:6px 6px 0 0;">
    <div style="color:#ffffff;font-size:18px;font-weight:bold;">A7 ZAIN CRM &nbsp;|&nbsp; Client Inventory API Monitor</div>
    <div style="color:#bcd0e4;font-size:12px;margin-top:6px;">${M_TITLE} &nbsp;·&nbsp; ${M_SUB}</div>
  </td></tr>

  <tr><td style="padding:18px 24px 6px 24px;">
    <div style="background:${B_BG};color:${B_TX};padding:11px 14px;border-radius:4px;font-weight:bold;border-left:4px solid ${M_ACCENT};">
      ${B_TXT}
    </div>
  </td></tr>

  <tr><td style="padding:12px 24px 0 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="font-size:12px;color:#555;">
      <tr>
        <td style="padding:3px 0;width:50%;">巡检时间：<b style="color:#222">${RUN_HUMAN}</b></td>
        <td style="padding:3px 0;">数据节点：<b style="color:#222">${INV_NODE}</b></td>
      </tr>
      <tr>
        <td style="padding:3px 0;">查询对象：<b style="color:#222">${INV_TABLE}</b>（wsdl='${INV_WSDL}'）</td>
        <td style="padding:3px 0;">时间窗口：<b style="color:#222">近 ${INV_WINDOW_HOURS} 小时 / 最多 ${INV_LIMIT} 行</b></td>
      </tr>
      <tr>
        <td style="padding:3px 0;">样本行数：<b style="color:#222">${TOTAL:-0}</b>（正常 ${OK_ROWS:-0} / 异常 ${ERR_ROWS:-0} / 业务失败 ${OTHER_ROWS:-0}）</td>
        <td style="padding:3px 0;">最新记录：<b style="color:#222">${LATEST_TIME:-无}</b></td>
      </tr>
      <tr>
        <td style="padding:3px 0;">最新异常：<b style="color:${M_ACCENT}">${E_TIME:-无}</b>${E_IDX_TXT}</td>
        <td style="padding:3px 0;">异常持续：<b style="color:#222">$( [ "${E_TIME:-}" != "" ] && dhms "$E_AGE_S" || echo "-" )</b></td>
      </tr>
      <tr>
        <td style="padding:3px 0;">其后成功记录：<b style="color:#222">${NEWER_OK:-0} 条</b>$( [ "${NEWER_OK:-0}" -gt 0 ] && echo "（最近 ${FIRST_OK_AFTER_TIME}）" || echo "" )</td>
        <td style="padding:3px 0;">告警起始：<b style="color:#222">${ST_SINCE:-本轮}</b>$( [ "${NEW_CONSEC:-0}" -gt 0 ] && echo "（连续 ${NEW_CONSEC} 轮）" )</td>
      </tr>
    </table>
  </td></tr>

${E_BLOCK}
${COLLECT_BLOCK}

  <tr><td style="padding:14px 24px 0 24px;">
    <div style="font-size:12px;color:#555;font-weight:bold;margin-bottom:6px;">样本明细（按 CREATE_TIME 倒序，最多显示 10 行）</div>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;">
      <tr style="background:#f0f3f7;">
        <th align="center" style="padding:8px 10px;border-bottom:1px solid #d9dee5;color:#12395c;width:44px;">#</th>
        <th align="left"   style="padding:8px 10px;border-bottom:1px solid #d9dee5;color:#12395c;width:170px;">CREATE_TIME</th>
        <th align="center" style="padding:8px 10px;border-bottom:1px solid #d9dee5;color:#12395c;width:92px;">结果</th>
        <th align="left"   style="padding:8px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">RSP_PARAM</th>
      </tr>
${ROW_HTML}    </table>
  </td></tr>

${ADVICE_BLOCK}

  <tr><td style="padding:14px 24px 4px 24px;font-size:11.5px;color:#666;line-height:1.9;">
    <div>· 判定口径：RSP_PARAM 同时含 <code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">Internal Server Error</code> 与 <code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">"status":500</code> 记为 ERR；含 <code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">"result":"True"</code> 记为 OK；业务类失败（the sim is sold、ORA-01403 等）记为业务失败，不计入接口故障。</div>
    <div>· 判据：以<b>最新一条 ERR 行</b>为基准，其上（时间更新）若出现 OK 行则判定已恢复，否则判定接口不可用。</div>
    <div>· 数据来源：$( [ -n "$INPUT_CSV" ] && echo "本地 CSV（-f 指定，本轮未连库）<code style=\"background:#f3f4f6;padding:1px 5px;border-radius:3px;\">${LOCAL_INV_DATA_FILE_PATH}</code>" || echo "<code style=\"background:#f3f4f6;padding:1px 5px;border-radius:3px;\">${REMOTE_INV_DATA_FILE_PATH}</code>（节点）→ <code style=\"background:#f3f4f6;padding:1px 5px;border-radius:3px;\">${LOCAL_INV_DATA_FILE_PATH}</code>（本机）" )</div>
  </td></tr>

  <tr><td style="padding:14px 24px 22px 24px;">
    <div style="border-top:1px solid #eceef1;padding-top:12px;font-size:11.5px;color:#9aa0a6;">
      本邮件由 generateInventoryStatus.sh 自动生成并发送，请勿直接回复。<br>
      Inspur &nbsp;|&nbsp; A7 ZAIN CRM Delivery Team &nbsp;|&nbsp; 任务 ${TASKNAME}
    </div>
  </td></tr>

</table>
</td></tr>
</table>
</body></html>
EOF

    if [ -s "$HTML_FILE" ]; then
        ok "邮件正文已生成：${HTML_FILE}"
    else
        die "邮件正文生成失败：${HTML_FILE}"
    fi

    # --- 发信 ---------------------------------------------------------------
    export EMAIL_SERVER_IP EMAIL_SERVER_PORT EMAIL_FROM RECP_TO
    export EMAIL_TITLE="$M_SUBJ"
    export EMAIL_CONTENT="$HTML_FILE"
    export EMAIL_LOGPATH="${LOG_DIR}"
    if [ "$DO_ATTACH" = "1" ] && [ -s "$LOCAL_INV_DATA_FILE_PATH" ] && [ "$ACTION" != "COLLECT_FAIL" ]; then
        export EMAIL_ATTACHMENT="$LOCAL_INV_DATA_FILE_PATH"
    else
        unset EMAIL_ATTACHMENT
    fi

    if [ "$DO_MAIL" != "1" ]; then
        warn "已指定 -m，跳过发信（正文见 ${HTML_FILE}）"
    else
        info "--- 发送邮件（${ACTION}）---"
        SMTP_OUT="$(
            cd "$(dirname "$SMTP_SH")" || exit 90
            bash "./$(basename "$SMTP_SH")" 2>&1
        )"
        MAIL_RC=$?
        printf '\n===== SMTP %s =====\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$SMTP_OUT" >> "$RUN_LOG"
        printf '%s\n' "$SMTP_OUT" | grep -aE '收件人|附件|投递成功|投递失败|全部 .* 被拒|结果:' | sed 's/^/    /'
        if [ "$MAIL_RC" -eq 0 ]; then
            ok "邮件发送成功（${RECP_CNT} 个收件人）：${M_SUBJ}"
            NEW_LAST_NOTIFY="$(date '+%Y-%m-%d %H:%M:%S')"
            NEW_LAST_NOTIFY_EPOCH="$NOW_EPOCH"
            [ "$ACTION" = "COLLECT_FAIL" ] && NEW_LAST_COLLECT_NOTIFY_EPOCH="$NOW_EPOCH"
        else
            err "邮件发送失败，rc=${MAIL_RC}（完整输出见 ${RUN_LOG} 的 SMTP 段）"
        fi
        unset SMTP_OUT
    fi
else
    info "本轮无需发信（状态 ${ST_STATE} → 判定 ${VERDICT:-COLLECT_FAIL}）"
fi

# ---------------------------------------------------------------------------
# 12. 落状态
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "0" ]; then
    {
        echo "# generateInventoryStatus.sh 状态文件 — $(date '+%Y-%m-%d %H:%M:%S') 更新"
        echo "STATE=${NEW_STATE}"
        echo "SINCE=${NEW_SINCE}"
        echo "SINCE_EPOCH=${NEW_SINCE_EPOCH}"
        echo "LAST_NOTIFY=${NEW_LAST_NOTIFY}"
        echo "LAST_NOTIFY_EPOCH=${NEW_LAST_NOTIFY_EPOCH}"
        echo "LAST_COLLECT_NOTIFY_EPOCH=${NEW_LAST_COLLECT_NOTIFY_EPOCH}"
        echo "CONSEC_ERROR=${NEW_CONSEC}"
        echo "LAST_VERDICT=${NEW_LAST_VERDICT}"
        echo "LAST_RUN=$(date '+%Y-%m-%d %H:%M:%S')"
        echo "LAST_RUN_EPOCH=${NOW_EPOCH}"
        echo "LAST_NODE=${INV_NODE:-}"
        echo "LAST_TOTAL=${TOTAL:-0}"
        echo "LAST_ERR_ROWS=${ERR_ROWS:-0}"
    } > "${STATE_FILE}.tmp" 2>/dev/null \
        && mv -f "${STATE_FILE}.tmp" "$STATE_FILE" 2>/dev/null \
        && info "状态已更新：STATE=${NEW_STATE}${NEW_CONSEC:+，连续异常 ${NEW_CONSEC} 轮} → ${STATE_FILE}" \
        || warn "状态文件写入失败：${STATE_FILE}（下一轮可能重复告警）"
fi

# ---------------------------------------------------------------------------
# 13. 清理历史产物（任务目录 + 本机/节点数据文件）
#   -k N          任务目录与数据文件统一保留 N 天（默认取 config.env 的 KEEP_DAYS，出厂 3）
#   --csv-keep N  只覆盖数据文件天数（环境变量 INV_CSV_KEEP_DAYS 同效）
#   --no-prune    三者全部跳过
#   保护：当前任务目录、本轮刚生成的 CSV 一律不删
# ---------------------------------------------------------------------------
if [ "$PRUNE_OLD" = "1" ]; then
    info "--- 清理历史产物（任务目录 ${KEEP_DAYS} 天 / 数据文件 ${CSV_KEEP_DAYS} 天）$([ "$DRY_RUN" = "1" ] && echo "【DRY-RUN，仅预览】") ---"

    # ① 任务目录
    OLD_DIRS="$(find "$EMAIL_BASE" -mindepth 1 -maxdepth 1 -type d -name 'InventoryCheck_*' \
                    -mtime +"$KEEP_DAYS" 2>/dev/null | sort)"
    if [ -n "$OLD_DIRS" ]; then
        DIR_N=0; DIR_KB=0
        while IFS= read -r d; do
            [ -z "$d" ] && continue
            [ "$(readlink -f "$d" 2>/dev/null)" = "$(readlink -f "$LOCAL_DIR" 2>/dev/null)" ] && continue
            DIR_N=$(( DIR_N + 1 ))
            DIR_KB=$(( DIR_KB + $(du -sk "$d" 2>/dev/null | awk '{print $1+0}') ))
            [ "$DRY_RUN" = "0" ] && rm -rf -- "$d" 2>/dev/null
        done <<< "$OLD_DIRS"
        info "    任务目录  ：$([ "$DRY_RUN" = "1" ] && echo 将清理 || echo 已清理) ${DIR_N} 个（$(hsize_kb "$DIR_KB")）"
    else
        info "    任务目录  ：无超过 ${KEEP_DAYS} 天的"
    fi

    # ② 本机数据文件
    if [ -d "$INV_DATA_PATH" ]; then
        CSV_N=0; CSV_KB=0
        while IFS= read -r f; do
            [ -z "$f" ] && continue
            [ "$f" = "$LOCAL_INV_DATA_FILE_PATH" ] && continue      # 保护本轮产物
            CSV_N=$(( CSV_N + 1 ))
            CSV_KB=$(( CSV_KB + $(du -sk "$f" 2>/dev/null | awk '{print $1+0}') ))
            [ "$DRY_RUN" = "0" ] && rm -f -- "$f" 2>/dev/null
        done < <(find "$INV_DATA_PATH" -maxdepth 1 -type f -name "$CSV_PATTERN" \
                     -mtime +"$CSV_KEEP_DAYS" 2>/dev/null)
        info "    本机数据  ：$([ "$DRY_RUN" = "1" ] && echo 将清理 || echo 已清理) ${CSV_N} 个（$(hsize_kb "$CSV_KB")）@ ${INV_DATA_PATH}"
    fi

    # ③ 节点侧数据文件：每轮都会往节点 /tmp 写一份，不清理会无限堆积
    if [ -n "${INV_NODE:-}" ] && [ "$INV_NODE" != "(local-file)" ]; then
        R_PAT="$(basename "$REMOTE_INV_DATA_FILE_PATH")"
        R_LIST="$(ssh_run "$INV_NODE" \
                  "find '${INV_DATA_PATH}' -maxdepth 1 -type f -name '${CSV_PATTERN}' -mtime +${CSV_KEEP_DAYS} ! -name '${R_PAT}' -print" \
                  2>/dev/null | tr -d '\r')"
        if [ -n "$R_LIST" ]; then
            R_N="$(printf '%s\n' "$R_LIST" | grep -c .)"
            if [ "$DRY_RUN" = "1" ]; then
                info "    节点数据  ：将清理 ${R_N} 个 @ ${INV_NODE}:${INV_DATA_PATH}"
            elif ssh_run "$INV_NODE" \
                  "find '${INV_DATA_PATH}' -maxdepth 1 -type f -name '${CSV_PATTERN}' -mtime +${CSV_KEEP_DAYS} ! -name '${R_PAT}' -delete" \
                  >/dev/null 2>&1; then
                info "    节点数据  ：已清理 ${R_N} 个 @ ${INV_NODE}:${INV_DATA_PATH}"
            else
                warn "    节点数据  ：清理失败（不影响巡检结果）@ ${INV_NODE}"
            fi
        else
            info "    节点数据  ：无超过 ${CSV_KEEP_DAYS} 天的 @ ${INV_NODE}"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 14. 汇总
# ---------------------------------------------------------------------------
hr
info "=============== 巡检结束 ==============="
info " 判定结果 : ${VERDICT:-COLLECT_FAIL}$([ -n "$COLLECT_ERR" ] && echo "（${COLLECT_ERR}）")"
info " 样本     : ${TOTAL:-0} 行（正常 ${OK_ROWS:-0} / 异常 ${ERR_ROWS:-0} / 业务失败 ${OTHER_ROWS:-0}）"
info " 数据节点 : ${INV_NODE:-无}"
info " 本地 CSV : ${LOCAL_INV_DATA_FILE_PATH}"
info " 告警动作 : ${ACTION:-无（未达发信条件）}"
if [ -n "$ACTION" ]; then
    case "$ACTION" in
        ALARM|ALARM_REPEAT|RECOVERED|STATUS_OK) info " 邮件正文 : ${HTML_FILE}" ;;
        COLLECT_FAIL)                           info " 邮件正文 : ${HTML_FILE:-无}" ;;
    esac
fi
info " 状态机   : ${ST_STATE} → ${NEW_STATE}（连续异常 ${NEW_CONSEC} 轮）"
info " 日志     : ${RUN_LOG}"
info "========================================"

[ -n "$COLLECT_ERR" ] && exit 2
[ "$MAIL_RC" -ne 0 ] && exit 3
[ "$VERDICT" = "ERROR" ] && exit 1
exit 0

#!/bin/bash
# =============================================================================
#  generateCRMCapacity.sh — A7 CSApp 系统容量评估（GaussDB 100 → HTML → 邮件）
#
#  执行环境 : 10.11.139.85 / pr-k8s01，用户 bservice
#  依赖     : ssh 免密到各库 omm 用户 + 目标机 zsql（/ as SYSDBA）
#             smtp_send_mail.sh（纯 bash SMTP 发信）
#             config.env（RECP_LIST / SMTP 参数 / KEEP_DAYS）
#             bash 4+ / awk / ssh / timeout（目标机）/ zip（缺失回退 tar.gz）
#
#  采集内容（依据《A7 CSApp 容量评估——基础指标采集 SQL》1~4 节；不采 Dealer）:
#    csa 库  C1A 一次扫描同时产出 C11 用户数总览 / C12 STATUS 分布 / C13 SIM_TYPE 分类 / C14 SIM 原始取值分布
#    com 库  E15 eSIM 二维码校验
#            T211/T212 API TPS 总览（分开两条：各接口 / 全量；合并单查 T21 实测报错已回退，待 raw 错误定位）
#            P12 按日分片单条 SQL：分钟桶 + 当日秒级 Top5（物化一次扫描；本地推导 2.2~2.6）
#            T211/T212/T271/T272/T28 与 P12 统一使用 --api-days 窗口（默认近 3 天）
#            T271/T272 订单交叉校验（全渠道 ChangeSupplementOffering 汇总与秒级 Top5）
#            T28  最近 N 天订单数量分布（默认近 3 天；按天 × business_code，窗口与 --api-days 对齐）
#            T29  最近 N 天订单渠道分布（按天 × channel，14 类渠道 + 未知/空）
#            T30  各渠道 TOP10 业务类型（固定当天（数据库 SYSDATE）；按 channel，占比=业务单量/当天该渠道总量）
#    smc 库  S31/S32 Shop 总览与状态分布   O41/O42 Offer 总览与分布
#
#  实例默认（b 节点）：csa=10.11.139.115  com=10.11.139.112  smc=10.11.139.121
#  窗口默认：最近 30 天（右边界 = 今天 00:00:00，左边界 = 右边界 - 30 天）
#  产出目录：${EMAIL_BASE}/${TASKNAME}/（TASKNAME=A7_Zain_CRM_Capacity_Report_<yyyyMMdd>）
#    capacity/capacity_report_<日期>.html   完整评估报告（浏览器打开）
#    capacity/capacity_all.tsv              全部检查项明细（alias \t check \t 字段...）
#    capacity/capacity_<库>.tsv             单库明细
#    capacity/api_derived.tsv               API 2.2~2.6 派生指标
#    capacity/status.tsv                    每库每项采集状态（OK/NODATA/ERROR/FAIL）
#    capacity/raw/                          失败或空结果的原始输出 / FATAL 说明
#    capacity/api_min_com.tsv / api_peak_com.tsv   P12 分片原始明细（不进附件）
#    capacity/timings.tsv                        每条 SQL 的耗时（秒，分片逐条记录）
#    email_body_<日期>.html                 邮件正文
#    ${TASKNAME}.zip                        邮件附件（报告 + 明细，不含 log/ 与秒桶）
#    log/${TASKNAME}.log                    执行日志
#
#  用法
#    ./generateCRMCapacity.sh                # 默认最近 30 天，三库采集，HTML + 发信
#    ./generateCRMCapacity.sh --days 7       # 最近 7 天
#    ./generateCRMCapacity.sh -d 20261130    # 以 20261130 为基准日（右边界=次日 00:00，跨度仍 --days，默认 30；
#                                            #   只要当天加 --days 1）
#    ./generateCRMCapacity.sh -s "2026-11-01 00:00:00" -e "2026-12-01 00:00:00"
#    ./generateCRMCapacity.sh -s 20261101 -e 20261201
#    ./generateCRMCapacity.sh --api-days 3   # com 库 2.1~2.10（T211/T212/T271/T272/T28/T29/T30/P12）统计窗口天数，默认 3；0=跟随主窗口
#    ./generateCRMCapacity.sh --be 101       # BE_ID（默认 101）
#    ./generateCRMCapacity.sh --schema csa,com        # 只采指定库
#    ./generateCRMCapacity.sh --db "csa|10.11.139.114"  # 覆盖某库 IP（可多次）
#    ./generateCRMCapacity.sh -n             # 试运行：只打印窗口/实例/命令，不连库不写文件
#    ./generateCRMCapacity.sh -m             # 只生成报告与打包，不发信
#    ./generateCRMCapacity.sh -p 7           # 历史目录保留 7 天（默认 KEEP_DAYS=3）
#    ./generateCRMCapacity.sh --no-prune     # 不清理历史目录
#    ./generateCRMCapacity.sh --keep-old     # 保留同名任务目录旧文件（默认清空重建）
#    ./generateCRMCapacity.sh --mail-retry 0 # 关闭发信重试（默认最多重试 5 次，间隔 300s）
#    ./generateCRMCapacity.sh -r "a@x.com;b@y.com"   # 覆盖收件人（分号分隔；优先级：-r > 环境变量 RECP_TO > config.env 的 RECP_LIST）
#    ./generateCRMCapacity.sh -h
#
#  退出码 : 0 全部成功 | 1 部分库/检查项失败或无数据 | 2 全部库失败 | 3 邮件发送失败
# =============================================================================

if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi
set -uo pipefail
set +H
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
export LC_ALL=C

# ---------------------------------------------------------------------------
# 0. 配置（都可用环境变量覆盖）
# ---------------------------------------------------------------------------
SELF_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"
SCRIPT_PATH="${SCRIPT_PATH:-/home/bservice/email}"
CONFIG_ENV="${CONFIG_ENV:-}"
if [ -z "$CONFIG_ENV" ]; then
    if [ -r "${BIN_PATH}/config.env" ]; then
        CONFIG_ENV="${BIN_PATH}/config.env"
    elif [ -n "$SELF_DIR" ] && [ -r "${SELF_DIR}/config.env" ]; then
        CONFIG_ENV="${SELF_DIR}/config.env"
    else
        CONFIG_ENV="${BIN_PATH}/config.env"
    fi
fi
CONFIG_ENV_LOADED=0
if [ -r "$CONFIG_ENV" ]; then
    # shellcheck disable=SC1090
    if . "$CONFIG_ENV"; then CONFIG_ENV_LOADED=1; fi
fi

SSH_USER="${SSH_USER:-omm}"
SSH_PORT="${SSH_PORT:-22}"
SSH_OPTS=(-o ConnectTimeout=15 -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR -o ServerAliveInterval=30 -o ServerAliveCountMax=20)
ZSQL_BIN="${ZSQL_BIN:-zsql}"
QUERY_TIMEOUT="${QUERY_TIMEOUT:-1800}"
CONN_CANDIDATES="${CONN_CANDIDATES:-/ as SYSDBA|'/ as SYSDBA'}"
DEFAULT_TARGETS="csa|10.11.139.115;com|10.11.139.112;smc|10.11.139.121"

EMAIL_BASE="${EMAIL_BASE:-$SCRIPT_PATH}"
EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"

BE_ID="${BE_ID:-101}"
WINDOW_DAYS="${WINDOW_DAYS:-30}"
API_DAYS="${API_DAYS:-3}"
WINDOW_DAYS_MAX=92
KEEP_DAYS="${KEEP_DAYS:-3}"
PRUNE_OLD=1
CLEAN_DIR=1
DO_MAIL=1
DRY_RUN=0
MAIL_RETRY_MAX="${MAIL_RETRY_MAX:-5}"
MAIL_RETRY_INTERVAL="${MAIL_RETRY_INTERVAL:-300}"
LOCK_FILE="/tmp/generateCRMCapacity.lock"
DDATE="$(date +%Y%m%d)"
DDATE_ARG=0
START_RAW=""
END_RAW=""
BE_ID_SET=0
SCHEMA_SEL=""
DB_OVERRIDE=""
RECP_ARG=""
PRUNE_PATTERN='A7_Zain_CRM_Capacity_Report_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'

# ---------------------------------------------------------------------------
# 1. 基础函数
# ---------------------------------------------------------------------------
MKLOG=0
LOG_FILE=""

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
die()  { err "$*"; echo "中止：$*" >&2; exit 2; }

hr() { printf '%s\n' "------------------------------------------------------------"; }

hsize() {
    local n="${1:-0}" t
    if   [ "$n" -lt 1024 ];    then printf '%s B' "$n"
    elif [ "$n" -lt 1048576 ]; then printf '%s KB' "$(( (n + 512) / 1024 ))"
    else
        t=$(( (n * 10 + 524288) / 1048576 ))
        printf '%s.%s MB' "$((t / 10))" "$((t % 10))"
    fi
}

usage() {
    awk 'NR>1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next } else { exit } }' "$0"
    exit 0
}

find_helper() {
    local name="$1" d
    for d in "$BIN_PATH" "$SCRIPT_PATH" "$SELF_DIR"; do
        [ -n "$d" ] && [ -f "${d}/${name}" ] && { printf '%s' "${d}/${name}"; return 0; }
    done
    return 1
}

# 解析并归一化时间：接受 yyyyMMdd / "YYYY-MM-DD" / "YYYY-MM-DD HH:MM:SS"；输出 "YYYY-MM-DD HH:MM:SS"
norm_ts() {
    local v="$1" ts
    case "$v" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
            v="${v:0:4}-${v:4:2}-${v:6:2}" ;;
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9])
            ;;
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\ [0-9][0-9]:[0-9][0-9]:[0-9][0-9])
            ;;
        *) return 1 ;;
    esac
    ts="$(date -d "$v" +%s 2>/dev/null)" || return 1
    date -d "@$ts" '+%Y-%m-%d %H:%M:%S'
}

chk_name() {
    case "$1" in
        C1A)  echo "用户数/SIM 四项(合并扫描)" ;;
        E15)  echo "eSIM 二维码校验" ;;
        T211) echo "API 各接口总览" ;;
        T212) echo "API 全量合计" ;;
        P12)  echo "API 分钟桶+秒级Top5" ;;
        T271) echo "订单交叉校验-汇总" ;;
        T272) echo "订单秒级峰值 Top5" ;;
        T28)  echo "最近 ${API_SPAN_DAYS} 天订单数量分布" ;;
        T29)  echo "最近 ${API_SPAN_DAYS} 天订单渠道分布" ;;
        T30)  echo "各渠道 TOP10 业务类型" ;;
        S31)  echo "Shop 总览" ;;
        S32)  echo "Shop 状态分布" ;;
        O41)  echo "Offer 总览" ;;
        O42)  echo "Offer 分布" ;;
        *)    echo "$1" ;;
    esac
}

# 库别名 → 检查项
checks_for_alias() {
    case "$1" in
        csa) echo "C1A" ;;
        com) echo "E15 T211 T212 T271 T272 T28 T29 T30 P12" ;;
        smc) echo "S31 S32 O41 O42" ;;
        *)   return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# 2. 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -d|--date)
            [ $# -ge 2 ] || die "$1 需要一个日期参数（yyyyMMdd）"
            case "$2" in
                [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) DDATE="$2" ;;
                *) die "日期格式错误：'$2'，应为 yyyyMMdd" ;;
            esac
            date -d "${DDATE:0:4}-${DDATE:4:2}-${DDATE:6:2}" +%Y%m%d >/dev/null 2>&1 \
                || die "不是有效日期：$DDATE"
            DDATE_ARG=1; shift 2 ;;
        -s|--start)
            [ $# -ge 2 ] || die "$1 需要开始时间参数"
            START_RAW="$2"; shift 2 ;;
        -e|--end)
            [ $# -ge 2 ] || die "$1 需要结束时间参数"
            END_RAW="$2"; shift 2 ;;
        --days)
            [ $# -ge 2 ] || die "$1 需要天数"
            case "$2" in ''|*[!0-9]*) die "--days 必须是数字：'$2'" ;; esac
            [ "$2" -ge 1 ] 2>/dev/null || die "--days 必须 >= 1"
            [ "$2" -le "$WINDOW_DAYS_MAX" ] 2>/dev/null || die "--days 上限 ${WINDOW_DAYS_MAX}，收到：$2"
            WINDOW_DAYS="$2"; shift 2 ;;
        --api-days|--api-window-days)
            [ $# -ge 2 ] || die "$1 需要天数（默认 3；0=跟随主窗口）"
            case "$2" in ''|*[!0-9]*) die "--api-days 必须是数字：'$2'" ;; esac
            [ "$2" -le "$WINDOW_DAYS_MAX" ] 2>/dev/null || die "--api-days 上限 ${WINDOW_DAYS_MAX}，收到：$2"
            API_DAYS="$2"; shift 2 ;;
        --be)
            [ $# -ge 2 ] || die "$1 需要 BE_ID 参数"
            case "$2" in ''|*[!0-9]*) die "--be 必须是数字：'$2'" ;; esac
            BE_ID="$2"; BE_ID_SET=1; shift 2 ;;
        --schema)
            [ $# -ge 2 ] || die "$1 需要库列表（如 csa,com）"
            SCHEMA_SEL="$2"; shift 2 ;;
        --db)
            [ $# -ge 2 ] || die "$1 需要 \"别名|IP\" 参数"
            DB_OVERRIDE="${DB_OVERRIDE}${DB_OVERRIDE:+;}${2}"; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -m|--no-mail) DO_MAIL=0; shift ;;
        -p|--prune-old)
            [ $# -ge 2 ] || die "$1 需要保留天数"
            case "$2" in ''|*[!0-9]*) die "-p 必须是数字：'$2'" ;; esac
            KEEP_DAYS="$2"; shift 2 ;;
        --no-prune) PRUNE_OLD=0; shift ;;
        --keep-old) CLEAN_DIR=0; shift ;;
        --mail-retry)
            [ $# -ge 2 ] || die "$1 需要重试次数"
            case "$2" in ''|*[!0-9]*) die "--mail-retry 必须是数字：'$2'" ;; esac
            MAIL_RETRY_MAX="$2"; shift 2 ;;
        --mail-retry-interval)
            [ $# -ge 2 ] || die "$1 需要秒数"
            case "$2" in ''|*[!0-9]*) die "--mail-retry-interval 必须是数字：'$2'" ;; esac
            MAIL_RETRY_INTERVAL="$2"; shift 2 ;;
        -r|--recipients)
            [ $# -ge 2 ] || die "$1 需要收件人参数（多个用分号分隔）"
            [ -n "$2" ] || die "$1 收件人不能为空"
            RECP_ARG="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

# ---------------------------------------------------------------------------
# 3. 时间窗口与任务目录
# ---------------------------------------------------------------------------
if [ -n "$END_RAW" ]; then
    WIN_END="$(norm_ts "$END_RAW")" || die "结束时间格式不对：'$END_RAW'（用 YYYY-MM-DD HH:MM:SS 或 yyyyMMdd）"
else
    if [ "$DDATE_ARG" = "1" ]; then
        _d_ts="$(date -d "${DDATE:0:4}-${DDATE:4:2}-${DDATE:6:2}" +%s)" || die "日期非法：$DDATE"
        WIN_END="$(date -d "@$((_d_ts + 86400))" '+%Y-%m-%d %H:%M:%S')"
    else
        WIN_END="$(date -d "$(date +%F)" '+%Y-%m-%d 00:00:00')"
    fi
fi
END_TS="$(date -d "$WIN_END" +%s)" || die "结束时间解析失败：$WIN_END"

if [ -n "$START_RAW" ]; then
    WIN_START="$(norm_ts "$START_RAW")" || die "开始时间格式不对：'$START_RAW'"
else
    WIN_START="$(date -d "@$((END_TS - WINDOW_DAYS * 86400))" '+%Y-%m-%d %H:%M:%S')"
fi
START_TS="$(date -d "$WIN_START" +%s)" || die "开始时间解析失败：$WIN_START"
WINSEC=$((END_TS - START_TS))
[ "$WINSEC" -gt 0 ] || die "窗口非法：开始 ${WIN_START} 必须早于结束 ${WIN_END}"
SPAN_DAYS=$(( (WINSEC + 86399) / 86400 ))
[ "$SPAN_DAYS" -le "$WINDOW_DAYS_MAX" ] || die "窗口跨度过大（${SPAN_DAYS} 天 > ${WINDOW_DAYS_MAX}），拒绝执行"
[ "$SPAN_DAYS" -gt 40 ] && echo "警告：窗口跨度 ${SPAN_DAYS} 天较大，API 秒桶明细输出会明显变慢" >&2
WINDOW_DESC="${SPAN_DAYS} 天"
if [ "$API_DAYS" -gt 0 ] 2>/dev/null; then
    API_START_TS=$((END_TS - API_DAYS * 86400))
    [ "$API_START_TS" -lt "$START_TS" ] && API_START_TS="$START_TS"
else
    API_START_TS="$START_TS"
fi
API_START="$(date -d "@$API_START_TS" '+%Y-%m-%d %H:%M:%S')"
API_SPAN_DAYS=$(( (END_TS - API_START_TS + 86399) / 86400 ))
API_WINSEC=$((END_TS - API_START_TS))
API_WIN_DESC="${API_SPAN_DAYS} 天（${API_START} ~ ${WIN_END}）"
API_RANGE="${API_START} ~ ${WIN_END}"

if [ -z "${TASKNAME:-}" ]; then TASKNAME="A7_Zain_CRM_Capacity_Report_${DDATE}"; fi
if [ -z "${LOCAL_DIR:-}" ]; then LOCAL_DIR="${EMAIL_BASE}/${TASKNAME}"; fi
LOG_DIR="${LOCAL_DIR}/log"
LOG_FILE="${LOG_DIR}/${TASKNAME}.log"
CAP_DIR="${LOCAL_DIR}/capacity"
RAW_DIR="${CAP_DIR}/raw"
REPORT_HTML="${CAP_DIR}/capacity_report_${DDATE}.html"
EMAIL_CONTENT="${LOCAL_DIR}/email_body_${DDATE}.html"
EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"
EMAIL_LOGPATH="${LOG_DIR}"
export DDATE TASKNAME LOCAL_DIR LOG_DIR LOG_FILE CAP_DIR RAW_DIR
export EMAIL_TITLE EMAIL_CONTENT EMAIL_ATTACHMENT EMAIL_LOGPATH
export WIN_START WIN_END BE_ID WINSEC API_START API_WIN_DESC API_WINSEC API_RANGE

# ---------------------------------------------------------------------------
# 4. 收件人（优先级：-r 命令行 > 环境变量 RECP_TO > config.env 的 RECP_LIST）
# ---------------------------------------------------------------------------
if [ "$DO_MAIL" = "1" ] && [ "$DRY_RUN" = "0" ] && [ -z "$RECP_ARG" ]; then
    if [ -z "${RECP_LIST+x}" ]; then
        echo "错误：未从 ${CONFIG_ENV} 读取到 RECP_LIST（收件人清单只在 config.env 中定义）。" >&2
        echo "      请确认配置文件存在且可读，或显式 export RECP_TO=\"a@x.com;b@y.com\"，或 -r \"a@x.com;b@y.com\"。" >&2
        exit 2
    fi
fi
if [ -n "$RECP_ARG" ]; then
    RECP_TO="$RECP_ARG"
elif [ -z "${RECP_TO:-}" ] && [ -n "${RECP_LIST+x}" ]; then
    RECP_TO="$(IFS=';'; printf '%s' "${RECP_LIST[*]:-}")"
fi
RECP_TO="${RECP_TO:-}"
if [ "$DO_MAIL" = "1" ] && [ "$DRY_RUN" = "0" ] && [ -z "$RECP_TO" ]; then
    echo "错误：收件人为空，请检查 ${CONFIG_ENV} 的 RECP_LIST，或显式 export RECP_TO" >&2
    exit 2
fi
RECP_CNT=0
[ -n "$RECP_TO" ] && RECP_CNT=$(( $(printf '%s' "$RECP_TO" | tr -cd ';' | wc -c) + 1 ))
export RECP_TO

# ---------------------------------------------------------------------------
# 5. 目标实例
# ---------------------------------------------------------------------------
RAW_TARGETS="${DB_OVERRIDE:-${GS_DB_TARGETS:-$DEFAULT_TARGETS}}"

ALIAS_ARR=()
IP_ARR=()
IFS=';' read -r -a _T_ARR <<< "$RAW_TARGETS"
for t in ${_T_ARR[@]+"${_T_ARR[@]}"}; do
    [ -n "$t" ] || continue
    a="${t%%|*}"; ip="${t#*|}"
    if [ -z "$a" ] || [ -z "$ip" ] || [ "$a" = "$ip" ]; then
        warn "目标行格式不对，已跳过：'$t'（应为 别名|IP）"
        continue
    fi
    case "$a" in csa|com|smc) ;; *) warn "未知库别名：'$a'（只支持 csa/com/smc），已跳过"; continue ;; esac
    case "$ip" in *[!0-9A-Za-z.:-]*) warn "IP 不合法：'$ip'，已跳过"; continue ;; esac
    dup=0
    for x in ${ALIAS_ARR[@]+"${ALIAS_ARR[@]}"}; do [ "$x" = "$a" ] && dup=1; done
    [ "$dup" = "1" ] && { warn "库别名重复：'$a'，后出现的已忽略"; continue; }
    ALIAS_ARR+=("$a"); IP_ARR+=("$ip")
done

[ "${#ALIAS_ARR[@]}" -gt 0 ] || die "没有可用的采集目标（格式：别名|IP；别名只支持 csa/com/smc）"

if [ -n "$SCHEMA_SEL" ]; then
    KEEP_AL=(); KEEP_IP=(); KEPT=0
    for i in "${!ALIAS_ARR[@]}"; do
        case ",${SCHEMA_SEL}," in
            *",${ALIAS_ARR[$i]},"*) KEEP_AL+=("${ALIAS_ARR[$i]}"); KEEP_IP+=("${IP_ARR[$i]}"); KEPT=$((KEPT + 1)) ;;
        esac
    done
    [ "$KEPT" -gt 0 ] || die "--schema 指定的库都不在目标列表中：$SCHEMA_SEL"
    ALIAS_ARR=("${KEEP_AL[@]}"); IP_ARR=("${KEEP_IP[@]}")
    unset KEEP_AL KEEP_IP KEPT
fi

ALIAS_LIST="${ALIAS_ARR[*]}"
TARGET_DESC=""
for i in "${!ALIAS_ARR[@]}"; do
    TARGET_DESC="${TARGET_DESC}${TARGET_DESC:+ · }${ALIAS_ARR[$i]}=${IP_ARR[$i]}"
done

# ---------------------------------------------------------------------------
# 6. 试运行（不写文件、不占锁、不连库）
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "1" ]; then
    echo "=========================================================="
    echo " generateCRMCapacity.sh — DRY-RUN"
    echo " 观察窗口   : ${WIN_START} ~ ${WIN_END}（${WINDOW_DESC}）"
    echo " API 明细窗 : ${API_WIN_DESC}（全部 com 库指标 2.1~2.8 共用）"
    echo " BE_ID      : ${BE_ID}"
    echo " 任务名     : ${TASKNAME}"
    echo " 输出目录   : ${LOCAL_DIR}"
    echo " 收件人     : ${RECP_CNT:-0} 个（${RECP_TO:-未配置}）"
    echo "----------------------------------------------------------"
    for i in "${!ALIAS_ARR[@]}"; do
        a="${ALIAS_ARR[$i]}"; ip="${IP_ARR[$i]}"
        echo "[$a] ${ip}"
        echo "  检查项 : $(checks_for_alias "$a")"
        for c in $(checks_for_alias "$a"); do
            printf '    - %-5s %s\n' "$c" "$(chk_name "$c")"
        done
        echo "  远端命令: ssh ${SSH_USER}@${ip} \"zsql '/ as SYSDBA' < <sql>\"  (QUERY_TIMEOUT=${QUERY_TIMEOUT}s)"
    done
    echo "=========================================================="
    exit 0
fi

# ---------------------------------------------------------------------------
# 7. 单实例锁 + 目录准备
# ---------------------------------------------------------------------------
if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE" || die "无法创建锁文件：$LOCK_FILE"
    flock -n 9 || die "已有另一个 generateCRMCapacity.sh 实例在运行（锁：$LOCK_FILE）"
fi

is_task_dir() {
    case "${LOCAL_DIR%/}" in
        "${EMAIL_BASE%/}"/${PRUNE_PATTERN}) return 0 ;;
        *) return 1 ;;
    esac
}

ARCHIVE_NOTE=""; CLEAN_NOTE=""
if [ -d "$LOCAL_DIR" ]; then
    if [ -s "$LOG_FILE" ]; then
        ARCH_DIR="${EMAIL_BASE%/}/.prevlog"
        if mkdir -p "$ARCH_DIR" 2>/dev/null \
           && cp -f "$LOG_FILE" "${ARCH_DIR}/${TASKNAME}.$(date +%Y%m%d%H%M%S).log" 2>/dev/null; then
            ARCHIVE_NOTE="上一轮日志已归档：${ARCH_DIR}/${TASKNAME}.<时间戳>.log"
        else
            ARCHIVE_NOTE="[WARN] 上一轮日志归档失败（${ARCH_DIR} 不可写），继续"
        fi
    fi
    if [ "$CLEAN_DIR" = "1" ] && is_task_dir; then
        CLEAN_CNT="$(find "$LOCAL_DIR" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
        if [ "${CLEAN_CNT:-0}" -gt 0 ]; then
            CLEAN_SZ="$(du -sh "$LOCAL_DIR" 2>/dev/null | awk '{print $1}')"
            if find "$LOCAL_DIR" -mindepth 1 -delete 2>/dev/null; then
                CLEAN_NOTE="已清空同名任务目录（${CLEAN_CNT} 项，${CLEAN_SZ:-?}）"
            else
                CLEAN_NOTE="[WARN] 任务目录清空未完全成功，检查属主：${LOCAL_DIR}"
            fi
        fi
    elif [ "$CLEAN_DIR" = "0" ]; then
        CLEAN_NOTE="--keep-old：保留同名目录的历史文件"
    fi
fi

mkdir -p "$LOCAL_DIR" "$LOG_DIR" "$CAP_DIR" "$RAW_DIR" 2>/dev/null \
    || die "目录创建失败：$LOCAL_DIR / $LOG_DIR / $CAP_DIR / $RAW_DIR"
[ -w "$LOCAL_DIR" ] && [ -w "$LOG_DIR" ] && [ -w "$CAP_DIR" ] \
    || die "目录不可写（检查属主）：$LOCAL_DIR"

: > "$LOG_FILE" 2>/dev/null || die "日志文件不可写：$LOG_FILE"
MKLOG=1
[ -n "$ARCHIVE_NOTE" ] && info "$ARCHIVE_NOTE"
[ -n "$CLEAN_NOTE" ]   && info "$CLEAN_NOTE"

info "=========================================================="
info " A7 ZAIN CRM 系统容量评估"
info " 执行主机   : $(hostname) ($(whoami))"
info " 观察窗口   : ${WIN_START} ~ ${WIN_END}（${WINDOW_DESC}）"
info " API 明细窗 : ${API_WIN_DESC}（com 库 2.1~2.8 统一取数窗口）"
info " BE_ID      : ${BE_ID}"
info " 实例范围   : ${TARGET_DESC}"
info " 任务名     : ${TASKNAME}"
info " 输出目录   : ${LOCAL_DIR}"
info " 日志       : ${LOG_FILE}"
info " 配置文件   : ${CONFIG_ENV}$( [ "$CONFIG_ENV_LOADED" = "1" ] && echo "（已加载）" || echo "（未找到，使用脚本内置默认值）" )"
[ "$DO_MAIL" = "1" ] && info " 收件人     : ${RECP_CNT} 个（${RECP_TO}）" || info " 收件人     : -（-m 不发信）"
info "=========================================================="

# ---------------------------------------------------------------------------
# 8. 前置检查
# ---------------------------------------------------------------------------
SMTP_SH=""
if [ "$DO_MAIL" = "1" ]; then
    SMTP_SH="$(find_helper smtp_send_mail.sh)"
    [ -n "$SMTP_SH" ] || die "找不到发信脚本 smtp_send_mail.sh（已查找：${BIN_PATH} / ${SCRIPT_PATH} / ${SELF_DIR}）"
    [ -r "$SMTP_SH" ] || die "发信脚本不可读：$SMTP_SH"
    ok "发信脚本：${SMTP_SH}"
fi

ARCHIVER="zip"
if ! command -v zip >/dev/null 2>&1; then
    ARCHIVER="tar"
    EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.tar.gz"
    export EMAIL_ATTACHMENT
    warn "未找到 zip，改用 tar.gz 打包"
fi
ok "打包工具：${ARCHIVER} -> $(basename "$EMAIL_ATTACHMENT")"

WORK="$(mktemp -d "/tmp/gencap.XXXXXX")" || die "无法创建临时目录"
trap 'rm -rf "$WORK"' EXIT INT TERM

CAP_ALL="${CAP_DIR}/capacity_all.tsv"
STATUS_FILE="${CAP_DIR}/status.tsv"
API_MIN="${CAP_DIR}/api_min_com.tsv"
API_PEAK="${CAP_DIR}/api_peak_com.tsv"
TIMINGS="${CAP_DIR}/timings.tsv"
CSA_RAW="${CAP_DIR}/csa_c1a_raw.tsv"
API_DERIVED="${CAP_DIR}/api_derived.tsv"
: > "$CAP_ALL"; : > "$STATUS_FILE"; : > "$API_MIN"; : > "$API_PEAK"; : > "$API_DERIVED"; : > "$TIMINGS"; : > "$CSA_RAW"

# ---------------------------------------------------------------------------
# 9. SQL 定义（基于附件 SQL；已按 GaussDB 100 文档核对：TO_DATE/TO_CHAR/
#    PERCENTILE_CONT WITHIN GROUP/窗口函数/WITH/ROLLUP 语法）
# ---------------------------------------------------------------------------
SQL_PREAMBLE='SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 32767
SET FEEDBACK OFF
SET TRIMSPOOL ON'

SQL_DT_FMT='YYYY-MM-DD HH24:MI:SS'

gen_sql() {
    case "$1" in

C1A) cat <<SQL
-- 1.x csa 一次扫描：GROUP BY (sim_type_class, status, sim_type 原值)
--     本地 derive_csa.awk 拆分出 C11 总览 / C12 状态分布 / C13 SIM 分类 / C14 原始取值 Top50
SELECT 'C1A|' || sim_type_class || '|' || NVL(REPLACE(status, '|', '/'), '(null)')
    || '|' || NVL(REPLACE(sim_type_clean, '|', '/'), '(null)')
    || '|' || TO_CHAR(COUNT(*))
  FROM (
    SELECT status, sim_type_clean,
           CASE
             WHEN sim_type_clean IS NULL OR sim_type_clean = '' THEN '0_UNKNOWN'
             WHEN UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(sim_type_clean, '-', ''), '_', ''), ' ', ''), '.', ''), '/', '')) IN ('ESIM', 'FREEESIM') THEN '1_ESIM'
             WHEN UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(sim_type_clean, '-', ''), '_', ''), ' ', ''), '.', ''), '/', '')) IN ('SIM', 'USIM', 'FREESIM', 'SIMCARD', 'PHYSICALSIM') THEN '2_PHYSICAL_SIM'
             ELSE '9_OTHER'
           END AS sim_type_class
      FROM (
        SELECT status, TRIM(sim_type) AS sim_type_clean
          FROM IBS_CSA.INF_SUBSCRIBER
         WHERE be_id = ${BE_ID}
      ) s1
  ) t
 GROUP BY sim_type_class, status, sim_type_clean
 ORDER BY 1;
SQL
    ;;

E15) cat <<SQL
-- 1.5 eSIM 二维码校验（仅统计生成过二维码的订阅者，用于核对覆盖率）
SELECT 'E15|' || TO_CHAR(COUNT(DISTINCT subscriber_id))
  FROM IBS_COM.COM_SUBSCRIBER_ESIM_QR
 WHERE status = 'A';
SQL
    ;;

T211) cat <<SQL
-- 2.1 各接口总览：请求量、成功率、24x7 平均 TPS、平均并发、平均/P95 耗时
WITH req AS (
    SELECT service_name,
           CASE WHEN status = 'success' THEN 1 ELSE 0 END AS is_success,
           CASE WHEN regexp_like(cost_milliseconds, '^[0-9]+\$')
                THEN TO_NUMBER(cost_milliseconds) END AS cost_ms
      FROM IBS_COM.API_MESSAGE_LOG
     WHERE service_name IN ('getSubscriberMask','changeSupplementaryOffering')
       AND create_time >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND create_time <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
),
p AS (
    SELECT service_name, is_success, cost_ms,
           PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY cost_ms) OVER (PARTITION BY service_name) AS p95
      FROM req
)
SELECT 'T211|' || NVL(service_name, '-')
    || '|' || TO_CHAR(COUNT(*))
    || '|' || TO_CHAR(NVL(SUM(is_success), 0))
    || '|' || TO_CHAR(ROUND(100.0 * SUM(is_success) / NULLIF(COUNT(*), 0), 2))
    || '|' || TO_CHAR(ROUND(COUNT(*) / NULLIF(${API_WINSEC}, 0), 4))
    || '|' || TO_CHAR(ROUND(NVL(SUM(cost_ms), 0) / 1000.0 / NULLIF(${API_WINSEC}, 0), 3))
    || '|' || TO_CHAR(ROUND(AVG(cost_ms), 1))
    || '|' || TO_CHAR(ROUND(MAX(p95), 1))
  FROM p
 GROUP BY service_name
 ORDER BY service_name;
SQL
    ;;

T212) cat <<SQL
-- 2.1 全量合计（ALL 行）
WITH req AS (
    SELECT service_name,
           CASE WHEN status = 'success' THEN 1 ELSE 0 END AS is_success,
           CASE WHEN regexp_like(cost_milliseconds, '^[0-9]+\$')
                THEN TO_NUMBER(cost_milliseconds) END AS cost_ms
      FROM IBS_COM.API_MESSAGE_LOG
     WHERE service_name IN ('getSubscriberMask','changeSupplementaryOffering')
       AND create_time >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND create_time <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
)
SELECT 'T212|ALL'
    || '|' || TO_CHAR(COUNT(*))
    || '|' || TO_CHAR(NVL(SUM(is_success), 0))
    || '|' || TO_CHAR(ROUND(100.0 * SUM(is_success) / NULLIF(COUNT(*), 0), 2))
    || '|' || TO_CHAR(ROUND(COUNT(*) / NULLIF(${API_WINSEC}, 0), 4))
    || '|' || TO_CHAR(ROUND(NVL(SUM(cost_ms), 0) / 1000.0 / NULLIF(${API_WINSEC}, 0), 3))
    || '|' || TO_CHAR(ROUND(AVG(cost_ms), 1))
    || '|' || TO_CHAR(ROUND(PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY cost_ms), 1))
  FROM req;
SQL
    ;;

T271) cat <<SQL
-- 2.7 订单交叉校验：全渠道 ChangeSupplementOffering 汇总
SELECT 'T271|' || NVL(business_code, '-')
    || '|' || TO_CHAR(COUNT(*))
    || '|' || NVL(TO_CHAR(MIN(create_time), '${SQL_DT_FMT}'), '-')
    || '|' || NVL(TO_CHAR(MAX(create_time), '${SQL_DT_FMT}'), '-')
  FROM IBS_COM.COM_PRODUCT_ORDER
 WHERE business_code = 'ChangeSupplementOffering'
   AND create_time >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
   AND create_time <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
 GROUP BY business_code;
SQL
    ;;

T272) cat <<SQL
-- 2.7 订单交叉校验：秒级峰值 Top5
SELECT 'T272|' || sec_time || '|' || TO_CHAR(cnt)
  FROM (
    SELECT TO_CHAR(create_time, 'YYYY-MM-DD HH24:MI:SS') AS sec_time, COUNT(*) AS cnt
      FROM IBS_COM.COM_PRODUCT_ORDER
     WHERE business_code = 'ChangeSupplementOffering'
       AND create_time >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND create_time <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
     GROUP BY TO_CHAR(create_time, 'YYYY-MM-DD HH24:MI:SS')
  ) t
 ORDER BY cnt DESC, sec_time
 LIMIT 5;
SQL
    ;;

S31) cat <<SQL
-- 3.1 Shop 总览
SELECT 'S31|' || TO_CHAR(COUNT(*))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '1' AND stateflag = '0' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '0' AND stateflag = '0' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN stateflag IS NULL OR stateflag <> '0' THEN 1 ELSE 0 END), 0))
  FROM IBS_SMC.SYS_SHOP;
SQL
    ;;

S32) cat <<SQL
-- 3.2 Shop 状态分布
SELECT 'S32|' || NVL(status, '(null)') || '|' || NVL(stateflag, '(null)') || '|' || TO_CHAR(COUNT(*))
  FROM IBS_SMC.SYS_SHOP
 GROUP BY status, stateflag
 ORDER BY status, stateflag
 LIMIT 200;
SQL
    ;;

O41) cat <<SQL
-- 4.1 Offer 总览（stateflag='0'；实测 be_id 条件命中 0 行，按附件提示去掉该过滤）
SELECT 'O41|' || TO_CHAR(COUNT(*))
    || '|' || TO_CHAR(COUNT(DISTINCT code))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '1' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '0' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '2' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '3' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN is_primary_offer = 'Y' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN is_primary_offer = 'N' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN is_primary_offer IS NULL OR is_primary_offer NOT IN ('Y','N') THEN 1 ELSE 0 END), 0))
  FROM IBS_UPC.CPC_OFFER
 WHERE stateflag = '0';
SQL
    ;;

O42) cat <<SQL
-- 4.2 Offer 分布（状态 / 主附 / 业务类型 / 付款方式）
SELECT 'O42|' || NVL(status, '(null)') || '|' || NVL(is_primary_offer, '(null)')
    || '|' || NVL(REPLACE(business_type, '|', '/'), '(null)')
    || '|' || NVL(REPLACE(payment_mode, '|', '/'), '(null)')
    || '|' || TO_CHAR(COUNT(*))
  FROM IBS_UPC.CPC_OFFER
 WHERE stateflag = '0'
 GROUP BY status, is_primary_offer, business_type, payment_mode
 ORDER BY status, is_primary_offer, business_type, payment_mode
 LIMIT 500;
SQL
    ;;

T28) cat <<SQL
-- 2.8 最近 N 天订单数量分布（默认近 3 天；按天 × business_code，窗口与 --api-days 对齐）
SELECT 'T28|' || TO_CHAR(STAT_DATE, 'YYYY-MM-DD')
    || '|' || TO_CHAR(ALL_ORDERS) || '|' || TO_CHAR(COMPLETED)
    || '|' || TO_CHAR(SUBSCRIBE) || '|' || TO_CHAR(NORMAL_PREPAID)
    || '|' || TO_CHAR(CHANGE_PRIMARY_OFFER) || '|' || TO_CHAR(CHANGE_SUPPLEMENT_OFFER)
    || '|' || TO_CHAR(PREPAY2POSTPAY) || '|' || TO_CHAR(POSTPAY2PREPAY)
    || '|' || TO_CHAR(TRANSFER) || '|' || TO_CHAR(NUMBER_CLAIM)
    || '|' || TO_CHAR(STAY_WITH_US) || '|' || TO_CHAR(CHANGE_SIM)
    || '|' || TO_CHAR(CHANGE_NUMBER) || '|' || TO_CHAR(DEACTIVE)
    || '|' || TO_CHAR(OTHER_BIZ)
    || '|' || NVL(TO_CHAR(SUCCESS_RATE_PCT), '-')
  FROM (
    SELECT TRUNC(o.CREATE_TIME, 'dd') AS STAT_DATE,
           COUNT(*) AS ALL_ORDERS,
           SUM(CASE WHEN o.STATUS = 'completed' THEN 1 ELSE 0 END) AS COMPLETED,
           SUM(CASE WHEN o.BUSINESS_CODE = 'NewInstall'               THEN 1 ELSE 0 END) AS SUBSCRIBE,
           SUM(CASE WHEN o.BUSINESS_CODE = 'SubscribeNormalPrepaid'   THEN 1 ELSE 0 END) AS NORMAL_PREPAID,
           SUM(CASE WHEN o.BUSINESS_CODE = 'ChangePrimaryOffering'    THEN 1 ELSE 0 END) AS CHANGE_PRIMARY_OFFER,
           SUM(CASE WHEN o.BUSINESS_CODE = 'ChangeSupplementOffering' THEN 1 ELSE 0 END) AS CHANGE_SUPPLEMENT_OFFER,
           SUM(CASE WHEN o.BUSINESS_CODE = 'Prepay2Postpay'           THEN 1 ELSE 0 END) AS PREPAY2POSTPAY,
           SUM(CASE WHEN o.BUSINESS_CODE = 'Postpay2Prepay'           THEN 1 ELSE 0 END) AS POSTPAY2PREPAY,
           SUM(CASE WHEN o.BUSINESS_CODE = 'transferSubscriber'       THEN 1 ELSE 0 END) AS TRANSFER,
           SUM(CASE WHEN o.BUSINESS_CODE = 'serviceNumberClaim'       THEN 1 ELSE 0 END) AS NUMBER_CLAIM,
           SUM(CASE WHEN o.BUSINESS_CODE = 'StayWithUs'               THEN 1 ELSE 0 END) AS STAY_WITH_US,
           SUM(CASE WHEN o.BUSINESS_CODE = 'ChangeSIMCard'            THEN 1 ELSE 0 END) AS CHANGE_SIM,
           SUM(CASE WHEN o.BUSINESS_CODE = 'ChangeSubIdentity'        THEN 1 ELSE 0 END) AS CHANGE_NUMBER,
           SUM(CASE WHEN o.BUSINESS_CODE = 'MandatoryDropSubs'        THEN 1 ELSE 0 END) AS DEACTIVE,
           SUM(CASE WHEN o.BUSINESS_CODE NOT IN (
                     'NewInstall', 'SubscribeNormalPrepaid', 'ChangePrimaryOffering',
                     'ChangeSupplementOffering', 'Prepay2Postpay', 'Postpay2Prepay',
                     'transferSubscriber', 'serviceNumberClaim', 'StayWithUs',
                     'ChangeSIMCard', 'ChangeSubIdentity', 'MandatoryDropSubs')
                    THEN 1 ELSE 0 END) AS OTHER_BIZ,
           ROUND(SUM(CASE WHEN o.STATUS = 'completed' THEN 1 ELSE 0 END) * 100.0 / NULLIF(COUNT(*), 0), 2) AS SUCCESS_RATE_PCT
      FROM IBS_COM.COM_PRODUCT_ORDER o
     WHERE o.CREATE_TIME >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND o.CREATE_TIME <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
     GROUP BY TRUNC(o.CREATE_TIME, 'dd')
  ) t
 ORDER BY STAT_DATE;
SQL
    ;;

T29) cat <<SQL
-- 2.9 最近 N 天订单渠道分布（按天 × channel；14 类渠道 + NULL/空值；窗口与 --api-days 对齐）
SELECT 'T29|' || TO_CHAR(STAT_DATE, 'YYYY-MM-DD')
    || '|' || TO_CHAR(TOTAL_ORDERS)
    || '|' || TO_CHAR(VASUSSD) || '|' || TO_CHAR(ATMMW)
    || '|' || TO_CHAR(BUSINESS_HALL) || '|' || TO_CHAR(MTNDEALER)
    || '|' || TO_CHAR(MTNWEBAPP) || '|' || TO_CHAR(WEB)
    || '|' || TO_CHAR(CMS) || '|' || TO_CHAR(MTNCRM)
    || '|' || TO_CHAR(BMH) || '|' || TO_CHAR(IVR)
    || '|' || TO_CHAR(THIRDINTER) || '|' || TO_CHAR(FRAUD)
    || '|' || TO_CHAR(COLLECTION) || '|' || TO_CHAR(UNKNOWN_NULL)
  FROM (
    SELECT TRUNC(o.CREATE_TIME, 'dd') AS STAT_DATE,
           COUNT(*) AS TOTAL_ORDERS,
           SUM(CASE WHEN o.CHANNEL = 'VASUSSD'       THEN 1 ELSE 0 END) AS VASUSSD,
           SUM(CASE WHEN o.CHANNEL = 'ATMMW'         THEN 1 ELSE 0 END) AS ATMMW,
           SUM(CASE WHEN o.CHANNEL = 'Business Hall' THEN 1 ELSE 0 END) AS BUSINESS_HALL,
           SUM(CASE WHEN o.CHANNEL = 'MTNDealer'     THEN 1 ELSE 0 END) AS MTNDEALER,
           SUM(CASE WHEN o.CHANNEL = 'MTNWebAPP'     THEN 1 ELSE 0 END) AS MTNWEBAPP,
           SUM(CASE WHEN o.CHANNEL = 'Web'           THEN 1 ELSE 0 END) AS WEB,
           SUM(CASE WHEN o.CHANNEL = 'CMS'           THEN 1 ELSE 0 END) AS CMS,
           SUM(CASE WHEN o.CHANNEL = 'MTNCRM'        THEN 1 ELSE 0 END) AS MTNCRM,
           SUM(CASE WHEN o.CHANNEL = 'BMH'           THEN 1 ELSE 0 END) AS BMH,
           SUM(CASE WHEN o.CHANNEL = 'IVR'           THEN 1 ELSE 0 END) AS IVR,
           SUM(CASE WHEN o.CHANNEL = 'ThirdInter'    THEN 1 ELSE 0 END) AS THIRDINTER,
           SUM(CASE WHEN o.CHANNEL = 'Fraud'         THEN 1 ELSE 0 END) AS FRAUD,
           SUM(CASE WHEN o.CHANNEL = 'Collection'    THEN 1 ELSE 0 END) AS COLLECTION,
           SUM(CASE WHEN o.CHANNEL IS NULL OR TRIM(o.CHANNEL) = '' THEN 1 ELSE 0 END) AS UNKNOWN_NULL
      FROM IBS_COM.COM_PRODUCT_ORDER o
     WHERE o.CREATE_TIME >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND o.CREATE_TIME <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
     GROUP BY TRUNC(o.CREATE_TIME, 'dd')
  ) t
 ORDER BY STAT_DATE;
SQL
    ;;

T30) cat <<SQL
-- 2.10 各渠道 TOP10 业务类型（当天；按 channel；占比 = 该业务单量 / 当天该渠道总量）
WITH base AS (
    SELECT TRUNC(o.CREATE_TIME, 'dd') AS STAT_DATE,
           NVL(o.CHANNEL, '(NULL)') AS CHANNEL,
           o.BUSINESS_CODE,
           COUNT(*) AS CNT
      FROM IBS_COM.COM_PRODUCT_ORDER o
     WHERE o.CREATE_TIME >= TRUNC(SYSDATE)
       AND o.CREATE_TIME <  TRUNC(SYSDATE) + 1
     GROUP BY TRUNC(o.CREATE_TIME, 'dd'), NVL(o.CHANNEL, '(NULL)'), o.BUSINESS_CODE
),
ranked AS (
    SELECT b.*,
           SUM(CNT) OVER (PARTITION BY STAT_DATE, CHANNEL) AS CH_TOTAL,
           ROW_NUMBER() OVER (PARTITION BY STAT_DATE, CHANNEL ORDER BY CNT DESC, BUSINESS_CODE) AS RN
      FROM base b
)
SELECT 'T30|' || TO_CHAR(STAT_DATE, 'YYYY-MM-DD') || '|' || CHANNEL || '|' || TO_CHAR(CH_TOTAL)
    || '|' || NVL(TOP1, '-') || '|' || NVL(TOP2, '-') || '|' || NVL(TOP3, '-')
    || '|' || NVL(TOP4, '-') || '|' || NVL(TOP5, '-') || '|' || NVL(TOP6, '-')
    || '|' || NVL(TOP7, '-') || '|' || NVL(TOP8, '-') || '|' || NVL(TOP9, '-')
    || '|' || NVL(TOP10, '-')
  FROM (
    SELECT STAT_DATE, CHANNEL, CH_TOTAL,
           MAX(CASE WHEN RN = 1  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP1,
           MAX(CASE WHEN RN = 2  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP2,
           MAX(CASE WHEN RN = 3  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP3,
           MAX(CASE WHEN RN = 4  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP4,
           MAX(CASE WHEN RN = 5  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP5,
           MAX(CASE WHEN RN = 6  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP6,
           MAX(CASE WHEN RN = 7  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP7,
           MAX(CASE WHEN RN = 8  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP8,
           MAX(CASE WHEN RN = 9  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP9,
           MAX(CASE WHEN RN = 10 THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP10
      FROM ranked
     WHERE RN <= 10
     GROUP BY STAT_DATE, CHANNEL, CH_TOTAL
  ) x
 ORDER BY CH_TOTAL DESC, CHANNEL;
SQL
    ;;

    *) return 1 ;;
    esac
}

chk_order() {
    case "$1" in
        C1A|E15|S31) echo 10 ;;
        T211|S32) echo 20 ;;
        T212|O41) echo 30 ;;
        O42) echo 40 ;;
        P12) echo 90 ;;
        T271) echo 95 ;;
        T272) echo 96 ;;
        T28)  echo 97 ;;
        T29)  echo 98 ;;
        T30)  echo 99 ;;
        *) echo 99 ;;
    esac
}

# P12 分片 SQL（按自然日切分，利用 create_time 日分区裁剪，避免长扫描/长聚合）
#   一条 SQL 物化一次扫描（/*+ MATERIALIZE */）同时输出：
#     P1|service|'YYYY-MM-DD HH24:MI'|请求数       （分钟桶 → 2.2/2.4/2.6）
#     P2|service|当日名次|'YYYY-MM-DD HH24:MI:SS'|该秒请求数  （各日 Top5 → 2.3 全局 Top5、2.5 日峰值）
gen_sql_chunk() {
    local c="$1" cs="$2" ce="$3"
    case "$c" in
P12) cat <<SQL
WITH sec AS (
    SELECT /*+ MATERIALIZE */ * FROM (
        SELECT service_name,
               TO_CHAR(create_time, 'YYYY-MM-DD HH24:MI:SS') AS sec_ts,
               COUNT(*) AS cnt
          FROM IBS_COM.API_MESSAGE_LOG
         WHERE service_name IN ('getSubscriberMask','changeSupplementaryOffering')
           AND create_time >= TO_DATE('${cs}', '${SQL_DT_FMT}')
           AND create_time <  TO_DATE('${ce}', '${SQL_DT_FMT}')
         GROUP BY service_name, TO_CHAR(create_time, 'YYYY-MM-DD HH24:MI:SS')
    ) s0
)
SELECT 'P1|' || service_name || '|' || SUBSTR(sec_ts, 1, 16) || '|' || TO_CHAR(SUM(cnt))
  FROM sec
 GROUP BY service_name, SUBSTR(sec_ts, 1, 16)
UNION ALL
SELECT 'P2|' || service_name || '|' || TO_CHAR(rn) || '|' || sec_ts || '|' || TO_CHAR(cnt)
  FROM (
    SELECT service_name, sec_ts, cnt,
           ROW_NUMBER() OVER (PARTITION BY service_name ORDER BY cnt DESC, sec_ts) AS rn
      FROM sec
  ) t
 WHERE rn <= 5
ORDER BY 1;
SQL
    ;;
    esac
}

sql_compress() {
    awk '
        /^[[:space:]]*(--|$)/ { next }
        {
            l = $0
            gsub(/[[:space:]]+/, " ", l)
            sub(/^ /, "", l); sub(/ $/, "", l)
            buf = (buf == "" ? l : buf " " l)
            if (l ~ /;[[:space:]]*$/) { print buf; buf = "" }
        }
        END { if (buf != "") print buf }'
}

# $1=dir $2=文件名(不含.sql) $3=检查项ID $4=SQL 文本
write_sql_file() {
    {
        printf '%s\n' "-- @ID: $3"
        printf '%s\n' "$SQL_PREAMBLE"
        printf '%s\n' "$4" | sql_compress
    } > "$1/$2.sql"
}

# 生成各库 SQL 文件：去注释、压成单行语句；文件前缀决定执行顺序（轻量查询在前，分片在后）
for i in "${!ALIAS_ARR[@]}"; do
    a="${ALIAS_ARR[$i]}"
    d="${WORK}/db_${a}"
    mkdir -p "$d"
    for c in $(checks_for_alias "$a"); do
        case "$c" in P12) continue ;; esac
        if ! SQLTXT="$(gen_sql "$c" 2>/dev/null)" || [ -z "$SQLTXT" ]; then
            warn "[$a] 检查项 ${c} 未定义 SQL，已跳过"
            continue
        fi
        write_sql_file "$d" "$(printf '%s_%s' "$(chk_order "$c")" "$c")" "$c" "$SQLTXT"
    done
    if [ "$a" = "com" ]; then
        cts="$API_START_TS"; cidx=0
        while [ "$cts" -lt "$END_TS" ]; do
            cidx=$((cidx + 1))
            cend=$((cts + 86400)); [ "$cend" -gt "$END_TS" ] && cend="$END_TS"
            cs="$(date -d "@$cts" '+%Y-%m-%d %H:%M:%S')"
            ce="$(date -d "@$cend" '+%Y-%m-%d %H:%M:%S')"
            for c in P12; do
                if SQLTXT="$(gen_sql_chunk "$c" "$cs" "$ce" 2>/dev/null)" && [ -n "$SQLTXT" ]; then
                    write_sql_file "$d" "$(printf '%s_%s_%03d' "$(chk_order "$c")" "$c" "$cidx")" "$c" "$SQLTXT"
                fi
            done
            cts="$cend"
        done
        info "[com] P12 按 API 明细窗口（${API_WIN_DESC}）生成 ${cidx} 个日分片（每片 1 条：分钟桶 + 秒级 Top5）"
    fi
done

# 远端 runner：逐文件执行 zsql，输出用 @@BEGIN/@@END 标记
cat > "${WORK}/runner.sh" <<'RUNNER'
set -u
cd "$RDIR" || exit 9
trap 'cd /tmp; rm -rf "$RDIR" 2>/dev/null' EXIT
for f in *.sql; do
    [ -f "$f" ] || continue
    id="$(sed -n '1s/^-- @ID: //p' "$f")"
    [ -n "$id" ] || id="${f%.sql}"
    t0="$(date +%s)"
    echo "@@BEGIN:${id}@@"
    if [ -n "${TO:-}" ]; then
        ${TO} "${QT}" ${ZSQL} ${CONN} < "$f" 2>&1 | sed 's/\r$//'
    else
        ${ZSQL} ${CONN} < "$f" 2>&1 | sed 's/\r$//'
    fi
    echo "@@END:${id}@@"
    t1="$(date +%s)"
    echo "@@TIME:${id}|$((t1 - t0))@@"
done
RUNNER

# 解析 stream → capacity_all / api_min / api_peak / status / raw 错误（同一检查项的多个分片合并为一行状态）
cat > "${WORK}/parse.awk" <<'AWK'
BEGIN { cur = ""; rows = 0; nbuf = 0; err = ""; FS = "\t"; nord = 0 }
/^@@TIME:/ {
    s = $0
    sub(/^@@TIME:/, "", s); sub(/@@$/, "", s)
    split(s, tp, "|")
    if (tp[1] != "") printf "%s\t%s\t%s\n", alias, tp[1], tp[2] >> timefile
    next
}
function end_block(   s, f, i) {
    if (cur == "") return
    if (!(cur in seen)) { seen[cur] = 1; ord[++nord] = cur }
    blocks[cur]++
    rows_t[cur] += rows
    if (rows == 0) {
        if (err != "") { err_blocks[cur]++; if (errs[cur] == "") errs[cur] = err }
    }
    if (rows == 0 && nbuf > 0) {
        f = rawdir "/" alias "_" cur ".txt"
        for (i = 1; i <= nbuf; i++) print buf[i] > f
        close(f)
    }
    cur = ""; rows = 0; nbuf = 0; err = ""
}
/^@@BEGIN:/ {
    end_block()
    s = $0
    sub(/^@@BEGIN:/, "", s); sub(/@@$/, "", s)
    cur = s
    next
}
/^@@END:/ { end_block(); next }
{
    if (cur == "") next
    s = $0
    sub(/^[ \t]+/, "", s)
    if (cur == "C1A") {
        line = s
        gsub(/\|/, "\t", line)
        sub(/[ \t]+$/, "", line)
        print alias "\t" line >> csafile
        rows++
        next
    }
    if (cur == "P12") {
        if (index(s, "P1|") == 1) {
            line = s
            gsub(/\|/, "\t", line)
            sub(/^P1\t/, "", line); sub(/[ \t]+$/, "", line)
            if (line != "") print line >> minfile
            rows++
            next
        }
        if (index(s, "P2|") == 1) {
            line = s
            gsub(/\|/, "\t", line)
            sub(/^P2\t/, "", line); sub(/[ \t]+$/, "", line)
            if (line != "") print line >> peakfile
            rows++
            next
        }
    }
    if (index(s, cur "|") == 1) {
        line = s
        gsub(/\|/, "\t", line)
        sub(/[ \t]+$/, "", line)
        print alias "\t" line >> capfile
        rows++
        next
    }
    if (nbuf < 200) { nbuf++; buf[nbuf] = s }
    if (err == "" && s ~ /GS-[0-9][0-9][0-9][0-9][0-9]|ORA-[0-9][0-9][0-9][0-9][0-9]|ERROR|错误|does not exist|not exist|不存在|超时|timeout/) {
        err = substr(s, 1, 180)
    }
}
END {
    end_block()
    for (i = 1; i <= nord; i++) {
        k = ord[i]
        if (rows_t[k] > 0) st = (err_blocks[k] > 0) ? "PARTIAL" : "OK"
        else if (errs[k] != "") st = "ERROR"
        else st = "NODATA"
        e = errs[k]; gsub(/\t/, " ", e)
        printf "%s\t%s\t%s\t%d\t%s\n", alias, k, st, rows_t[k], e >> statusfile
    }
}
AWK

# ---------------------------------------------------------------------------
# 10. 远端执行
# ---------------------------------------------------------------------------
run_one_db() {
    local alias="$1" ip="$2" rdir rdir_local
    local rzsql out cand conn conn_send to rc=0

    if ! ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" true >/dev/null 2>&1; then
        err "    [${alias}] ssh 不通：${SSH_USER}@${ip}"
        printf 'ssh 互通失败：%s@%s\n' "${SSH_USER}" "${ip}" > "${RAW_DIR}/${alias}_FATAL.txt"
        return 1
    fi

    case "$ZSQL_BIN" in
        /*) rzsql="$ZSQL_BIN" ;;
        *)  rzsql="$(ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
                      "bash -lc 'command -v ${ZSQL_BIN} 2>/dev/null'" 2>/dev/null \
                      | tr -d '\r' | grep -E '^/' | head -1)" ;;
    esac
    if [ -z "$rzsql" ]; then
        err "    [${alias}] 目标机找不到 ${ZSQL_BIN}"
        printf '目标机找不到 zsql：%s（可用 ZSQL_BIN=/opt/gaussdb/app/bin/zsql 指定）\n' "${ZSQL_BIN}" > "${RAW_DIR}/${alias}_FATAL.txt"
        return 1
    fi

    conn=""
    local IFS_SAVE="$IFS"
    local -a _CANDS
    IFS='|' read -r -a _CANDS <<< "$CONN_CANDIDATES"
    for cand in "${_CANDS[@]}"; do
        out="$(printf '%s\n' "SELECT 'PROBE|' || TO_CHAR(COUNT(*)) FROM DV_SESSIONS;" \
                | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" "${rzsql} ${cand}" 2>&1 | tr -d '\r')"
        if printf '%s\n' "$out" | grep -q 'PROBE|'; then conn="$cand"; break; fi
        if printf '%s\n' "$out" | grep -qiE 'GS-00332|uds connection|Connection refused|errno: *111'; then
            err "    [${alias}] 实例连不上（UDS 本地 socket 被拒绝）"
            printf '实例未服务（errno 111）：请确认进程与 socket\n' > "${RAW_DIR}/${alias}_FATAL.txt"
            IFS="$IFS_SAVE"; unset _CANDS
            return 1
        fi
    done
    IFS="$IFS_SAVE"
    unset _CANDS
    if [ -z "$conn" ]; then
        err "    [${alias}] zsql 登录失败（SYSDBA 尝试均不通）"
        printf 'zsql / as SYSDBA 登录失败：%s\n' "$(printf '%s' "$out" | head -1)" > "${RAW_DIR}/${alias}_FATAL.txt"
        return 1
    fi
    conn_send="${conn//\'/}"

    rdir="/tmp/gencap_${alias}_$$"
    rdir_local="${WORK}/db_${alias}"
    if ! tar cf - -C "$rdir_local" . 2>/dev/null \
        | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
          "rm -rf '${rdir}'; mkdir -p '${rdir}' && tar xf - -C '${rdir}'" 2>/dev/null; then
        err "    [${alias}] SQL 包上传失败"
        printf 'SQL 包上传失败：%s\n' "${rdir}" > "${RAW_DIR}/${alias}_FATAL.txt"
        return 1
    fi

    to=""
    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" 'command -v timeout >/dev/null 2>&1' 2>/dev/null \
        && to="timeout"

    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
        "RDIR='${rdir}' ZSQL='${rzsql}' CONN=\"${conn_send}\" QT='${QUERY_TIMEOUT}' TO='${to}' bash -s" \
        < "${WORK}/runner.sh" > "${RAW_DIR}/${alias}.stream" 2>> "$LOG_FILE"
    rc=$?

    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" "rm -rf '${rdir}'" >/dev/null 2>&1 || true
    return "$rc"
}

parse_one_db() {
    local alias="$1"
    local stream="${RAW_DIR}/${alias}.stream"
    local checks="$2" rc_note="${3:-}" have_reason=""

    if ! grep -q '^@@BEGIN:' "$stream" 2>/dev/null; then
        have_reason="$(head -1 "${RAW_DIR}/${alias}_FATAL.txt" 2>/dev/null | tr -d '\t' | cut -c1-180)"
        [ -n "$have_reason" ] || have_reason="采集无输出（ssh/zsql 执行异常${rc_note:+，$rc_note}）"
        for c in $checks; do
            printf '%s\t%s\tFAIL\t0\t%s\n' "$alias" "$c" "$have_reason" >> "$STATUS_FILE"
        done
        return 1
    fi

    awk -v alias="$alias" -v capfile="$CAP_ALL" -v minfile="$API_MIN" -v peakfile="$API_PEAK" \
        -v statusfile="$STATUS_FILE" -v rawdir="$RAW_DIR" -v timefile="$TIMINGS" -v csafile="$CSA_RAW" \
        -f "${WORK}/parse.awk" "$stream" 2>/dev/null

    # 会话中途断开时，后面的检查项不会留下状态行：逐项补 FAIL，并在报告里显示原因
    local c miss=0
    for c in $checks; do
        if ! awk -F'\t' -v a="$alias" -v c="$c" '$1 == a && $2 == c { f = 1 } END { exit !f }' "$STATUS_FILE" 2>/dev/null; then
            printf '%s\t%s\tFAIL\t0\t%s\n' "$alias" "$c" "未执行：采集会话中断${rc_note:+（$rc_note）}" >> "$STATUS_FILE"
            miss=$((miss + 1))
        fi
    done
    if [ "$miss" -gt 0 ]; then
        warn "    [$alias] 有 ${miss} 个检查项未执行（采集会话中断）"
        return 1
    fi
    return 0
}

SUCCESS_DB=0
FAIL_DB=0
FAIL_LIST=""
PIDS=()

# 三库并行采集：csa/com/smc 分别跑在各自数据库主机上，互不影响；
# 各子进程只向共享文件追加行（append 模式），状态按 alias 过滤，互不干扰。
for i in "${!ALIAS_ARR[@]}"; do
    a="${ALIAS_ARR[$i]}"; ip="${IP_ARR[$i]}"
    (
        checks="$(checks_for_alias "$a")"
        info ">>> [$a] 开始采集：${ip}（检查项：${checks}）"
        printf '\n===== BEGIN %s %s %s =====\n' "$a" "$ip" "$(date '+%Y-%m-%d %H:%M:%S')" >> "$LOG_FILE"
        T0=$(date +%s)
        run_one_db "$a" "$ip"
        RC=$?
        COST=$(( $(date +%s) - T0 ))
        printf '===== END %s rc=%s cost=%ss =====\n' "$a" "$RC" "$COST" >> "$LOG_FILE"
        info "    [$a] 采集进程结束：rc=${RC}，耗时 ${COST}s"

        parse_one_db "$a" "$checks" "rc=${RC}"
        PARSE_RC=$?
        AF_CHK="$(awk -F'\t' -v a="$a" '$1 == a && ($3 == "ERROR" || $3 == "FAIL") { n++ } END { print n + 0 }' "$STATUS_FILE" 2>/dev/null)"
        AF_CHK="${AF_CHK:-0}"
        if [ "$PARSE_RC" -eq 0 ] && [ "$AF_CHK" -eq 0 ] && [ "$RC" -eq 0 ]; then
            echo "OK" > "${RAW_DIR}/_result_${a}.flag"
            ok "    [$a] 数据解析完成"
        else
            echo "FAIL" > "${RAW_DIR}/_result_${a}.flag"
            warn "    [$a] 采集不完整（rc=${RC}，失败检查项 ${AF_CHK} 个，详见 status.tsv / raw）"
        fi
        if [ -s "${RAW_DIR}/${a}.stream" ] && [ "$RC" -eq 0 ] && [ "$AF_CHK" -eq 0 ]; then
            rm -f "${RAW_DIR}/${a}.stream"
        fi
    ) &
    PIDS+=("$!")
done

for pid in "${PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
done

for i in "${!ALIAS_ARR[@]}"; do
    a="${ALIAS_ARR[$i]}"
    if [ "$(cat "${RAW_DIR}/_result_${a}.flag" 2>/dev/null)" = "OK" ]; then
        SUCCESS_DB=$((SUCCESS_DB + 1))
    else
        FAIL_DB=$((FAIL_DB + 1))
        FAIL_LIST="${FAIL_LIST}${FAIL_LIST:+ }$a"
    fi
    rm -f "${RAW_DIR}/_result_${a}.flag"
done

# ---------------------------------------------------------------------------
# 10b. 各 SQL 耗时汇总（写入日志，便于定位慢查询）
# ---------------------------------------------------------------------------
if [ -s "$TIMINGS" ]; then
    info "--- 各 SQL 耗时（按 库·检查项 汇总）---"
    awk -F'\t' '{ k=$1 " " $2; s[k]+=$3; n[k]++ } END { for (k in s) printf "%s\t%.0f\t%d\n", k, s[k], n[k] }' "$TIMINGS" \
        | sort -t "$(printf '\t')" -k2,2nr | while IFS=$'\t' read -r ka secs cnts; do
            [ -n "$ka" ] && info "    ${ka}：${secs}s（${cnts} 条）"
        done
fi

# ---------------------------------------------------------------------------
# 10c. csa C1A 本地拆表 → C11/C12/C13/C14（追加进 capacity_all.tsv）
# ---------------------------------------------------------------------------
if [ -s "$CSA_RAW" ]; then
    cat > "${WORK}/derive_csa.awk" <<'AWK'
BEGIN { FS = "\t" }
function bubble(a, n,   i, j, t) {
    for (i = 1; i < n; i++) for (j = i + 1; j <= n; j++) if (a[j] + 0 < a[i] + 0) { t = a[i]; a[i] = a[j]; a[j] = t }
}
function sortstr(a, n,   i, j, t) {
    for (i = 1; i < n; i++) for (j = i + 1; j <= n; j++) if (a[j] < a[i]) { t = a[i]; a[i] = a[j]; a[j] = t }
}
NF >= 6 {
    al = $1; cls = $3; st = $4; raw = $5; c = $6 + 0
    if (al == "" || cls == "") next
    TOT[al] += c
    ST[al, st] += c
    CS[al, cls, st] += c
    RAW[al, raw] += c
    if (!((al, cls) in CLS_SEEN)) { CLS_SEEN[al, cls] = 1; CLS_ORD[al, ++NCLS[al]] = cls }
    if (!((al, raw) in RAW_SEEN)) { RAW_SEEN[al, raw] = 1; RAW_ORD[al, ++NRAW[al]] = raw }
    if (!(al in SEEN_AL)) { SEEN_AL[al] = 1; AL_ORD[++NAL] = al }
}
END {
    for (ai = 1; ai <= NAL; ai++) {
        al = AL_ORD[ai]
        # C12 状态分布
        n = 0
        for (k in ST) { split(k, p, SUBSEP); if (p[1] == al) ks[++n] = p[2] }
        sortstr(ks, n)
        s1 = s2 = s3 = s4 = s8 = s9 = 0
        valid = 0; nullc = 0
        for (i = 1; i <= n; i++) {
            st = ks[i]; v = ST[al, st] + 0
            if (st == "1") s1 = v; else if (st == "2") s2 = v; else if (st == "3") s3 = v
            else if (st == "4") s4 = v; else if (st == "8") s8 = v; else if (st == "9") s9 = v
            if (st == "(null)") nullc += v
            else if (st != "8" && st != "9") valid += v
        }
        total = TOT[al] + 0
        other = total - s1 - s2 - s3 - s4 - s8 - s9
        inet = s2 + s3 + s4
        printf "%s\tC11\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n", al, total, s1, s2, s3, s4, s8, s9, other, valid, inet
        for (i = 1; i <= n; i++) printf "%s\tC12\t%s\t%d\n", al, ks[i], ST[al, ks[i]] + 0
        # C13 按 class 汇总
        nc = NCLS[al] + 0
        for (i = 1; i <= nc; i++) ck[i] = CLS_ORD[al, i]
        sortstr(ck, nc)
        for (i = 1; i <= nc; i++) {
            cls = ck[i]
            ct = 0; ca = 0; cn = 0; cv = 0
            for (k in CS) {
                split(k, p, SUBSEP)
                if (p[1] != al || p[2] != cls) continue
                st = p[3]; v = CS[al, cls, st] + 0
                ct += v
                if (st == "2") ca += v
                if (st == "2" || st == "3" || st == "4") cn += v
                if (st != "(null)" && st != "8" && st != "9") cv += v
            }
            printf "%s\tC13\t%s\t%d\t%d\t%d\t%d\n", al, cls, ct, ca, cn, cv
        }
        # C14 原始取值 Top50（按数量降序，同数量按值升序）
        nr = NRAW[al] + 0
        for (i = 1; i <= nr; i++) { rv[i] = RAW_ORD[al, i]; rc[i] = RAW[al, RAW_ORD[al, i]] + 0 }
        for (i = 1; i < nr; i++)
            for (j = i + 1; j <= nr; j++)
                if (rc[j] > rc[i] || (rc[j] == rc[i] && rv[j] < rv[i])) {
                    t = rc[i]; rc[i] = rc[j]; rc[j] = t
                    t = rv[i]; rv[i] = rv[j]; rv[j] = t
                }
        lim = (nr > 50 ? 50 : nr)
        for (i = 1; i <= lim; i++) printf "%s\tC14\t%s\t%d\n", al, rv[i], rc[i]
    }
}
AWK
    LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k3,3 -k4,4 -k5,5 "$CSA_RAW" -o "$CSA_RAW" 2>/dev/null || true
    awk -f "${WORK}/derive_csa.awk" "$CSA_RAW" >> "$CAP_ALL" 2>> "$LOG_FILE"
    ok "csa 拆分产出：C11/C12/C13/C14（$(awk -F'\t' '$2 ~ /^C1[1-4]$/ { n++ } END { print n + 0 }' "$CAP_ALL" 2>/dev/null) 行）"
else
    warn "未采集到 csa C1A 原始分组，1.1~1.4 将显示无数据"
fi

# ---------------------------------------------------------------------------
# 11. API 2.2~2.6 派生（本地流式计算秒桶）
# ---------------------------------------------------------------------------
cat > "${WORK}/derive_api.awk" <<'AWK'
# 输入1（min）：service \t 'YYYY-MM-DD HH24:MI' \t 请求数
# 输入2（peak）：service \t 当日名次 \t 'YYYY-MM-DD HH24:MI:SS' \t 请求数
function add_svc(svc) {
    if (!(svc in SVC_SEEN)) { SVC_SEEN[svc] = 1; SVC_ORD[++NS] = svc }
}
function top_add(svc, sec, n,   i, j) {
    for (i = 1; i <= 5; i++) {
        if (tcnt[svc, i] == "" || n > tcnt[svc, i] + 0 || (n == tcnt[svc, i] + 0 && sec < tsec[svc, i])) {
            for (j = 5; j > i; j--) { tcnt[svc, j] = tcnt[svc, j-1]; tsec[svc, j] = tsec[svc, j-1] }
            tcnt[svc, i] = n; tsec[svc, i] = sec
            return
        }
    }
}
function bubble(a, n,   i, j, t) {
    for (i = 1; i < n; i++)
        for (j = i + 1; j <= n; j++)
            if (a[j] + 0 < a[i] + 0) { t = a[i]; a[i] = a[j]; a[j] = t }
}
function pct(a, n, p,   r, lo, frac) {
    if (n <= 0) return 0
    r = 1 + p * (n - 1); lo = int(r); frac = r - lo
    if (lo >= n) return a[n] + 0
    return a[lo] + frac * (a[lo+1] - a[lo])
}
function flush(svc,   k, p, i, d, hh, h2, bd, nd, np, sdp, sreq, maxp, av, n, pk, hcnt) {
    # 2.2 忙时（08~19）平均 TPS
    bd = 0
    for (k in busy_day) { split(k, p, SUBSEP); if (p[1] == svc) bd++ }
    av = (bd > 0) ? busy_req[svc] / (bd * 12 * 3600) : 0
    printf "%s\tT22\t%s\t%d\t%d\t%.4f\n", alias, svc, busy_req[svc] + 0, bd, av
    # 2.3 秒级峰值 Top5（合并各日 Top5 候选）
    for (i = 1; i <= 5; i++) {
        if (tcnt[svc, i] == "") break
        printf "%s\tT23\t%s\t%d\t%s\t%d\n", alias, svc, i, tsec[svc, i], tcnt[svc, i] + 0
    }
    # 2.4 1 分钟平滑峰值
    printf "%s\tT24\t%s\t%d\t%.3f\n", alias, svc, min_peak[svc] + 0, (min_peak[svc] + 0) / 60.0
    # 2.5 日峰值分布
    nd = 0; np = 0; sdp = 0; sreq = 0; maxp = 0; n = 0
    for (k in day_any) {
        split(k, p, SUBSEP)
        if (p[1] != svc) continue
        nd++
        d = p[2]
        sreq += day_req[svc, d] + 0
        if ((svc, d) in day_peak) {
            pk = day_peak[svc, d] + 0
            np++; pkv[++n] = pk; sdp += pk
            if (pk > maxp) maxp = pk
        }
    }
    if (np > 0) {
        bubble(pkv, n)
        printf "%s\tT25\t%s\t%d\t%.2f\t%.2f\t%.2f\t%d\t%.0f\n", alias, svc, nd, sdp / np, pct(pkv, n, 0.50), pct(pkv, n, 0.95), maxp, (nd > 0 ? sreq / nd : 0)
    }
    delete pkv
    # 2.6 24 小时分布
    delete hcnt
    for (k in hour_day) { split(k, p, SUBSEP); if (p[1] == svc) hcnt[p[2]]++ }
    for (hh = 0; hh < 24; hh++) {
        h2 = sprintf("%02d", hh)
        if (hour_req[svc, h2] > 0)
            printf "%s\tT26\t%s\t%s\t%d\t%.4f\n", alias, svc, h2, hour_req[svc, h2], hour_req[svc, h2] / (hcnt[h2] * 3600)
    }
}
BEGIN { FS = "\t"; NS = 0; pkv_cnt = 0 }
FNR == 1 { mode = (FILENAME ~ /peak/) ? "peak" : "min" }
mode == "min" && NF >= 3 {
    svc = $1; add_svc(svc)
    d = substr($2, 1, 10); h = substr($2, 12, 2); n = $3 + 0
    day_req[svc, d] += n
    day_any[svc, d] = 1
    if (n > min_peak[svc]) min_peak[svc] = n
    hour_req[svc, h] += n
    hour_day[svc, h, d] = 1
    if (h >= "08" && h <= "19") { busy_req[svc] += n; busy_day[svc, d] = 1 }
}
mode == "peak" && NF >= 4 {
    svc = $1; add_svc(svc)
    n = $4 + 0; sec = $3; d = substr(sec, 1, 10)
    top_add(svc, sec, n)
    if (!((svc, d) in day_peak) || n > day_peak[svc, d]) day_peak[svc, d] = n
}
END { for (i = 1; i <= NS; i++) flush(SVC_ORD[i]) }
AWK

if [ -s "$API_MIN" ] || [ -s "$API_PEAK" ]; then
    info "--- 计算 API 派生指标（2.2~2.6）---"
    TAB="$(printf '\t')"
    [ -s "$API_MIN" ]  && LC_ALL=C sort -t "$TAB" -k1,1 -k2,2 "$API_MIN"  -o "$API_MIN"  2>/dev/null || true
    [ -s "$API_PEAK" ] && LC_ALL=C sort -t "$TAB" -k1,1 -k3,3 "$API_PEAK" -o "$API_PEAK" 2>/dev/null || true
    awk -v alias="com" -f "${WORK}/derive_api.awk" "$API_MIN" "$API_PEAK" > "$API_DERIVED" 2>> "$LOG_FILE"
    ok "API 派生指标：$(wc -l < "$API_DERIVED" | tr -d ' ') 行"
else
    warn "未采集到 API 分钟桶/秒级峰值明细（com 库未采或窗口内无请求），2.2~2.6 将显示无数据"
fi

# ---------------------------------------------------------------------------
# 12. 渲染 HTML 报告与邮件正文
# ---------------------------------------------------------------------------
cat > "${WORK}/render.awk" <<'AWK'
# ---------- helpers ----------
function htmlesc(s) {
    s = s ""
    gsub(/&/, "\\&amp;", s)
    gsub(/</, "\\&lt;", s)
    gsub(/>/, "\\&gt;", s)
    gsub(/"/, "\\&quot;", s)
    return s
}
function val_or_dash(v) { return (v == "" ? "-" : v) }
function parent_check(check) {
    if (check == "C11" || check == "C12" || check == "C13" || check == "C14") return "C1A"
    return check
}
function empty_msg(check,   pc, i, al, e) {
    pc = parent_check(check)
    for (i = 1; i <= NA; i++) {
        al = AL[i]
        e = ERR[pc, al]
        if (e != "") return "未取到数据：" e
        if (ST[pc, al] == "FAIL") return "采集失败（ssh/zsql 异常，详见 status.tsv）"
        if (ST[pc, al] == "ERROR") return "SQL 执行报错（详见 capacity/raw/" al "_" pc ".txt）"
    }
    return "本次查询未返回数据行（可能窗口内无符合条件记录，或字段/权限不匹配）"
}
function has_data(check,   i) {
    for (i = 1; i <= NA; i++) if (TXT[check, AL[i]] != "") return 1
    return 0
}
function table(check, headers, show_alias,   i, j, r, n, nc, al, rows, cols, hdr, nh) {
    if (!has_data(check)) {
        printf "<div class=\"empty\">%s</div>\n", htmlesc(empty_msg(check))
        return
    }
    print "<div class=\"tbl-wrap\"><table><thead><tr>"
    if (show_alias) printf "<th>实例</th>"
    nh = split(headers, hdr, "|")
    for (j = 1; j <= nh; j++) printf "<th>%s</th>", htmlesc(hdr[j])
    print "</tr></thead><tbody>"
    for (i = 1; i <= NA; i++) {
        al = AL[i]
        if (TXT[check, al] == "") continue
        n = split(TXT[check, al], rows, "\n")
        for (r = 1; r <= n; r++) {
            if (rows[r] == "") continue
            nc = split(rows[r], cols, "\t")
            printf "<tr>"
            if (show_alias) printf "<td class=\"al\">%s</td>", htmlesc(al)
            for (j = 1; j <= nc; j++) printf "<td>%s</td>", htmlesc(cols[j])
            printf "</tr>\n"
        }
    }
    print "</tbody></table></div>"
}
function h2(t) { printf "<h2>%s</h2>\n", htmlesc(t) }
function h3(t) { printf "<h3>%s</h3>\n", htmlesc(t) }
function card(label, v, unit, subtxt) {
    if (v == "") v = "-"
    printf "<div class=\"card\"><div class=\"k\">%s</div><div class=\"v\">%s%s</div>", htmlesc(label), htmlesc(v), (unit != "" && v != "-" ? "<span class=\"u\">" htmlesc(unit) "</span>" : "")
    if (subtxt != "") printf "<div class=\"s\">%s</div>", htmlesc(subtxt)
    print "</div>"
}
function join2(a, b) { if (a == "") return "-"; return (b == "" ? a : a " / " b) }
function failures(   i, al, ck, done) {
    for (i = 1; i <= NST; i++) if (ST[STCK[i], STAU[i]] != "OK") done = 1
    if (!done) return
    print "<div class=\"failbox\"><b>本次有采集项异常或缺失：</b>"
    for (i = 1; i <= NST; i++) {
        al = STAU[i]; ck = STCK[i]
        if (ST[ck, al] != "OK") printf " <span class=\"tagw\">%s·%s:%s</span>", htmlesc(al), htmlesc(ck), htmlesc(ST[ck, al])
    }
    print "</div>"
}
# ---------- report ----------
function print_report(   i) {
    print "<!DOCTYPE html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">"
    print "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
    printf "<title>A7 ZAIN CRM 系统容量评估 · %s</title>\n", htmlesc(DDATE)
    print "<style>"
    print "*{box-sizing:border-box}body{margin:0;background:#f3f5f8;color:#1f2937;font:13px/1.65 -apple-system,\"Segoe UI\",\"PingFang SC\",\"Microsoft YaHei\",Arial,sans-serif}"
    print ".wrap{max-width:1100px;margin:0 auto;padding:26px 20px 42px}"
    print ".hero{background:linear-gradient(135deg,#173f6d,#25629f);color:#fff;border-radius:12px;padding:24px 26px;box-shadow:0 6px 18px rgba(23,63,109,.18)}"
    print ".hero h1{margin:0 0 6px;font-size:22px;font-weight:600;letter-spacing:.5px}.hero .sub{font-size:12.5px;opacity:.88}"
    print ".meta{margin:12px 2px 18px;display:flex;flex-wrap:wrap;gap:6px 22px;color:#4b5563;font-size:12.5px}.meta b{color:#1f2937;font-weight:600}"
    print ".cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(158px,1fr));gap:12px;margin:0 0 22px}"
    print ".card{background:#fff;border:1px solid #e5e9f0;border-radius:10px;padding:13px 15px 12px;box-shadow:0 1px 2px rgba(15,23,42,.04)}"
    print ".card .k{font-size:11.5px;color:#6b7280;margin-bottom:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}"
    print ".card .v{font-size:21px;font-weight:700;color:#173f6d;font-variant-numeric:tabular-nums;line-height:1.2}"
    print ".card .u{font-size:11.5px;color:#6b7280;margin-left:3px;font-weight:400}.card .s{font-size:11px;color:#8a94a3;margin-top:3px}"
    print "h2{font-size:15.5px;color:#173f6d;margin:28px 0 10px;padding-left:10px;border-left:4px solid #25629f}"
    print "h3{font-size:13px;color:#334155;margin:16px 0 7px;font-weight:600}"
    print ".tbl-wrap{background:#fff;border:1px solid #e5e9f0;border-radius:10px;overflow-x:auto;margin:0 0 12px;box-shadow:0 1px 2px rgba(15,23,42,.03)}"
    print "table{border-collapse:collapse;width:100%;font-size:12.5px}"
    print "th{background:#f1f5fa;color:#334155;font-weight:600;text-align:left;padding:8px 12px;border-bottom:1px solid #dbe3ee;white-space:nowrap}"
    print "td{padding:7px 12px;border-bottom:1px solid #eef2f7;vertical-align:top;font-variant-numeric:tabular-nums}"
    print "tr:last-child td{border-bottom:none}tbody tr:nth-child(even){background:#fafbfd}"
    print "td.al{color:#64748b;white-space:nowrap}"
    print ".empty{background:#fff7ed;border:1px solid #fed7aa;color:#9a3412;border-radius:8px;padding:9px 12px;font-size:12.5px;margin:0 0 12px}"
    print ".failbox{background:#fef2f2;border:1px solid #fecaca;border-radius:8px;padding:9px 13px;font-size:12.5px;color:#991b1b;margin:0 0 18px;line-height:2}"
    print ".tagw{display:inline-block;background:#fee2e2;border-radius:9px;padding:0 7px;font-size:11.5px;margin-right:4px}"
    print ".note{background:#fff;border:1px solid #e5e9f0;border-radius:10px;padding:14px 18px;font-size:12px;color:#4b5563;line-height:1.8;margin-top:26px}"
    print ".note code{background:#f1f5f9;border-radius:3px;padding:1px 5px;font-family:Consolas,Menlo,monospace;font-size:11.5px}"
    print ".foot{margin-top:22px;color:#94a3b8;font-size:11.5px;text-align:center}"
    print "</style></head><body><div class=\"wrap\">"

    print "<div class=\"hero\"><h1>A7 ZAIN CRM · 系统容量评估报告</h1>"
    printf "<div class=\"sub\">观察窗口 %s ~ %s（%s）&nbsp;·&nbsp;BE_ID %s</div></div>\n", htmlesc(WIN_START), htmlesc(WIN_END), htmlesc(WIN_DAYS), htmlesc(BE_ID)

    print "<div class=\"meta\">"
    printf "<span>生成时间 <b>%s</b></span><span>执行主机 <b>%s</b></span><span>任务 <b>%s</b></span><span>实例 <b>%s</b></span><span>API 明细窗口 <b>%s</b></span>", htmlesc(GEN_TIME), htmlesc(HOSTNAME_), htmlesc(TASKNAME), htmlesc(TARGET_DESC), htmlesc(API_WIN)
    print "</div>"

    failures()

    print "<div class=\"cards\">"
    card("用户总数", C11["csa","total"], "户", "")
    card("有效用户（非8/9）", C11["csa","valid"], "户", "")
    card("在网用户（2/3/4）", C11["csa","inet"], "户", "")
    card("激活用户（2）", C11["csa","active"], "户", "")
    card("物理 SIM", C13TOT["csa","2_PHYSICAL_SIM"], "户", "SIM_TYPE 归一化")
    card("eSIM", C13TOT["csa","1_ESIM"], "户", "SIM_TYPE 归一化")
    card("API 平均 TPS（24×7）", T212V["tps"], "次/秒", "两接口合计")
    card("API 峰值 TPS（1 分钟平滑）", (PK60 > 0 ? sprintf("%.2f", PK60) : ""), "次/秒", PK60SVC)
    card("API 峰值 TPS（1 秒）", (PK1 > 0 ? sprintf("%d", PK1) : ""), "次/秒", PK1SVC)
    card("API 平均耗时", T212V["rt"], "ms", "")
    card("API P95 耗时", T212V["p95"], "ms", "")
    card("启用 Shop", S31V["active"], "个", (S31V["total"] != "" ? "总 " S31V["total"] : ""))
    card("已发布 Offer", O41V["released"], "个", (O41V["total"] != "" ? "总 " O41V["total"] : ""))
    card("eSIM 二维码订阅者", E15V["com"], "户", "")
    print "</div>"

    h2("1. 用户数（IBS_CSA.INF_SUBSCRIBER）")
    h3("1.1 用户数总览")
    table("C11", "实例|总记录数|Idle(1)|Active(2)|Bar(3)|Suspend(4)|预销户(8)|已销户(9)|其他状态|有效用户(非8/9)|在网用户(2/3/4)", 1)
    h3("1.2 按 STATUS 分组（核对状态字典）")
    table("C12", "实例|STATUS|用户数", 1)
    h3("1.3 物理 SIM / eSIM（SIM_TYPE 归一化分类）")
    table("C13", "实例|SIM 类型分类|总数|激活(2)|在网(2/3/4)|有效(非8/9)", 1)
    h3("1.4 SIM_TYPE 原始取值分布（Top 50）")
    table("C14", "实例|SIM_TYPE 原始值|数量", 1)
    h3("1.5 eSIM 二维码校验（IBS_COM.COM_SUBSCRIBER_ESIM_QR，status='A'）")
    table("E15", "实例|已生成 eSIM 二维码的订阅者数", 1)

    h2("2. 核心 API TPS（IBS_COM.API_MESSAGE_LOG）")
    h3("2.1 总览：各接口（getSubscriberMask / changeSupplementaryOffering）")
    table("T211", "实例|接口|请求数|成功数|成功率%|平均TPS(24×7)|平均并发|平均耗时ms|P95ms", 1)
    h3("2.1 全量合计（两接口合并）")
    table("T212", "实例|接口|请求数|成功数|成功率%|平均TPS(24×7)|平均并发|平均耗时ms|P95ms", 1)
    h3("2.2 忙时平均 TPS（每天 08:00–19:59，共 12 小时）")
    table("T22", "实例|接口|忙时请求数|出现天数|忙时平均TPS(12h)", 1)
    h3("2.3 秒级峰值 Top5（1 秒粒度）")
    table("T23", "实例|接口|排名|峰值秒|该秒请求数", 1)
    h3("2.4 1 分钟平滑峰值")
    table("T24", "实例|接口|峰值分钟请求数|折算平均TPS", 1)
    h3("2.5 日峰值分布（按天取秒级峰值，再看分布）")
    table("T25", "实例|接口|有数据天数|平均日峰值TPS|P50日峰值|P95日峰值|最大日峰值|日均请求数", 1)
    h3("2.6 24 小时分布画像")
    table("T26", "实例|接口|小时|请求数|该小时平均TPS", 1)
    h3("2.7 订单交叉校验（IBS_COM.COM_PRODUCT_ORDER，全渠道 ChangeSupplementOffering）")
    table("T271", "实例|业务编码|订单数|最早时间|最晚时间", 1)
    table("T272", "实例|峰值秒|峰值请求数(TPS)", 1)
    h3("2.8 最近 " API_SPAN " 天订单数量分布（按天 × business_code；窗口 " API_WIN "）")
    table("T28", "实例|日期|订单总数|已完成|NewInstall|SubscribeNormalPrepaid|ChangePrimaryOffering|ChangeSupplementOffering|Prepay2Postpay|Postpay2Prepay|transferSubscriber|serviceNumberClaim|StayWithUs|ChangeSIMCard|ChangeSubIdentity|MandatoryDropSubs|其他业务|成功率%", 1)
    h3("2.9 最近 " API_SPAN " 天订单渠道分布（按天 × channel；窗口 " API_WIN "）")
    table("T29", "实例|日期|订单总数|VASUSSD|ATMMW|Business Hall|MTNDealer|MTNWebAPP|Web|CMS|MTNCRM|BMH|IVR|ThirdInter|Fraud|Collection|未知/空", 1)
    h3("2.10 各渠道 TOP10 业务类型（当天 " TODAY "：数据库 SYSDATE；按 channel）")
    table("T30", "实例|日期|渠道|渠道订单数|TOP1|TOP2|TOP3|TOP4|TOP5|TOP6|TOP7|TOP8|TOP9|TOP10", 1)
    h3("2.9.1 渠道订单量 TOP10（近 " API_SPAN " 天合计：" API_RANGE "，含占比）")
    t29_top_table()

    h2("3. Shop 数量（IBS_SMC.SYS_SHOP）")
    h3("3.1 总览")
    table("S31", "实例|总记录|启用店铺|停用店铺|无效/已删除", 1)
    h3("3.2 状态分布（含 STATEFLAG）")
    table("S32", "实例|STATUS|STATEFLAG|数量", 1)

    h2("4. Offer 数量（IBS_UPC.CPC_OFFER，stateflag='0'）")
    h3("4.1 总览")
    table("O41", "实例|总记录|去重CODE|已发布(1)|草稿(0)|暂停(2)|下架(3)|主Offer|附属Offer|未知主附标记", 1)
    h3("4.2 状态 / 主附 / 业务类型 / 付款方式分布")
    table("O42", "实例|STATUS|IS_PRIMARY_OFFER|业务类型|付款方式|数量", 1)

    h2("附录 · 采集状态")
    print "<div class=\"tbl-wrap\"><table><thead><tr><th>实例</th><th>检查项</th><th>说明</th><th>状态</th><th>行数</th><th>错误信息</th></tr></thead><tbody>"
    for (i = 1; i <= NST; i++) {
        printf "<tr><td class=\"al\">%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n", \
            htmlesc(STAU[i]), htmlesc(STCK[i]), htmlesc(chkname(STCK[i])), htmlesc(ST[STCK[i], STAU[i]]), htmlesc(STROWS[i]), htmlesc(STERRS[i])
    }
    print "</tbody></table></div>"

    print "<div class=\"note\">"
    print "<b>口径说明</b><br>"
    print "1）主观察窗口为 <code>" WIN_START "</code> ~ <code>" WIN_END "</code>；com 库 2.1~2.9 与 P12 分片统一取 API 明细窗口 <code>" API_WIN "</code>（由 --api-days 控制，本次取 " API_SPAN " 天；0=跟随主窗口；左闭右开）；2.10 固定当天，见第 8 条。<br>"
    print "2）用户状态字典：1=Idle 初始、2=Active 激活、3=Bar 停机、4=Suspend 停机、8=PreDeactivate 预销户、9=Deactivate 销户；有效用户=状态非 8/9，在网用户=2/3/4。<br>"
    print "3）SIM_TYPE 归一化：去 - _ 空格 . / 后转大写；ESIM/FREEESIM 归为 eSIM，SIM/USIM/FREESIM/SIMCARD/PHYSICALSIM 归为物理 SIM，空值记 0_UNKNOWN，其余记 9_OTHER。<br>"
    print "4）API 统计仅覆盖开放接口（<code>getSubscriberMask</code> / <code>changeSupplementaryOffering</code>），数据源为切面异步落库的 IBS_COM.API_MESSAGE_LOG，不含门户/App/内部直调；按请求计数（非 productOrderItem 数）。<br>"
    print "5）2.2~2.6 由按日分片的单条 P12（分钟桶 + 当日秒级 Top5，<code>/*+ MATERIALIZE */</code> 一次扫描）本地推导：平均 TPS = 请求数 / 该窗口秒数；峰值含单秒（各日 Top5 合并）与 1 分钟平滑；日峰值分布基于各自然日单秒最大请求数（PERCENTILE_CONT 线性插值）。<br>"
    print "6）Shop：有效=STATEFLAG '0'，启用=有效且 STATUS '1'，停用=有效且 STATUS '0'；Offer：STATUS 0 草稿/1 发布/2 暂停/3 下架，IS_PRIMARY_OFFER Y 主 Offer / N 附属 Offer（CPC_OFFER 未加 be_id 过滤，实测该字段与 BE_ID=101 不匹配）。<br>"
    print "7）2.8/2.9 窗口与 <code>--api-days</code> 对齐（<code>" API_WIN "</code>，左闭右开），2.8 成功率 = completed 订单数 / 当日订单总数；2.9 = 14 渠道 + 未知/空。<br>"
    print "8）2.10 各渠道 TOP10 固定取当天（数据库 <code>TRUNC(SYSDATE) ~ TRUNC(SYSDATE)+1</code>，与窗口无关），占比 = 该业务单量 / 当天该渠道总量。<br>"
    print "9）本次未采 Dealer（附件未给出第 5 节 SQL）。<br>"
    print "10）采集实例：" TARGET_DESC "；BE_ID=" BE_ID "。"
    print "</div>"

    printf "<div class=\"foot\">A7 ZAIN CRM Delivery Team · %s · 任务 %s</div>\n", htmlesc(DDATE), htmlesc(TASKNAME)
    print "</div></body></html>"
}
function chkname(c) {
    if (c == "C1A") return "用户数/SIM四项"; if (c == "C12") return "STATUS 分布"
    if (c == "C13") return "SIM_TYPE 分类"; if (c == "C14") return "SIM 原始取值分布"
    if (c == "E15") return "eSIM 二维码校验"; if (c == "T211") return "API 各接口总览"
    if (c == "T211") return "API 各接口总览"; if (c == "T212") return "API 全量合计"
    if (c == "T22") return "忙时平均TPS"
    if (c == "T23") return "秒级峰值Top5"; if (c == "T24") return "1分钟峰值"
    if (c == "T25") return "日峰值分布"; if (c == "T26") return "24小时分布"
    if (c == "T271") return "订单汇总"; if (c == "T272") return "订单秒级Top5"; if (c == "T28") return "近" API_SPAN "天订单分布"
    if (c == "T29") return "近N天渠道分布"; if (c == "T30") return "渠道TOP10业务"
    if (c == "S31") return "Shop总览"; if (c == "S32") return "Shop状态分布"
    if (c == "O41") return "Offer总览"; if (c == "O42") return "Offer分布"
    if (c == "P12") return "API分钟桶+秒级Top5"
    return c
}
# ---------- T29/T30 TOP10 helpers ----------
function t29_fill(al, v, nm,   i) {
    for (i = 1; i <= 14; i++) { v[i] = T29CH[al, i] + 0; nm[i] = CHN[i] }
}
function t29_sort(v, nm, n,   i, j, t, ts) {
    for (i = 1; i < n; i++)
        for (j = i + 1; j <= n; j++)
            if (v[j] > v[i] || (v[j] == v[i] && nm[j] < nm[i])) {
                t = v[i]; v[i] = v[j]; v[j] = t
                ts = nm[i]; nm[i] = nm[j]; nm[j] = ts
            }
}
function t29_top_table(   ai, al, i, has, v, nm, tot, lim) {
    has = 0
    for (i = 1; i <= NA; i++) if (T29TOT[AL[i]] + 0 > 0) has = 1
    if (!has) { print "<div class=\"empty\">未取到渠道分布数据（T29）</div>"; return }
    print "<div class=\"tbl-wrap\"><table><thead><tr><th>实例</th><th>排名</th><th>渠道</th><th>订单数</th><th>占比%</th></tr></thead><tbody>"
    for (ai = 1; ai <= NA; ai++) {
        al = AL[ai]
        if (!(T29TOT[al] + 0 > 0)) continue
        tot = T29TOT[al] + 0
        t29_fill(al, v, nm); t29_sort(v, nm, 14)
        lim = 10
        for (i = 1; i <= lim; i++)
            printf "<tr><td class=\"al\">%s</td><td>%d</td><td>%s</td><td>%d</td><td>%.1f</td></tr>\n", htmlesc(al), i, htmlesc(nm[i]), v[i], (tot > 0 ? v[i] * 100 / tot : 0)
    }
    print "</tbody></table></div>"
}
function mail_t29_top(   ai, al, i, has, v, nm, tot) {
    printf "<div style=\"margin:0 0 4px;font-weight:600;color:#334155;\">渠道订单量 TOP10（近 %s 天合计：%s）</div>\n", htmlesc(API_SPAN), htmlesc(API_RANGE)
    has = 0
    for (i = 1; i <= NA; i++) if (T29TOT[AL[i]] + 0 > 0) has = 1
    if (!has) { print "<div style=\"font-size:12px;color:#9a3412;\">T29 未取到数据</div>"; return }
    print "<table cellspacing=\"0\" cellpadding=\"0\" border=\"0\" style=\"border-collapse:collapse;width:100%;font-size:12px;background:#fff;border:1px solid #e5e9f0;\">"
    print "<tr><th align=\"left\" style=\"padding:5px 10px;background:#f1f5fa;color:#334155;border-bottom:1px solid #dbe3ee;\">排名</th><th align=\"left\" style=\"padding:5px 10px;background:#f1f5fa;color:#334155;border-bottom:1px solid #dbe3ee;\">渠道</th><th align=\"right\" style=\"padding:5px 10px;background:#f1f5fa;color:#334155;border-bottom:1px solid #dbe3ee;\">订单数</th><th align=\"right\" style=\"padding:5px 10px;background:#f1f5fa;color:#334155;border-bottom:1px solid #dbe3ee;\">占比%</th></tr>"
    for (ai = 1; ai <= NA; ai++) {
        al = AL[ai]
        if (!(T29TOT[al] + 0 > 0)) continue
        tot = T29TOT[al] + 0
        t29_fill(al, v, nm); t29_sort(v, nm, 14)
        for (i = 1; i <= 10; i++)
            printf "<tr><td style=\"padding:4px 10px;border-bottom:1px solid #eef2f7;color:#6b7280;\">%d</td><td style=\"padding:4px 10px;border-bottom:1px solid #eef2f7;color:#111827;\">%s</td><td align=\"right\" style=\"padding:4px 10px;border-bottom:1px solid #eef2f7;\">%d</td><td align=\"right\" style=\"padding:4px 10px;border-bottom:1px solid #eef2f7;\">%.1f</td></tr>\n", i, htmlesc(nm[i]), v[i], (tot > 0 ? v[i] * 100 / tot : 0)
    }
    print "</table>"
}
function mail_t30_top(   n, rows, r, cols, k, str, nc) {
    printf "<div style=\"margin:0 0 4px;font-weight:600;color:#334155;\">各渠道 TOP10 业务类型（当天 %s）</div>\n", htmlesc(TODAY)
    if (TXT["T30","com"] == "") { print "<div style=\"font-size:12px;color:#9a3412;\">T30 未取到数据</div>"; return }
    print "<table cellspacing=\"0\" cellpadding=\"0\" border=\"0\" style=\"border-collapse:collapse;width:100%;font-size:12px;background:#fff;border:1px solid #e5e9f0;\">"
    print "<tr><th align=\"left\" style=\"padding:5px 10px;background:#f1f5fa;color:#334155;border-bottom:1px solid #dbe3ee;\">渠道（日期）</th><th align=\"right\" style=\"padding:5px 10px;background:#f1f5fa;color:#334155;border-bottom:1px solid #dbe3ee;\">渠道订单数</th><th align=\"left\" style=\"padding:5px 10px;background:#f1f5fa;color:#334155;border-bottom:1px solid #dbe3ee;\">TOP10 业务（单量, 占比%）</th></tr>"
    n = split(TXT["T30","com"], rows, "\n")
    for (r = 1; r <= n; r++) {
        if (rows[r] == "") continue
        nc = split(rows[r], cols, "\t")
        if (nc < 4) continue
        str = ""
        for (k = 4; k <= 13; k++) {
            if (cols[k] != "" && cols[k] != "-") str = str (str == "" ? "" : "<br>") htmlesc(cols[k])
        }
        printf "<tr><td style=\"padding:4px 10px;border-bottom:1px solid #eef2f7;white-space:nowrap;color:#111827;\">%s（%s）</td><td align=\"right\" style=\"padding:4px 10px;border-bottom:1px solid #eef2f7;\">%s</td><td style=\"padding:4px 10px;border-bottom:1px solid #eef2f7;font-size:11px;color:#4b5563;line-height:1.7;\">%s</td></tr>\n", htmlesc(cols[2]), htmlesc(cols[1]), htmlesc(cols[3]), str
    }
    print "</table>"
}
# ---------- mail ----------
function mcell(label, v, subtxt) {
    if (v == "") v = "-"
    printf "<td width=\"33%%\" valign=\"top\" bgcolor=\"#f8fafc\" style=\"width:33%%;background:#f8fafc;border:1px solid #e5e9f0;border-radius:6px;padding:8px 10px;\"><div style=\"font-size:11px;color:#6b7280;margin-bottom:2px;\">%s</div><div style=\"font-size:16px;font-weight:700;color:#111827;line-height:1.3;\">%s</div>", htmlesc(label), htmlesc(v)
    if (subtxt != "") printf "<div style=\"font-size:11px;color:#8a94a3;margin-top:2px;\">%s</div>", htmlesc(subtxt)
    print "</td>"
}
function mbullet(s) { printf "<div style=\"margin:3px 0;\">&#8226; %s</div>\n", s }
function print_mail(   i, al, ck, ex) {
    print "<div style=\"font-family:'Segoe UI','Microsoft YaHei',Arial,sans-serif;font-size:13px;color:#1f2937;line-height:1.7;\">"
    print "<div style=\"font-size:17px;font-weight:700;color:#173f6d;margin-bottom:4px;\">A7 ZAIN CRM · 系统容量评估</div>"
    printf "<div style=\"font-size:12px;color:#6b7280;margin-bottom:14px;\">窗口 %s ~ %s（%s）&nbsp;·&nbsp;API 明细窗口 %s&nbsp;·&nbsp;BE_ID %s&nbsp;·&nbsp;生成 %s</div>\n", htmlesc(WIN_START), htmlesc(WIN_END), htmlesc(WIN_DAYS), htmlesc(API_WIN), htmlesc(BE_ID), htmlesc(GEN_TIME)
    print "<table cellspacing=\"6\" cellpadding=\"0\" border=\"0\" style=\"border-collapse:separate;border-spacing:6px;width:100%;max-width:720px;margin:0 0 10px;\">"
    print "<tr>"
    mcell("用户总数", C11["csa","total"], "户")
    mcell("有效用户（非8/9）", C11["csa","valid"], "户")
    mcell("在网用户（2/3/4）", C11["csa","inet"], "户")
    print "</tr><tr>"
    mcell("激活用户（2）", C11["csa","active"], "户")
    mcell("物理 SIM", C13TOT["csa","2_PHYSICAL_SIM"], "户")
    mcell("eSIM", C13TOT["csa","1_ESIM"], (E15V["com"] != "" ? "二维码订阅者 " E15V["com"] : "户"))
    print "</tr><tr>"
    mcell("API 平均 TPS（24×7）", T212V["tps"], "两接口合计")
    mcell("API 峰值 TPS（1 分钟）", (PK60 > 0 ? sprintf("%.2f", PK60) : ""), PK60SVC)
    mcell("API 峰值 TPS（1 秒）", (PK1 > 0 ? sprintf("%d", PK1) : ""), (PK1 > 0 ? PK1SVC " @ " PK1SEC : ""))
    print "</tr><tr>"
    mcell("API 平均耗时", (T212V["rt"] != "" ? T212V["rt"] " ms" : ""), "")
    mcell("API P95 耗时", (T212V["p95"] != "" ? T212V["p95"] " ms" : ""), "")
    mcell("API 成功率", (T212V["rate"] != "" ? T212V["rate"] "%" : ""), "请求 " val_or_dash(T212V["req"]) " / 成功 " val_or_dash(T212V["ok"]))
    print "</tr><tr>"
    mcell("API 平均并发", T212V["conc"], "")
    mcell("启用 Shop", S31V["active"], (S31V["total"] != "" ? "总 " S31V["total"] " · 停用 " val_or_dash(S31V["disabled"]) : ""))
    mcell("已发布 Offer", O41V["released"], (O41V["total"] != "" ? "总 " O41V["total"] " · 草稿 " val_or_dash(O41V["draft"]) : ""))
    print "</tr></table>"
    print "<div style=\"margin:10px 0 2px;font-weight:600;color:#334155;\">要点</div>"
    mbullet(sprintf("用户状态构成：Active %s、Bar %s、Suspend %s、Idle %s、预销户 %s、已销户 %s、其他 %s（共 %s）", val_or_dash(C11["csa","active"]), val_or_dash(C11["csa","bar"]), val_or_dash(C11["csa","suspend"]), val_or_dash(C11["csa","idle"]), val_or_dash(C11["csa","pre"]), val_or_dash(C11["csa","deact"]), val_or_dash(C11["csa","other"]), val_or_dash(C11["csa","total"])))
    mbullet(sprintf("SIM 分类：eSIM 总 %s / 有效 %s；物理 SIM 总 %s / 有效 %s", val_or_dash(C13TOT["csa","1_ESIM"]), val_or_dash(C13VAL["csa","1_ESIM"]), val_or_dash(C13TOT["csa","2_PHYSICAL_SIM"]), val_or_dash(C13VAL["csa","2_PHYSICAL_SIM"])))
    mbullet(sprintf("API：请求 %s、成功 %s（%s%%），平均 TPS %s、平均并发 %s，平均耗时 %s ms、P95 %s ms", val_or_dash(T212V["req"]), val_or_dash(T212V["ok"]), val_or_dash(T212V["rate"]), val_or_dash(T212V["tps"]), val_or_dash(T212V["conc"]), val_or_dash(T212V["rt"]), val_or_dash(T212V["p95"])))
    mbullet(sprintf("Shop：启用 %s / 停用 %s / 无效 %s（总 %s）", val_or_dash(S31V["active"]), val_or_dash(S31V["disabled"]), val_or_dash(S31V["invalid"]), val_or_dash(S31V["total"])))
    mbullet(sprintf("Offer：已发布 %s / 草稿 %s / 暂停 %s / 下架 %s（总 %s，去重 CODE %s）", val_or_dash(O41V["released"]), val_or_dash(O41V["draft"]), val_or_dash(O41V["suspended"]), val_or_dash(O41V["offshelf"]), val_or_dash(O41V["total"]), val_or_dash(O41V["codes"])))
    print "<table cellspacing=\"0\" cellpadding=\"0\" border=\"0\" width=\"100%\" style=\"width:100%;border-collapse:collapse;margin:14px 0 0;\"><tr>"
    print "<td width=\"50%\" valign=\"top\" style=\"width:50%;padding:0 8px 0 0;vertical-align:top;\">"
    mail_t29_top()
    print "</td><td width=\"50%\" valign=\"top\" style=\"width:50%;padding:0 0 0 8px;vertical-align:top;border-left:1px solid #eef2f7;\">"
    mail_t30_top()
    print "</td></tr></table>"
    ex = ""
    for (i = 1; i <= NST; i++) {
        al = STAU[i]; ck = STCK[i]
        if (ST[ck, al] != "OK") ex = ex sprintf("<span style=\"display:inline-block;background:#fee2e2;color:#991b1b;border-radius:8px;padding:0 7px;margin:2px 4px 0 0;font-size:11.5px;\">%s·%s %s</span>", htmlesc(al), htmlesc(ck), htmlesc(ST[ck, al]))
    }
    if (ex != "") print "<div style=\"margin:10px 0 2px;font-weight:600;color:#b91c1c;\">采集异常/缺失</div><div>" ex "</div>"
    print "<div style=\"margin-top:14px;padding:10px 12px;background:#f8fafc;border:1px solid #e5e9f0;border-radius:6px;font-size:12px;color:#4b5563;\">"
    printf "完整报告与明细见附件 <b>%s</b>（zip 内含 <code>capacity_report_%s.html</code> 与各 TSV 明细，HTML 用浏览器打开；秒桶大文件与日志未打入附件）。<br>任务：%s", htmlesc(ATTACH_BASE), htmlesc(DDATE), htmlesc(TASKNAME)
    print "</div></div>"
}

# ---------- load ----------
function load_cap_line(f, n,   alias, check, i, line, key) {
    alias = f[1]; check = f[2]
    if (n < 3) return
    HAVE[check, alias] = 1
    key = check SUBSEP alias
    line = ""
    for (i = 3; i <= n; i++) line = line (i > 3 ? "\t" : "") f[i]
    TXT[key] = (key in TXT && TXT[key] != "") ? TXT[key] "\n" line : line
    if (check == "C11") {
        C11[alias,"total"]=f[3]; C11[alias,"idle"]=f[4]; C11[alias,"active"]=f[5]
        C11[alias,"bar"]=f[6]; C11[alias,"suspend"]=f[7]; C11[alias,"pre"]=f[8]
        C11[alias,"deact"]=f[9]; C11[alias,"other"]=f[10]; C11[alias,"valid"]=f[11]; C11[alias,"inet"]=f[12]
    } else if (check == "C13") {
        C13TOT[alias, f[3]]=f[4]; C13ACT[alias, f[3]]=f[5]; C13NET[alias, f[3]]=f[6]; C13VAL[alias, f[3]]=f[7]
    } else if (check == "E15") {
        E15V[alias]=f[3]
    } else if (check == "T212") {
        T212V["req"]=f[4]; T212V["ok"]=f[5]; T212V["rate"]=f[6]; T212V["tps"]=f[7]
        T212V["conc"]=f[8]; T212V["rt"]=f[9]; T212V["p95"]=f[10]
    } else if (check == "S31") {
        S31V["total"]=f[3]; S31V["active"]=f[4]; S31V["disabled"]=f[5]; S31V["invalid"]=f[6]
    } else if (check == "O41") {
        O41V["total"]=f[3]; O41V["codes"]=f[4]; O41V["released"]=f[5]; O41V["draft"]=f[6]
        O41V["suspended"]=f[7]; O41V["offshelf"]=f[8]; O41V["primary"]=f[9]; O41V["supp"]=f[10]; O41V["unknown"]=f[11]
    } else if (check == "T23") {
        if (f[6] + 0 > PK1) { PK1 = f[6] + 0; PK1SVC = f[3]; PK1SEC = f[5] }
    } else if (check == "T24") {
        if (f[5] + 0 > PK60) { PK60 = f[5] + 0; PK60SVC = f[3] }
    } else if (check == "T29") {
        T29TOT[alias] += (f[4] + 0)
        for (i = 5; i <= 18; i++) T29CH[alias, i - 4] += (f[i] + 0)
    }
}
BEGIN {
    FS = "\t"
    CHN[1]="VASUSSD"; CHN[2]="ATMMW"; CHN[3]="Business Hall"; CHN[4]="MTNDealer"
    CHN[5]="MTNWebAPP"; CHN[6]="Web"; CHN[7]="CMS"; CHN[8]="MTNCRM"
    CHN[9]="BMH"; CHN[10]="IVR"; CHN[11]="ThirdInter"; CHN[12]="Fraud"
    CHN[13]="Collection"; CHN[14]="未知/空"
    NA = split(ENVIRON["ALIAS_LIST"], AL, " ")
    WIN_START = ENVIRON["WIN_START"]; WIN_END = ENVIRON["WIN_END"]
    WIN_DAYS = ENVIRON["WIN_DAYS"]; BE_ID = ENVIRON["BE_ID"]
    GEN_TIME = ENVIRON["GEN_TIME"]; HOSTNAME_ = ENVIRON["HOSTNAME_"]
    TASKNAME = ENVIRON["TASKNAME"]; DDATE = ENVIRON["DDATE"]
    TARGET_DESC = ENVIRON["TARGET_DESC"]; MODE = ENVIRON["RENDER_MODE"]
    ATTACH_BASE = ENVIRON["ATTACH_BASE"]; API_WIN = ENVIRON["API_WIN_DESC"]
    API_SPAN = ENVIRON["API_SPAN_DAYS"]
    API_RANGE = ENVIRON["API_RANGE"]
    TODAY = ENVIRON["TODAY_STR"]
    NST = 0; ftype = ""
}
FNR == 1 {
    if (FILENAME ~ /status\.tsv$/) ftype = "st"
    else if (FILENAME ~ /api_derived\.tsv$/) ftype = "cap"
    else ftype = "cap"
}
{
    n = split($0, f, "\t")
    if (ftype == "st") {
        if (n >= 4) {
            ST[f[2], f[1]] = f[3]
            STERRS[NST + 1] = (n >= 5 ? f[5] : "")
            STAU[NST + 1] = f[1]; STCK[NST + 1] = f[2]; STROWS[NST + 1] = f[4]
            NST = NST + 1
            ERR[f[2], f[1]] = (n >= 5 ? f[5] : "")
        }
    } else {
        load_cap_line(f, n)
    }
}
END {
    if (MODE == "mail") print_mail()
    else print_report()
}
AWK

info "--- 渲染 HTML 报告 ---"
ALIAS_LIST="$ALIAS_LIST" WIN_START="$WIN_START" WIN_END="$WIN_END" WIN_DAYS="$WINDOW_DESC" \
BE_ID="$BE_ID" GEN_TIME="$(date '+%Y-%m-%d %H:%M:%S')" HOSTNAME_="$(hostname)" \
TASKNAME="$TASKNAME" DDATE="$DDATE" TARGET_DESC="$TARGET_DESC" RENDER_MODE="report" API_WIN_DESC="$API_WIN_DESC" API_SPAN_DAYS="$API_SPAN_DAYS" API_RANGE="$API_RANGE" TODAY_STR="$(date +%Y-%m-%d)" \
awk -f "${WORK}/render.awk" "$CAP_ALL" "$API_DERIVED" "$STATUS_FILE" > "$REPORT_HTML" 2>> "$LOG_FILE"
if [ ! -s "$REPORT_HTML" ]; then
    die "HTML 报告渲染失败：$REPORT_HTML"
fi
ok "HTML 报告：${REPORT_HTML}（$(hsize "$(stat -c%s "$REPORT_HTML" 2>/dev/null || echo 0)")）"

info "--- 渲染邮件正文 ---"
ALIAS_LIST="$ALIAS_LIST" WIN_START="$WIN_START" WIN_END="$WIN_END" WIN_DAYS="$WINDOW_DESC" \
BE_ID="$BE_ID" GEN_TIME="$(date '+%Y-%m-%d %H:%M:%S')" HOSTNAME_="$(hostname)" \
TASKNAME="$TASKNAME" DDATE="$DDATE" TARGET_DESC="$TARGET_DESC" RENDER_MODE="mail" API_WIN_DESC="$API_WIN_DESC" API_SPAN_DAYS="$API_SPAN_DAYS" API_RANGE="$API_RANGE" TODAY_STR="$(date +%Y-%m-%d)" \
ATTACH_BASE="$(basename "$EMAIL_ATTACHMENT")" \
awk -f "${WORK}/render.awk" "$CAP_ALL" "$API_DERIVED" "$STATUS_FILE" > "$EMAIL_CONTENT" 2>> "$LOG_FILE"
if [ ! -s "$EMAIL_CONTENT" ]; then
    die "邮件正文渲染失败：$EMAIL_CONTENT"
fi
ok "邮件正文：${EMAIL_CONTENT}（$(hsize "$(stat -c%s "$EMAIL_CONTENT" 2>/dev/null || echo 0)")）"

# ---------------------------------------------------------------------------
# 13. 打包（zip 优先，排除 log/ 与秒桶大文件）
# ---------------------------------------------------------------------------
HAS_ATTACH=0
if [ -s "$REPORT_HTML" ]; then
    info "--- 打包 ${LOCAL_DIR}（排除 log/ 与 API 原始桶明细）---"
    TMP_PKG="$(mktemp "/tmp/${TASKNAME}.XXXXXX")" || die "无法创建临时文件"
    rm -f "$TMP_PKG"
    LOG_REL=""
    case "$LOG_DIR" in
        "${LOCAL_DIR%/}"/*) LOG_REL="${LOG_DIR#"${LOCAL_DIR%/}"/}" ;;
    esac
    if [ "$ARCHIVER" = "zip" ]; then
        (
            cd "$LOCAL_DIR" || exit 90
            zip -r -q "$TMP_PKG" . -x "$(basename "$EMAIL_ATTACHMENT")" \
                "capacity/api_min_*.tsv" "capacity/api_peak_*.tsv" "capacity/raw/*.stream" \
                ${LOG_REL:+"${LOG_REL}/*" "${LOG_REL}/"}
        )
        PKG_RC=$?
    else
        tar -czf "$TMP_PKG" -C "$LOCAL_DIR" --exclude="$(basename "$EMAIL_ATTACHMENT")" \
            --exclude="capacity/api_min_*.tsv" --exclude="capacity/api_peak_*.tsv" --exclude="capacity/raw/*.stream" \
            --exclude="./${LOG_REL}" --exclude="./${LOG_REL}/*" . 2>/dev/null
        PKG_RC=$?
    fi
    if [ "$PKG_RC" -ne 0 ] || [ ! -s "$TMP_PKG" ]; then
        rm -f "$TMP_PKG"
        warn "打包失败（rc=${PKG_RC}），本次仅发送正文，不含附件"
        unset EMAIL_ATTACHMENT
    else
        mv -f "$TMP_PKG" "$EMAIL_ATTACHMENT" || die "附件移动失败：$EMAIL_ATTACHMENT"
        chmod 644 "$EMAIL_ATTACHMENT" 2>/dev/null || true
        HAS_ATTACH=1
        ok "附件：${EMAIL_ATTACHMENT}（$(hsize "$(stat -c%s "$EMAIL_ATTACHMENT" 2>/dev/null || echo 0)")）"
    fi
    unset TMP_PKG PKG_RC
fi

# ---------------------------------------------------------------------------
# 14. 发信（失败自动重试）
# ---------------------------------------------------------------------------
smtp_send_once() {
    local _out _rc
    _out="$(
        cd "$(dirname "$SMTP_SH")" || exit 90
        bash "./$(basename "$SMTP_SH")" 2>&1
    )"
    _rc=$?
    printf '\n===== SMTP %s =====\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$_out" >> "$LOG_FILE"
    printf '%s\n' "$_out" | grep -aE '收件人|附件|投递成功|投递失败|全部 .* 被拒|结果:' | sed 's/^/    /'
    return "$_rc"
}
mail_retryable() {
    case "${1:-}" in 2|3|4) return 0 ;; *) return 1 ;; esac
}
probe_smtp_port() {
    command -v timeout >/dev/null 2>&1 || return 0
    local _h="${EMAIL_SERVER_IP:-}" _p="${EMAIL_SERVER_PORT:-25}"
    [ -n "$_h" ] || return 0
    if timeout 5 bash -c "exec 3<>/dev/tcp/${_h}/${_p}" 2>/dev/null; then
        info "    端口探测：${_h}:${_p} TCP 可连"
    else
        warn "    端口探测：${_h}:${_p} TCP 不可连（超时或被拒）"
    fi
    return 0
}

export EMAIL_SERVER_IP EMAIL_SERVER_PORT EMAIL_FROM
export EMAIL_TITLE="A7 ZAIN CRM CAPACITY ${DDATE}"
export EMAIL_CONTENT EMAIL_ATTACHMENT EMAIL_LOGPATH

MAIL_RC=0
MAIL_TRY=0
MAIL_NOTE=""
if [ "$DO_MAIL" != "1" ]; then
    warn "已指定 -m，跳过发信"
elif [ -z "$RECP_TO" ]; then
    err "收件人为空，未发信"
    MAIL_RC=1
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
            break
        fi
        warn "邮件发送失败 rc=${MAIL_RC}，${MAIL_RETRY_INTERVAL} 秒后重试（第 $(( MAIL_TRY + 1 ))/${MAIL_MAX_TRY} 次）"
        probe_smtp_port
        sleep "$MAIL_RETRY_INTERVAL"
    done
    unset MAIL_MAX_TRY
fi

# ---------------------------------------------------------------------------
# 15. 清理历史任务目录
# ---------------------------------------------------------------------------
if [ "$PRUNE_OLD" = "1" ]; then
    info "--- 清理 ${KEEP_DAYS} 天前的历史目录（${EMAIL_BASE}）---"
    OLD_DIRS="$(find "$EMAIL_BASE" -mindepth 1 -maxdepth 1 -type d -name "${PRUNE_PATTERN}" -mtime +"$KEEP_DAYS" 2>/dev/null | sort)"
    if [ -z "$OLD_DIRS" ]; then
        info "    无超过 ${KEEP_DAYS} 天的目录，无需清理"
    else
        printf '%s\n' "$OLD_DIRS" | while IFS= read -r d; do
            case "$d" in
                "${EMAIL_BASE%/}"/${PRUNE_PATTERN})
                    if [ "$(readlink -f "$d" 2>/dev/null)" = "$(readlink -f "$LOCAL_DIR" 2>/dev/null)" ]; then
                        warn "    跳过当前任务目录：$d"; continue
                    fi
                    D_SZ="$(du -sh "$d" 2>/dev/null | awk '{print $1}')"
                    if rm -rf -- "$d"; then info "    已删除：$d（${D_SZ:-?}）"; else warn "    删除失败：$d"; fi
                    ;;
                *) warn "    跳过非预期路径：$d" ;;
            esac
        done
    fi
    PREV_DIR="${EMAIL_BASE%/}/.prevlog"
    if [ -d "$PREV_DIR" ]; then
        find "$PREV_DIR" -type f -name '*.log' -mtime +"$KEEP_DAYS" -delete 2>/dev/null || true
    fi
fi

# ---------------------------------------------------------------------------
# 16. 汇总
# ---------------------------------------------------------------------------
OK_CHK=$(awk -F'\t' '$3 == "OK" { n++ } END { print n + 0 }' "$STATUS_FILE" 2>/dev/null)
NODATA_CHK=$(awk -F'\t' '$3 == "NODATA" { n++ } END { print n + 0 }' "$STATUS_FILE" 2>/dev/null)
FAIL_CHK=$(awk -F'\t' '$3 == "ERROR" || $3 == "FAIL" { n++ } END { print n + 0 }' "$STATUS_FILE" 2>/dev/null)
TOTAL_CHK=$(wc -l < "$STATUS_FILE" 2>/dev/null | tr -d ' ')

hr
info "=============== 任务结束 ==============="
info " 观察窗口 : ${WIN_START} ~ ${WIN_END}（${WINDOW_DESC}）"
info " API 明细窗 : ${API_WIN_DESC}"
info " 实例结果 : 成功 ${SUCCESS_DB} / 失败 ${FAIL_DB} / 共 ${#ALIAS_ARR[@]}"
[ -n "$FAIL_LIST" ] && info " 失败实例 : ${FAIL_LIST}"
info " 检查项   : OK ${OK_CHK} / 无数据 ${NODATA_CHK} / 失败 ${FAIL_CHK} / 共 ${TOTAL_CHK}"
info " 报告     : ${REPORT_HTML}"
[ "$HAS_ATTACH" = "1" ] && info " 附件     : ${EMAIL_ATTACHMENT}（$(hsize "$(stat -c%s "$EMAIL_ATTACHMENT" 2>/dev/null || echo 0)")）" || info " 附件     : 未生成"
if [ "$DO_MAIL" != "1" ]; then
    info " 邮件     : 未发送（-m）"
elif [ "$MAIL_RC" -eq 0 ]; then
    info " 邮件     : 已发送 -> ${RECP_CNT} 个收件人（共尝试 ${MAIL_TRY:-1} 次）${MAIL_NOTE:-}"
else
    info " 邮件     : 发送失败，rc=${MAIL_RC}，共尝试 ${MAIL_TRY:-1} 次${MAIL_NOTE:-}"
fi
info " 日志     : ${LOG_FILE}"
info "========================================"

[ "$MAIL_RC" -ne 0 ] && [ "$DO_MAIL" = "1" ] && exit 3
[ "$SUCCESS_DB" -eq 0 ] && exit 2
[ "$FAIL_DB" -gt 0 ] && exit 1
[ "${FAIL_CHK:-0}" -gt 0 ] && exit 1
exit 0

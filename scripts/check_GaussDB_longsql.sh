#!/bin/bash
# =============================================================================
#  check_GaussDB_longsql.sh — GaussDB 100 长 SQL 会话诊断（跨机 ssh + zsql）
#
#  执行环境 : 10.11.139.85（pr-k8s01），用户 bservice
#  依赖     : bash 4+ / ssh 免密到各库 omm 用户 / 目标机 zsql
#             可选 config.env（共享配置；缺失用内置默认值）
#
#  用法
#    ./check_GaussDB_longsql.sh                    # 4 个实例（csa/com/his/smc）跑一遍，默认 60s 阈值
#    ./check_GaussDB_longsql.sh -schema csa        # 只查一个实例
#    ./check_GaussDB_longsql.sh -schema csa,com    # 查多个实例
#    ./check_GaussDB_longsql.sh -schema all        # 全部实例（= 默认 4 个，不含 plt）
#    ./check_GaussDB_longsql.sh -schema plt        # 显式查 plt（只读备库，KILL 列恒为 -）
#    ./check_GaussDB_longsql.sh -t 120             # 只抓已运行超过 120s 的活动 SQL
#    ./check_GaussDB_longsql.sh -w 300 -c 600      # 自定义 WARN / CRIT 分级秒数
#    ./check_GaussDB_longsql.sh --node a           # 强制查 a 节点（默认 auto = b 优先、失败回退 a）
#    ./check_GaussDB_longsql.sh -o /tmp/ls         # 指定产物目录
#    ./check_GaussDB_longsql.sh --mail-on-alarm    # 仅异常时发信（= 默认行为，cron 里显式写出来自解释）
#    ./check_GaussDB_longsql.sh -m                 # 只采集与出报告，不发信
#    ./check_GaussDB_longsql.sh -M                 # 每轮都发（含 0 命中），验证发信链路用
#    ./check_GaussDB_longsql.sh -r "a@x.com;b@y.com"   # 临时覆盖收件人
#    ./check_GaussDB_longsql.sh -n                 # 试运行：只打印将要执行的远端命令
#    ./check_GaussDB_longsql.sh --list             # 列出实例与节点映射（不连库）
#    ./check_GaussDB_longsql.sh -h                 # 帮助
#
#  ★ 检查口径（每条都有文档依据，改之前先查 refs/gauss100）
#    数据源 : DV_SESSIONS（63 字段）+ DV_SQLS（SQL 文本，VARCHAR(8000)）
#    时长   : (SYSDATE - SQL_EXEC_START) * 86400 秒
#             —— 产品文档「网络故障定位手段」明文口径；
#                DV_SESSIONS.ELAPSED_TIME 是「会话累计统计」微秒，不等于本条语句耗时，
#                所以只作旁证，不进判定
#    过滤   : TYPE='USER' + STATUS='ACTIVE' + SQL_EXEC_START < SYSDATE - N/86400
#             —— 原参考 SQL 无任何过滤，会把 IN-ACTIVE 会话的历史 SQL 一并列出，不是「长 SQL」
#    连接   : DV_SESSIONS LEFT JOIN DV_SQLS —— DV_SQLS 文档明确「只存 DML」，
#             用 INNER JOIN 会静默丢掉 DDL 会话与 SQL_ID 为空的会话；
#             未命中 DV_SQLS 时回落到 DV_SESSIONS.CURRENT_SQL（1024 字节，只记 DML/DDL）
#    KILL   : 只为 TYPE='USER' 且非 SYS/SYSDBA/SYSTEM 的会话生成
#             'ALTER SYSTEM KILL SESSION ''sid,serial#'';'
#             后台/复制/JOB 会话该列一律 '-'，避免误杀后台线程；
#             SID 与 SERIAL# 必须成对使用，否则按 GS-00683 直接报错
#    文本   : SQL_TEXT 里的 '|' 换成 '/'、换行换成空格，保证本地按 '|' 切分不丢行
#
#  ★ 默认节点（2026-12-13 定）：b 节点优先，不通自动回退 a 节点
#      csa : b 10.11.139.115  a 10.11.139.114
#      com : b 10.11.139.112  a 10.11.139.111
#      his : b 10.11.139.124  a 10.11.139.123
#      smc : b 10.11.139.121  a 10.11.139.120
#      plt : b 10.11.139.118  a 10.11.139.117   （默认不查，-schema plt 才查）
#    报告与正文都会写明「实际采集节点」，回退时标「b 不可达，已回退 a」
#
#  连接方式 : ssh omm@<IP> + 目标机本机 zsql 以 SYSDBA 登录（与 export_wsr.sh 一致）
#             连接串自动在 "/ as SYSDBA" 与 "'/ as SYSDBA'" 两种写法间探测
#
#  产物（-o 目录下）
#    longsql_<库>.tsv            单库明细（长表，机读）
#    longsql_all.tsv             各库合并明细
#    sum_inst.tsv                单库执行摘要（节点/命中数/CRIT/WARN/最长/状态）
#    longsql_<时间>.html         人读报告（固定列宽表格，SQL 可折叠、默认展开）
#    longsql_mail.html           邮件正文（分实例各前 10 条 + 各实例计数；SQL 文本可折叠）
#    raw/<库>_longsql.txt        远端原始输出（排障用，含未截断内容）
#    run.log                     执行日志
#    <任务名>.zip                邮件附件（HTML + TSV + raw，**不含 run.log**）
#
#  发信策略（三态，命令行最后出现的那个生效）
#    --mail-on-alarm（默认）: 仅在出现异常时发信 —— 有长 SQL 命中 或 至少一个实例采集失败；
#                             无异常时连 zip 都不打，只留报告，cron 零噪音。
#    -M / --mail-always     : 每轮都发（含 0 命中），只为验证发信链路。
#    -m / --no-mail         : 完全不发，只采集出报告。
#    口径与 generateServerCheck.sh / check_ldap_status.sh 的 MAIL_ON_ALARM 一致。
#    收件人跟随 config.env 的 RECP_LIST（-r 可临时覆盖）；
#    HTML/txt 直接当附件会被浪潮网关掐断，所以统一压 zip 再发。
#
#  退出码 : 0 正常（无命中） | 1 存在 WARN | 2 存在 CRIT | 3 至少一个实例采集失败
#           优先级 3 > 2 > 1 > 0；单库失败不中断其余库
# =============================================================================

# 自举：保证跑在真正的 bash 里（SUSE 的 /bin/sh 可能是 POSIX 模式）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi
set -uo pipefail
set +H
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
export LC_ALL=C          # 统一按字节处理，避免 awk 在中文 SQL 文本上切错

# ---------------------------------------------------------------------------
# 0. 配置（都可用环境变量覆盖）
# ---------------------------------------------------------------------------
SELF_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"
EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"

# 共享配置：借 SSH_USER / SSH_PORT / RECP_LIST / KEEP_DAYS，其余与 WSR 无关
CONFIG_ENV="${CONFIG_ENV:-${BIN_PATH}/config.env}"
[ -r "$CONFIG_ENV" ] || { [ -r "${SELF_DIR}/config.env" ] && CONFIG_ENV="${SELF_DIR}/config.env"; }
if [ -r "$CONFIG_ENV" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_ENV" >/dev/null 2>&1 || true
fi

SSH_USER="${SSH_USER:-omm}"
SSH_PORT="${SSH_PORT:-22}"
SSH_OPTS=(-o ConnectTimeout=15 -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR)
ZSQL_BIN="${ZSQL_BIN:-zsql}"
QUERY_TIMEOUT="${QUERY_TIMEOUT:-60}"        # 单库查询超时（远端有 timeout 才生效）
CONN_CANDIDATES="${CONN_CANDIDATES:-/ as SYSDBA|'/ as SYSDBA'}"
KEEP_DAYS="${KEEP_DAYS:-3}"

# 阈值（秒）
THRESH_S="${THRESH_S:-60}"     # 入报告的门槛：已运行 > THRESH_S
WARN_S="${WARN_S:-120}"        # >= WARN_S 记 WARN
CRIT_S="${CRIT_S:-300}"        # >= CRIT_S 记 CRIT
BODY_TOP_N="${BODY_TOP_N:-10}" # 邮件正文里【每个实例】最多显示几条

# 邮件服务器（与 WSR 日报同一套，config.env 可覆盖）
EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"
EMAIL_LOGPATH="${EMAIL_LOGPATH:-${EMAIL_BASE}/log}"

# 实例表：别名|b节点|a节点   —— 顺序即报告顺序
ALL_TARGETS="csa|10.11.139.115|10.11.139.114;\
com|10.11.139.112|10.11.139.111;\
his|10.11.139.124|10.11.139.123;\
smc|10.11.139.121|10.11.139.120;\
plt|10.11.139.118|10.11.139.117"
DEFAULT_SCHEMA="csa,com,his,smc"

# 运行开关
SCHEMA_ARG=""
NODE_PREF="auto"     # auto = b 优先回退 a | b = 只查 b | a = 只查 a
OUT_DIR=""
DO_MAIL="alarm"      # alarm = 仅异常时发（默认，等价 --mail-on-alarm）| always 每轮发 | never 不发
DRY_RUN=0
PRUNE=1

STAMP="$(date '+%Y%m%d%H%M%S')"
TASKNAME="A7_Zain_CRM_LongSQL_${STAMP}"

# ---------------------------------------------------------------------------
# 1. 基础函数
# ---------------------------------------------------------------------------
MKLOG=0
RUN_LOG=""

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
die()  { err "$@"; exit 3; }

usage() { sed -n '3,/^# ====/p' "$0" | sed '$d' | sed 's/^#//; s/^ //' ; }

hsize() {
    local b="${1:-0}"
    if [ "$b" -ge 1048576 ]; then awk -v b="$b" 'BEGIN{printf "%.1f MB", b/1048576}'
    elif [ "$b" -ge 1024 ];  then awk -v b="$b" 'BEGIN{printf "%.1f KB", b/1024}'
    else printf '%s B' "$b"; fi
}

# 秒 → 人读（1h02m / 3m05s / 45s）
hum_sec() {
    awk -v s="${1:-0}" 'BEGIN{
        s=int(s);
        if (s>=3600) { h=int(s/3600); m=int((s%3600)/60); printf "%dh%02dm", h, m }
        else if (s>=60) { m=int(s/60); ss=s%60; printf "%dm%02ds", m, ss }
        else printf "%ds", s
    }'
}

# ---------------------------------------------------------------------------
# 2. 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -schema|--schema|--only)
            [ $# -ge 2 ] || die "$1 需要参数（如 csa / csa,com / all）"
            SCHEMA_ARG="$2"; shift 2 ;;
        --node)
            [ $# -ge 2 ] || die "--node 需要参数（auto|b|a）"
            case "$2" in auto|b|a) NODE_PREF="$2" ;; *) die "--node 只接受 auto|b|a" ;; esac
            shift 2 ;;
        -t|--threshold)
            [ $# -ge 2 ] || die "$1 需要秒数"
            THRESH_S="$2"; shift 2 ;;
        -w|--warn)
            [ $# -ge 2 ] || die "$1 需要秒数"
            WARN_S="$2"; shift 2 ;;
        -c|--crit)
            [ $# -ge 2 ] || die "$1 需要秒数"
            CRIT_S="$2"; shift 2 ;;
        -o|--out)
            [ $# -ge 2 ] || die "$1 需要目录参数"
            OUT_DIR="$2"; shift 2 ;;
        -r|--to)
            [ $# -ge 2 ] || die "$1 需要收件人（分号分隔）"
            RECP_TO="$2"; shift 2 ;;
        --mail-on-alarm) DO_MAIL="alarm"; shift ;;
        -m|--no-mail) DO_MAIL="never"; shift ;;
        -M|--mail-always) DO_MAIL="always"; shift ;;
        -k|--keep)
            [ $# -ge 2 ] || die "$1 需要天数"
            KEEP_DAYS="$2"; PRUNE=1; shift 2 ;;
        --no-prune) PRUNE=0; shift ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        --list)
            echo "实例        节点b            节点a            默认"
            echo "----------  ---------------  ---------------  ------"
            IFS=';' read -r -a _TL <<< "$ALL_TARGETS"
            for _t in "${_TL[@]}"; do
                _a="${_t%%|*}"; _rest="${_t#*|}"; _b="${_rest%%|*}"; _aa="${_rest#*|}"
                if printf '%s' ",${DEFAULT_SCHEMA}," | grep -q ",${_a},"; then _d="是"; else _d="否"; fi
                printf '%-10s  %-15s  %-15s  %s\n' "$_a" "$_b" "$_aa" "$_d"
            done
            echo ""
            echo "默认范围：${DEFAULT_SCHEMA}（plt 为只读备库，需显式 -schema plt）"
            exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

# 数值校验
for _v in "$THRESH_S" "$WARN_S" "$CRIT_S" "$KEEP_DAYS" "$BODY_TOP_N"; do
    case "$_v" in ''|*[!0-9]*) die "数值参数非法：'${_v}'（只接受正整数）" ;; esac
done
unset _v
[ "$THRESH_S" -ge 1 ] || die "-t 至少 1 秒"
[ "$WARN_S" -ge "$THRESH_S" ] || die "-w (${WARN_S}) 不能小于 -t (${THRESH_S})"
[ "$CRIT_S" -ge "$WARN_S" ] || die "-c (${CRIT_S}) 不能小于 -w (${WARN_S})"

# ---------------------------------------------------------------------------
# 3. 解析实例清单（保持 ALL_TARGETS 的固定顺序）
# ---------------------------------------------------------------------------
TA_ALIAS=(); TA_B=(); TA_A=()
IFS=';' read -r -a _TL <<< "$ALL_TARGETS"
for _t in "${_TL[@]}"; do
    [ -n "$_t" ] || continue
    _a="${_t%%|*}"; _rest="${_t#*|}"; _b="${_rest%%|*}"; _aa="${_rest#*|}"
    if [ -z "$_a" ] || [ -z "$_b" ] || [ -z "$_aa" ] || [ "$_b" = "$_aa" ]; then
        warn "实例行格式不对，已跳过：'${_t}'（应为 别名|bIP|aIP）"
        continue
    fi
    TA_ALIAS+=("$_a"); TA_B+=("$_b"); TA_A+=("$_aa")
done
unset _TL _t _a _b _aa _rest
[ "${#TA_ALIAS[@]}" -gt 0 ] || die "实例表为空，检查 ALL_TARGETS"

# -schema：all / 单个别名 / 逗号或空格分隔多个
REQ="${SCHEMA_ARG:-$DEFAULT_SCHEMA}"
case "$REQ" in all|ALL|All) REQ="$DEFAULT_SCHEMA" ;; esac

REQ_LIST="$(printf '%s' "$REQ" | tr ',' '\n' | tr ' ' '\n' | sed '/^$/d')"
[ -n "$REQ_LIST" ] || die "-schema 为空"

# 先校验：别名必须都存在
MISSING=""
while IFS= read -r _r; do
    [ -n "$_r" ] || continue
    _hit=0
    for _i in "${!TA_ALIAS[@]}"; do
        [ "${TA_ALIAS[$_i]}" = "$_r" ] && { _hit=1; break; }
    done
    [ "$_hit" = "1" ] || MISSING="${MISSING}${MISSING:+,}${_r}"
done <<< "$REQ_LIST"
[ -z "$MISSING" ] || die "-schema 里有未知实例：${MISSING}（可用：$(printf '%s' "${TA_ALIAS[*]}")）"

SEL_ALIAS=(); SEL_B=(); SEL_A=()
for _i in "${!TA_ALIAS[@]}"; do
    if printf '%s\n' "$REQ_LIST" | grep -qx "${TA_ALIAS[$_i]}"; then
        SEL_ALIAS+=("${TA_ALIAS[$_i]}"); SEL_B+=("${TA_B[$_i]}"); SEL_A+=("${TA_A[$_i]}")
    fi
done
unset _i _r _hit
[ "${#SEL_ALIAS[@]}" -gt 0 ] || die "没有可查的实例"

# ---------------------------------------------------------------------------
# 4. 目录与日志
# ---------------------------------------------------------------------------
if [ -z "$OUT_DIR" ]; then
    OUT_DIR="${EMAIL_BASE}/${TASKNAME}"
fi
RAW_DIR="${OUT_DIR}/raw"
mkdir -p "$OUT_DIR" "$RAW_DIR" || die "无法创建产物目录：$OUT_DIR"
RUN_LOG="${OUT_DIR}/run.log"
: > "$RUN_LOG" 2>/dev/null || true
MKLOG=1

ALL_TSV="${OUT_DIR}/longsql_all.tsv"
SUM_TSV="${OUT_DIR}/sum_inst.tsv"
REPORT_HTML="${OUT_DIR}/longsql_${STAMP}.html"
MAIL_HTML="${OUT_DIR}/longsql_mail.html"
ATTACH_FILE="${OUT_DIR}/${TASKNAME}.zip"

hr() { printf '%s\n' "----------------------------------------------------------"; }

# ---------------------------------------------------------------------------
# 5. 远端 SQL（头部 SET 必须发：zsql 是 SQL*Plus 兼容模式，
#    默认 LINESIZE=80 会把拼出来的长行折断，解析端只认行首是 LS|，折行后整条静默丢）
# ---------------------------------------------------------------------------
build_sql() {
cat <<SQL
SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 32767
SET FEEDBACK OFF
SET TRIMSPOOL ON
SELECT 'LS|'
    || TO_CHAR(t1.SID) || '|'
    || TO_CHAR(t1.SERIAL#) || '|'
    || NVL(t1.USERNAME, '-') || '|'
    || NVL(t1.MACHINE, '-') || '|'
    || NVL(t1.CLIENT_IP, '-') || '|'
    || REPLACE(NVL(t1.PROGRAM, '-'), '|', '/') || '|'
    || NVL(t1.STATUS, '-') || '|'
    || NVL(TO_CHAR(t1.LOGON_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') || '|'
    || NVL(TO_CHAR(t1.SQL_EXEC_START, 'YYYY-MM-DD HH24:MI:SS'), '-') || '|'
    || TO_CHAR(ROUND((SYSDATE - t1.SQL_EXEC_START) * 86400)) || '|'
    || REPLACE(NVL(t1.EVENT, '-'), '|', '/') || '|'
    || TO_CHAR(NVL(t1.WAIT_SID, 0)) || '|'
    || NVL(t1.SQL_ID, '-') || '|'
    || CASE WHEN t1.TYPE = 'USER'
             AND NVL(t1.USERNAME, '-') NOT IN ('SYS', 'SYSDBA', 'SYSTEM')
            THEN 'ALTER SYSTEM KILL SESSION ''' || TO_CHAR(t1.SID) || ',' || TO_CHAR(t1.SERIAL#) || ''';'
            ELSE '-' END || '|'
    || NVL(REPLACE(REPLACE(TRIM(t2.SQL_TEXT), '|', '/'), CHR(10), ' '),
           REPLACE(REPLACE(TRIM(NVL(t1.CURRENT_SQL, '-')), '|', '/'), CHR(10), ' '))
  FROM DV_SESSIONS t1
  LEFT JOIN DV_SQLS t2 ON t1.SQL_ID = t2.SQL_ID
 WHERE t1.TYPE = 'USER'
   AND t1.STATUS = 'ACTIVE'
   AND t1.SQL_EXEC_START IS NOT NULL
   AND t1.SQL_EXEC_START < SYSDATE - ${THRESH_S} / 86400
 ORDER BY t1.SQL_EXEC_START ASC;
SQL
}

PROBE_SQL="SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 200
SET FEEDBACK OFF
SELECT 'PROBE|' || TO_CHAR(COUNT(*)) FROM DV_SESSIONS;"

# ---------------------------------------------------------------------------
# 6. 单库采集
#    回填全局：CUR_NODE / CUR_IP / CUR_HOST / CUR_CONN / CUR_RC
# ---------------------------------------------------------------------------
ssh_ok() {
    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@$1" true >/dev/null 2>&1
}

resolve_zsql() {
    local ip="$1" p=""
    case "$ZSQL_BIN" in
        /*) printf '%s' "$ZSQL_BIN" ;;
        *)  p="$(ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
                  "bash -lc 'command -v ${ZSQL_BIN} 2>/dev/null'" 2>/dev/null \
                  | tr -d '\r' | grep -E '^/' | head -1)"
            printf '%s' "$p" ;;
    esac
}

# 探测连接串：能跑通 DV_SESSIONS 即算成功；成功时输出连接串（不带引号，远端直接当参数传）
probe_conn() {
    local ip="$1" rzsql="$2" cand out
    local IFS_SAVE="$IFS"
    IFS='|' read -r -a _C <<< "$CONN_CANDIDATES"
    IFS="$IFS_SAVE"
    for cand in "${_C[@]}"; do
        local send="${cand//\'/}"        # 远端词拆分后引号会变字面量，先剥掉
        out="$(printf '%s\n' "$PROBE_SQL" \
               | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
                 "${rzsql} ${send}" 2>&1 | tr -d '\r')"
        if printf '%s\n' "$out" | grep -q 'PROBE|'; then
            printf '%s' "$send"; return 0
        fi
        if printf '%s\n' "$out" | grep -qiE 'GS-00332|uds connection|Connection refused|errno: *111'; then
            printf 'ERR_REFUSED'
            return 1
        fi
    done
    printf 'ERR_LOGIN'
    return 1
}

collect_one() {
    local alias="$1" bip="$2" aip="$3"
    local -a ips=() nodes=()
    case "$NODE_PREF" in
        b) ips=("$bip"); nodes=("b") ;;
        a) ips=("$aip"); nodes=("a") ;;
        *) ips=("$bip" "$aip"); nodes=("b" "a") ;;
    esac

    CUR_NODE=""; CUR_IP=""; CUR_HOST=""; CUR_CONN=""; CUR_ZSQL=""
    local i ip nd rzsql conn hostname
    for i in "${!ips[@]}"; do
        ip="${ips[$i]}"; nd="${nodes[$i]}"
        if ! ssh_ok "$ip"; then
            warn "    [${alias}] ssh 不通：${SSH_USER}@${ip}（${nd} 节点）"
            continue
        fi
        rzsql="$(resolve_zsql "$ip")"
        if [ -z "$rzsql" ]; then
            warn "    [${alias}] ${ip} 找不到 ${ZSQL_BIN}（可用 ZSQL_BIN=/opt/gaussdb/app/zengine/bin/zsql 指定）"
            continue
        fi
        hostname="$(ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
                    'hostname -s 2>/dev/null || hostname' 2>/dev/null | tr -d '\r' | head -1)"
        conn="$(probe_conn "$ip" "$rzsql")"
        case "$conn" in
            ERR_REFUSED) warn "    [${alias}] ${ip} 实例未服务（UDS socket 被拒绝，errno 111）"; continue ;;
            ERR_LOGIN)   warn "    [${alias}] ${ip} zsql 登录失败（SYSDBA 两种写法均不通）"; continue ;;
        esac
        CUR_NODE="$nd"; CUR_IP="$ip"; CUR_HOST="${hostname:-$ip}"; CUR_CONN="$conn"
        CUR_ZSQL="$rzsql"
        break
    done
    [ -n "$CUR_IP" ]
}

# ---------------------------------------------------------------------------
# 7. 主流程：逐库采集
# ---------------------------------------------------------------------------
T0="$(date +%s)"
TOTAL_ROWS=0; TOTAL_CRIT=0; TOTAL_WARN=0; FAIL_CNT=0; MAX_ELAPSED=0; MAX_WHERE='-'
: > "$SUM_TSV"

printf '%s\n' "INSTANCE|NODE|SID|SERIAL|USERNAME|MACHINE|CLIENT_IP|PROGRAM|STATUS|LOGON_TIME|SQL_EXEC_START|ELAPSED_S|WAIT_EVENT|WAIT_SID|SQL_ID|KILL_STMT|SQL_TEXT" > "$ALL_TSV"

if [ "$DRY_RUN" = "1" ]; then
    hr
    info "试运行（-n）：以下为将要执行的远端动作，不实际连库"
    info "  阈值    : > ${THRESH_S}s 入报告；>=${WARN_S}s WARN；>=${CRIT_S}s CRIT"
    info "  节点策略: ${NODE_PREF}"
    for i in "${!SEL_ALIAS[@]}"; do
        a="${SEL_ALIAS[$i]}"; b="${SEL_B[$i]}"; aa="${SEL_A[$i]}"
        case "$NODE_PREF" in
            b) info "  ${a}: ssh ${SSH_USER}@${b} → zsql <conn> < longsql.sql（b 节点）" ;;
            a) info "  ${a}: ssh ${SSH_USER}@${aa} → zsql <conn> < longsql.sql（a 节点）" ;;
            *) info "  ${a}: ssh ${SSH_USER}@${b}（b）失败则回退 ssh ${SSH_USER}@${aa}（a）→ zsql <conn> < longsql.sql" ;;
        esac
    done
    hr
    info "将执行的 SQL："
    build_sql | sed 's/^/    /'
    exit 0
fi

hr
info "长 SQL 诊断开始"
info "  实例      : ${SEL_ALIAS[*]}（${#SEL_ALIAS[@]} 个）"
info "  节点策略  : ${NODE_PREF}（auto = b 优先，不通回退 a）"
info "  阈值      : > ${THRESH_S}s 入报告 | >=${WARN_S}s WARN | >=${CRIT_S}s CRIT"
info "  产物目录  : ${OUT_DIR}"
hr

SQL_TEXT="$(build_sql)"

for i in "${!SEL_ALIAS[@]}"; do
    AL="${SEL_ALIAS[$i]}"; bip="${SEL_B[$i]}"; aip="${SEL_A[$i]}"
    INST_TSV="${OUT_DIR}/longsql_${AL}.tsv"
    RAW_F="${RAW_DIR}/${AL}_longsql.txt"
    HDR='INSTANCE|NODE|SID|SERIAL|USERNAME|MACHINE|CLIENT_IP|PROGRAM|STATUS|LOGON_TIME|SQL_EXEC_START|ELAPSED_S|WAIT_EVENT|WAIT_SID|SQL_ID|KILL_STMT|SQL_TEXT'

    if ! collect_one "$AL" "$bip" "$aip"; then
        err "[${AL}] 全部候选节点均不可用（b=${bip} a=${aip}）"
        printf '%s\n' "$HDR" > "$INST_TSV"
        printf '%s|-|-|-|0|0|0|0|fail|节点全不可用\n' "$AL" >> "$SUM_TSV"
        FAIL_CNT=$((FAIL_CNT + 1))
        continue
    fi

    note=""
    if [ "$CUR_NODE" = "a" ] && [ "$NODE_PREF" = "auto" ]; then
        note="b 节点不可达，已回退 a"
        warn "[${AL}] ${note}（${CUR_IP} / ${CUR_HOST}）"
    fi

    # 远端查超时：有 timeout 才套
    TO=""
    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${CUR_IP}" \
        'command -v timeout >/dev/null 2>&1' 2>/dev/null && TO="timeout ${QUERY_TIMEOUT} "

    OUT="$(printf '%s\n' "$SQL_TEXT" \
           | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${CUR_IP}" \
             "${TO}${CUR_ZSQL} ${CUR_CONN}" 2>&1 | tr -d '\r')"
    printf '%s\n' "$OUT" > "$RAW_F"

    # 报错判定只认「非数据行」：SQL 文本里本来就可能有 ERROR / ORA- 这类业务词，
    # 直接全量 grep 会把正常结果误判成采集失败
    ERRLINE="$(printf '%s\n' "$OUT" | grep -av '^LS|' \
               | grep -aiE 'GS-[0-9]{5}|ERROR|ORA-[0-9]|Parse command error' | head -1)"
    if [ -n "$ERRLINE" ]; then
        err "[${AL}] 查询报错（${CUR_IP}），原文见 ${RAW_F}"
        printf '%s\n' "$ERRLINE" | sed 's/^/        /'
        printf '%s\n' "$HDR" > "$INST_TSV"
        printf '%s|%s|-|-|0|0|0|0|fail|%s\n' "$AL" "$CUR_NODE" \
            "$(printf '%s' "$ERRLINE" | sed 's/|/\//g')" >> "$SUM_TSV"
        FAIL_CNT=$((FAIL_CNT + 1))
        unset OUT ERRLINE TO
        continue
    fi

    # 解析：LS| 开头；按 SID 去重（LEFT JOIN 理论上可能因 DV_SQLS 同 SQL_ID 多行而重复）
    printf '%s\n' "$HDR" > "$INST_TSV"
    printf '%s\n' "$OUT" \
      | awk -F'|' -v inst="$AL" -v nd="$CUR_NODE" '
            $1 != "LS" { next }
            NF < 16 { next }
            { if (seen[$2]++) next
              printf "%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n",
                     inst, nd, $2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16 }
        ' | sort -t'|' -k12,12nr >> "$INST_TSV"

    ROWS=$(($(wc -l < "$INST_TSV") - 1))
    [ "$ROWS" -ge 0 ] || ROWS=0
    C_CRIT=$(awk -F'|' -v c="$CRIT_S" 'NR>1 && $12+0 >= c' "$INST_TSV" | wc -l)
    C_WARN=$(awk -F'|' -v w="$WARN_S" -v c="$CRIT_S" 'NR>1 && $12+0 >= w && $12+0 < c' "$INST_TSV" | wc -l)
    M_EL=$(awk -F'|' 'NR>1 && $12+0 > m { m=$12+0 } END{ if (m>0) printf "%d", m; else printf "0" }' "$INST_TSV")

    TOTAL_ROWS=$((TOTAL_ROWS + ROWS)); TOTAL_CRIT=$((TOTAL_CRIT + C_CRIT)); TOTAL_WARN=$((TOTAL_WARN + C_WARN))
    if [ "$M_EL" -gt "$MAX_ELAPSED" ]; then MAX_ELAPSED="$M_EL"; MAX_WHERE="${AL}"; fi

    printf '%s|%s|%s|%s|%s|%s|%s|%s|ok|%s\n' \
        "$AL" "$CUR_NODE" "$CUR_IP" "${CUR_HOST:-$CUR_IP}" "$ROWS" "$C_CRIT" "$C_WARN" "$M_EL" "$note" >> "$SUM_TSV"

    # 合并明细（跳过单库表头）
    [ "$ROWS" -gt 0 ] && tail -n +2 "$INST_TSV" >> "$ALL_TSV"

    if [ "$ROWS" -eq 0 ]; then
        ok "[${AL}] ${CUR_HOST:-$CUR_IP}（${CUR_NODE}/${CUR_IP}）无超过 ${THRESH_S}s 的活动 SQL"
    else
        ok "[${AL}] ${CUR_HOST:-$CUR_IP}（${CUR_NODE}/${CUR_IP}）命中 ${ROWS} 条：CRIT ${C_CRIT} / WARN ${C_WARN} / 最长 $(hum_sec "$M_EL")"
    fi
    unset OUT ROWS C_CRIT C_WARN M_EL TO
done
unset i

T1="$(date +%s)"
ELAPSED_ALL=$((T1 - T0))
hr
info "采集完成：命中 ${TOTAL_ROWS} 条（CRIT ${TOTAL_CRIT} / WARN ${TOTAL_WARN}），耗时 ${ELAPSED_ALL}s"

# ---------------------------------------------------------------------------
# 8. 生成人读报告 HTML
# ---------------------------------------------------------------------------
esc_html() { printf '%s' "${1:-}" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

emit_rows() {
    # $1 = 单库 tsv
    awk -F'|' -v W="$WARN_S" -v C="$CRIT_S" '
    function esc(s){ gsub(/&/,"\\&amp;",s); gsub(/</,"\\&lt;",s); gsub(/>/,"\\&gt;",s); return s }
    function hum(s,  h,m,ss){ s=int(s)
        if (s>=3600){ h=int(s/3600); m=int((s%3600)/60); return h "h" sprintf("%02d",m) "m" }
        if (s>=60){ m=int(s/60); ss=s%60; return m "m" sprintf("%02d",ss) "s" }
        return s "s" }
    NR>1 {
        el=$12+0
        lvl = (el>=C) ? "crit" : ((el>=W) ? "warn" : "info")
        txt=$17
        if (length(txt) > 600) txt = substr(txt,1,600) " ...(完整文本见附件 TSV)"
        # 指标行：列少而窄，窄窗口也不挤
        printf "<tr class=\"%s\"><td class=\"mono\">%s</td><td class=\"mono\">%s</td><td class=\"num %s-t\">%s</td><td>%s</td><td class=\"mono\">%s<br><span class=\"dim\">%s</span></td><td>%s</td><td>%s</td><td class=\"mono\">%s</td><td class=\"mono kill\">%s</td></tr>\n",
            lvl, $3, $4, lvl, hum(el), esc($5), esc($6), esc($7), esc($8), esc($13), esc($15), esc($16)
        # SQL 行：整行通栏；fixed 列宽下展开只长高、不改列宽（默认展开，可收起）
        printf "<tr class=\"%s sqlrow\"><td colspan=\"9\" class=\"sql\"><details open><summary>收起 / 展开 SQL（%d 字符）</summary><div class=\"sqltxt\">%s</div></details></td></tr>\n",
            lvl, length(txt), esc(txt)
    }' "$1"
}

{
cat <<'EOF'
<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<title>A7 ZAIN CRM Long SQL Check</title>
<style>
*{box-sizing:border-box}
body{font-family:-apple-system,"Segoe UI","Microsoft YaHei",sans-serif;margin:0;padding:0;color:#1f2937;background:#f6f7f9}
.wrap{max-width:1680px;margin:0 auto;padding:22px 28px 44px;background:#fff;min-height:100vh}
h1{font-size:20px;margin:0 0 4px}
.sub{color:#6b7280;font-size:12px;margin-bottom:16px}
.cards{display:flex;flex-wrap:wrap;gap:10px;margin:14px 0 18px}
.card{flex:1 1 170px;max-width:300px;border:1px solid #e5e7eb;border-radius:6px;padding:10px 12px;background:#fafafa}
.card .k{font-size:11px;color:#6b7280}
.card .v{font-size:18px;font-weight:600;margin-top:2px}
.crit{color:#a12020}.warn{color:#b45309}.info-c{color:#1f2937}.okc{color:#15803d}
/* table-layout:fixed + 固定列宽：展开/折叠只改行高，列宽和表头位置一律不动 */
table{border-collapse:collapse;width:100%;font-size:12px;table-layout:fixed}
th,td{border:1px solid #e5e7eb;padding:5px 7px;vertical-align:top;word-break:break-word;overflow-wrap:anywhere}
th{background:#f3f4f6;text-align:left;font-weight:600;white-space:nowrap}
tr.crit td{background:#fdf2f2}
tr.warn td{background:#fffbeb}
.mono{font-family:Consolas,Menlo,monospace;font-size:11px}
.num{text-align:right;white-space:nowrap}
.crit-t{color:#a12020;font-weight:600}
.warn-t{color:#b45309;font-weight:600}
.dim{color:#9ca3af;font-size:10px}
.sql{font-size:11px;line-height:1.65;padding:3px 8px 7px}
.sqlrow td{border-top:0}
.sqltxt{font-family:Consolas,Menlo,monospace;font-size:11px;color:#374151;padding:3px 0 1px;word-break:break-word;overflow-wrap:anywhere}
summary{cursor:pointer;color:#0f766e;font-size:11px;padding:1px 0;user-select:none;outline:none}
summary:hover{color:#0d9488}
.tw{overflow-x:auto}
.kill{color:#0f766e;font-size:11px}
.sec{margin-top:26px}
.sec h2{font-size:15px;margin:0 0 6px;padding-bottom:4px;border-bottom:2px solid #e5e7eb}
.empty{color:#6b7280;font-size:12px;padding:8px 0}
.note{background:#f9fafb;border-left:3px solid #d1d5db;padding:10px 12px;font-size:12px;color:#4b5563;margin-top:20px;line-height:1.8}
.note code{background:#eef2f7;padding:1px 4px;border-radius:3px}
.fail{color:#a12020;font-weight:600}
@media (max-width:1180px){.wrap{padding:16px}table{min-width:1000px}}
</style></head><body><div class="wrap">
EOF
printf '<h1>A7 ZAIN CRM 长 SQL 会话诊断</h1>\n'
printf '<div class="sub">生成时间 %s ｜ 执行机 %s ｜ 产物目录 <code>%s</code></div>\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$(hostname 2>/dev/null || echo pr-k8s01)" "$OUT_DIR"

# 汇总卡片
printf '<div class="cards">\n'
printf '  <div class="card"><div class="k">实例（成功/总数）</div><div class="v">%s/%s</div></div>\n' \
    "$((${#SEL_ALIAS[@]} - FAIL_CNT))" "${#SEL_ALIAS[@]}"
printf '  <div class="card"><div class="k">命中会话（&gt; %ss）</div><div class="v %s">%s</div></div>\n' \
    "$THRESH_S" "$([ "$TOTAL_ROWS" -gt 0 ] && echo info-c || echo okc)" "$TOTAL_ROWS"
printf '  <div class="card"><div class="k">CRIT（&ge; %ss）</div><div class="v %s">%s</div></div>\n' \
    "$CRIT_S" "$([ "$TOTAL_CRIT" -gt 0 ] && echo crit || echo okc)" "$TOTAL_CRIT"
printf '  <div class="card"><div class="k">WARN（&ge; %ss）</div><div class="v %s">%s</div></div>\n' \
    "$WARN_S" "$([ "$TOTAL_WARN" -gt 0 ] && echo warn || echo okc)" "$TOTAL_WARN"
printf '  <div class="card"><div class="k">最长已运行</div><div class="v">%s</div></div>\n' \
    "$([ "$MAX_ELAPSED" -gt 0 ] && echo "$(hum_sec "$MAX_ELAPSED") <span class=\"dim\">(${MAX_WHERE})</span>" || echo "-")"
printf '  <div class="card"><div class="k">采集失败实例</div><div class="v %s">%s</div></div>\n' \
    "$([ "$FAIL_CNT" -gt 0 ] && echo crit || echo okc)" "$FAIL_CNT"
printf '</div>\n'

# 分实例
printf '<div class="sec"><h2>分实例明细</h2>\n'
while IFS='|' read -r s_a s_nd s_ip s_host s_rows s_crit s_warn s_max s_st s_msg; do
    [ -n "${s_a:-}" ] || continue
    if [ "$s_st" = "fail" ]; then
        printf '<h3 class="fail">%s — 采集失败</h3>\n' "$s_a"
        printf '<div class="empty">原因：%s（b/a 节点均不可达或登录失败，详见 run.log）</div>\n' "$(esc_html "${s_msg:-未知}")"
        continue
    fi
    node_txt="${s_nd} 节点 / ${s_ip}"
    [ -n "${s_host:-}" ] && node_txt="${node_txt}（${s_host}）"
    printf '<h3>%s <span class="dim">· 采集节点 %s · 命中 %s 条（CRIT %s / WARN %s）· 最长 %s</span></h3>\n' \
        "$s_a" "$node_txt" "$s_rows" "$s_crit" "$s_warn" "$(hum_sec "$s_max")"
    if [ -n "${s_msg:-}" ]; then
        printf '<div class="empty">注意：%s</div>\n' "$(esc_html "$s_msg")"
    fi
    if [ "$s_rows" -eq 0 ]; then
        printf '<div class="empty">无超过 %ss 的活动 SQL。</div>\n' "$THRESH_S"
    else
        cat <<'EOF'
<div class="tw"><table>
<colgroup>
<col style="width:6%"><col style="width:8%"><col style="width:8%"><col style="width:10%">
<col style="width:17%"><col style="width:13%"><col style="width:16%"><col style="width:8%"><col style="width:14%">
</colgroup>
<thead><tr>
<th>SID</th><th>SERIAL#</th><th>已运行</th><th>用户</th><th>客户端 / IP</th>
<th>程序</th><th>等待事件</th><th>SQL_ID</th><th>KILL 语句</th>
</tr></thead><tbody>
EOF
        emit_rows "${OUT_DIR}/longsql_${s_a}.tsv"
        printf '</tbody></table></div>\n'
    fi
done < "$SUM_TSV"
printf '</div>\n'

cat <<EOF
<div class="note">
<b>口径说明（改逻辑前请先看这一段）</b><br>
· 数据源：<code>DV_SESSIONS</code>（63 字段）左连 <code>DV_SQLS</code>（SQL 文本，VARCHAR(8000)）。<br>
· 过滤：<code>TYPE='USER'</code> + <code>STATUS='ACTIVE'</code> + <code>SQL_EXEC_START &lt; SYSDATE - ${THRESH_S}/86400</code>；原参考 SQL 无过滤，会把 IN-ACTIVE 会话的历史 SQL 也列出来。<br>
· 时长：<code>(SYSDATE - SQL_EXEC_START) * 86400</code> 秒（产品文档「网络故障定位手段」口径）。<code>ELAPSED_TIME</code> 是会话<b>累计</b>统计微秒，不等于本条语句耗时，故不参与判定。<br>
· 左连原因：<code>DV_SQLS</code> 文档明确「只存 DML」，用 INNER JOIN 会静默丢掉 DDL 会话与 SQL_ID 为空的会话；未命中时回落到 <code>CURRENT_SQL</code>（1024 字节，只记 DML/DDL）。<br>
· KILL：仅为 <code>TYPE='USER'</code> 且非 SYS/SYSDBA/SYSTEM 的会话生成；后台/复制/JOB 会话恒为 <code>-</code>。SID 与 SERIAL# 必须成对，写错按 GS-00683 直接报错。<br>
· 节点：默认 b 节点优先，不通回退 a 节点（<code>--node a|b|auto</code> 可强制）；报告已写明实际采集节点。<br>
· 判定：<code>&ge;${WARN_S}s</code> WARN，<code>&ge;${CRIT_S}s</code> CRIT；退出码 0 正常 / 1 WARN / 2 CRIT / 3 采集失败。
</div>
</div>
</body></html>
EOF
} > "$REPORT_HTML"

[ -s "$REPORT_HTML" ] || die "报告生成失败：$REPORT_HTML"
ok "报告：${REPORT_HTML}（$(hsize "$(stat -c%s "$REPORT_HTML" 2>/dev/null || echo 0)")）"

# ---------------------------------------------------------------------------
# 9. 生成邮件正文（分实例各放前 BODY_TOP_N 条，SQL 折叠）
# ---------------------------------------------------------------------------
if [ "$TOTAL_ROWS" -eq 0 ] && [ "$FAIL_CNT" -eq 0 ]; then
    HEADLINE="各实例均未发现已运行超过 ${THRESH_S} 秒的活动 SQL（${#SEL_ALIAS[@]}/${#SEL_ALIAS[@]} 实例采集成功）。"
elif [ "$TOTAL_ROWS" -eq 0 ]; then
    HEADLINE="未发现超过 ${THRESH_S} 秒的活动 SQL，但有 ${FAIL_CNT} 个实例采集失败，请查看附件报告。"
else
    HEADLINE="共发现 ${TOTAL_ROWS} 个已运行超过 ${THRESH_S} 秒的活动 SQL（CRIT ${TOTAL_CRIT} / WARN ${TOTAL_WARN}），最长 $(hum_sec "$MAX_ELAPSED")（${MAX_WHERE}）。"
fi

TD="padding:5px 7px;border:1px solid #e5e7eb;font-size:12px"
TH="padding:5px 7px;border:1px solid #e5e7eb;font-size:12px;background:#f3f4f6;text-align:left;font-weight:600;white-space:nowrap"
MONO="font-family:Consolas,Menlo,monospace;font-size:11px"

{
printf '<div style="font-family:-apple-system,Segoe UI,Microsoft YaHei,sans-serif;color:#1f2937;font-size:13px;line-height:1.7;max-width:1080px">\n'
printf '<div style="font-size:16px;font-weight:600;margin-bottom:4px">A7 ZAIN CRM 长 SQL 会话诊断</div>\n'
printf '<div style="color:#6b7280;font-size:12px;margin-bottom:12px">%s ｜ 实例 %s ｜ 阈值 &gt; %ss（WARN &ge;%ss / CRIT &ge;%ss）</div>\n' \
    "$(date '+%Y-%m-%d %H:%M')" "$(printf '%s' "${SEL_ALIAS[*]}")" "$THRESH_S" "$WARN_S" "$CRIT_S"
printf '<div style="padding:8px 10px;background:%s;border-radius:4px;margin-bottom:14px">%s</div>\n' \
    "$([ "$TOTAL_CRIT" -gt 0 ] && echo '#fdf2f2' || echo '#f9fafb')" "$HEADLINE"

# 各实例计数
printf '<table style="border-collapse:collapse;margin-bottom:14px;table-layout:fixed;width:100%%"><thead><tr>'
printf '<th style="%s;width:11%%">实例</th><th style="%s;width:35%%">采集节点</th><th style="%s;width:11%%">命中</th><th style="%s;width:11%%">CRIT</th><th style="%s;width:11%%">WARN</th><th style="%s;width:21%%">最长</th>' \
    "$TH" "$TH" "$TH" "$TH" "$TH" "$TH"
printf '</tr></thead><tbody>\n'
while IFS='|' read -r s_a s_nd s_ip s_host s_rows s_crit s_warn s_max s_st s_msg; do
    [ -n "${s_a:-}" ] || continue
    if [ "$s_st" = "fail" ]; then
        printf '<tr><td style="%s">%s</td><td style="%s;color:#a12020">采集失败</td><td style="%s">-</td><td style="%s">-</td><td style="%s">-</td><td style="%s">-</td></tr>\n' \
            "$TD" "$s_a" "$TD" "$TD" "$TD" "$TD" "$TD"
        continue
    fi
    nt="${s_nd}/${s_ip}"
    [ -n "${s_msg:-}" ] && nt="${nt}（回退）"
    crit_style="$TD"; [ "${s_crit:-0}" -gt 0 ] && crit_style="$TD;color:#a12020;font-weight:600"
    printf '<tr><td style="%s">%s</td><td style="%s;%s">%s</td><td style="%s">%s</td><td style="%s">%s</td><td style="%s">%s</td><td style="%s">%s</td></tr>\n' \
        "$TD" "$s_a" "$TD" "$MONO" "$nt" "$TD" "$s_rows" "$crit_style" "$s_crit" "$TD" "$s_warn" "$TD" "$(hum_sec "$s_max")"
done < "$SUM_TSV"
printf '</tbody></table>\n'

# 分实例明细：每个实例最多 BODY_TOP_N 条，SQL 文本折叠（<details> 不被识别时降级为全展开，内容不丢）
if [ "$TOTAL_ROWS" -gt 0 ]; then
    printf '<div style="font-size:13px;font-weight:600;margin:16px 0 2px">分实例明细（每实例最多 %s 条）</div>\n' "$BODY_TOP_N"
    printf '<div style="color:#6b7280;font-size:12px;margin-bottom:4px">点「展开 SQL」看全文；未展开的与附件里的完整报告、TSV 一字不差。</div>\n'
    HIDDEN=0
    while IFS='|' read -r b_a b_nd b_ip b_host b_rows b_crit b_warn b_max b_st b_msg; do
        [ -n "${b_a:-}" ] || continue
        [ "$b_st" = "ok" ] || continue
        [ "${b_rows:-0}" -gt 0 ] || continue
        b_nt="${b_nd}/${b_ip}"
        [ -n "${b_msg:-}" ] && b_nt="${b_nt}（回退）"
        printf '<div style="font-size:13px;font-weight:600;margin:12px 0 4px">%s <span style="font-weight:400;color:#6b7280;font-size:12px">命中 %s 条 · CRIT %s / WARN %s · 节点 %s · 最长 %s</span></div>\n' \
            "$b_a" "$b_rows" "$b_crit" "$b_warn" "$b_nt" "$(hum_sec "$b_max")"
        printf '<table style="border-collapse:collapse;table-layout:fixed;width:100%%"><thead><tr>'
        printf '<th style="%s;width:5%%">#</th><th style="%s;width:15%%">SID/SERIAL#</th><th style="%s;width:10%%">已运行</th><th style="%s;width:13%%">用户</th><th style="%s;width:29%%">客户端</th><th style="%s;width:28%%">等待事件</th>' \
            "$TH" "$TH" "$TH" "$TH" "$TH" "$TH"
        printf '</tr></thead><tbody>\n'
        head -n "$((BODY_TOP_N + 1))" "${OUT_DIR}/longsql_${b_a}.tsv" | \
        awk -F'|' -v W="$WARN_S" -v C="$CRIT_S" -v td="$TD" -v thmono="$MONO" '
        function esc(s){ gsub(/&/,"\\&amp;",s); gsub(/</,"\\&lt;",s); gsub(/>/,"\\&gt;",s); return s }
        function hum(s,  h,m,ss){ s=int(s)
            if (s>=3600){ h=int(s/3600); m=int((s%3600)/60); return h "h" sprintf("%02d",m) "m" }
            if (s>=60){ m=int(s/60); ss=s%60; return m "m" sprintf("%02d",ss) "s" }
            return s "s" }
        NR>1 {
            el=$12+0
            col = (el>=C) ? "color:#a12020" : ((el>=W) ? "color:#b45309" : "color:#1f2937")
            txt=$17; tl=length(txt)
            n++
            printf "<tr><td style=\"%s;color:#6b7280\">%d</td><td style=\"%s;%s\">%s/%s</td><td style=\"%s;%s;font-weight:600;white-space:nowrap\">%s</td><td style=\"%s\">%s</td><td style=\"%s;%s\">%s<br>%s</td><td style=\"%s\">%s</td></tr>\n",
                td, n, td, thmono, $3, $4, td, col, hum(el), td, esc($5), td, thmono, esc($6), esc($7), td, esc($13)
            printf "<tr><td colspan=\"6\" style=\"%s;border-top:0;padding:0 7px 6px\"><details><summary style=\"cursor:pointer;color:#0f766e;font-size:11px;padding:2px 0\">展开 SQL（%d 字符）</summary><div style=\"%s;line-height:1.6;word-break:break-word;color:#374151;padding:4px 0 2px\">%s</div></details></td></tr>\n",
                td, tl, thmono, esc(txt)
        }'
        printf '</tbody></table>\n'
        [ "$b_rows" -gt "$BODY_TOP_N" ] && HIDDEN=$((HIDDEN + b_rows - BODY_TOP_N))
    done < "$SUM_TSV"
    if [ "$HIDDEN" -gt 0 ]; then
        printf '<div style="color:#6b7280;font-size:12px;margin-top:6px">正文按实例各截前 %s 条，其余 %s 条见附件报告与 TSV。</div>\n' "$BODY_TOP_N" "$HIDDEN"
    fi
fi

# 失败实例明细
if [ "$FAIL_CNT" -gt 0 ]; then
    printf '<div style="margin-top:12px;padding:8px 10px;background:#fdf0f0;border-radius:4px;color:#a12020;font-size:12px">采集失败 %s 个实例，原因见附件报告的「分实例明细」（节点不可达 / zsql 登录失败 / 查询报错）。</div>\n' "$FAIL_CNT"
fi

printf '<div style="margin-top:14px;color:#6b7280;font-size:12px;line-height:1.8">'
printf '· 附件 <b>%s</b> 内含：完整 HTML 报告（含 KILL 语句与未截断 SQL 文本）、各库 TSV 明细、raw 原始输出。<br>' "$(basename "$ATTACH_FILE")"
printf '· 时长口径 <code>(SYSDATE-SQL_EXEC_START)*86400</code> 秒；KILL 仅为 USER 会话生成，后台会话恒为 <code>-</code>。<br>'
printf '· 执行机产物目录 <code>%s</code>。' "$OUT_DIR"
printf '</div>\n</div>\n'
} > "$MAIL_HTML"

[ -s "$MAIL_HTML" ] || die "邮件正文生成失败：$MAIL_HTML"
ok "正文：${MAIL_HTML}（$(hsize "$(stat -c%s "$MAIL_HTML" 2>/dev/null || echo 0)")）"

# ---------------------------------------------------------------------------
# 10. 判定发信 & 打包
# ---------------------------------------------------------------------------
SHOULD_MAIL=0
case "$DO_MAIL" in
    never)  SHOULD_MAIL=0 ;;
    always) SHOULD_MAIL=1 ;;
    alarm)  { [ "$TOTAL_ROWS" -gt 0 ] || [ "$FAIL_CNT" -gt 0 ]; } && SHOULD_MAIL=1 || SHOULD_MAIL=0 ;;
esac

HAS_ATTACH=0
if [ "$SHOULD_MAIL" = "1" ]; then
    TMP_PKG="$(mktemp "/tmp/${TASKNAME}.XXXXXX")" || die "无法创建临时文件"
    rm -f "$TMP_PKG"
    if command -v zip >/dev/null 2>&1; then
        ( cd "$OUT_DIR" || exit 90
          zip -r -q "$TMP_PKG" . -x "$(basename "$ATTACH_FILE")" "run.log" )
        PKG_RC=$?
    else
        tar -czf "$TMP_PKG" -C "$OUT_DIR" --exclude="$(basename "$ATTACH_FILE")" --exclude="run.log" . 2>/dev/null
        PKG_RC=$?
    fi
    if [ "$PKG_RC" -eq 0 ] && [ -s "$TMP_PKG" ]; then
        mv -f "$TMP_PKG" "$ATTACH_FILE" || die "附件移动失败：$ATTACH_FILE"
        chmod 644 "$ATTACH_FILE" 2>/dev/null || true
        HAS_ATTACH=1
        ASIZE="$(stat -c%s "$ATTACH_FILE" 2>/dev/null || echo 0)"
        ok "附件：${ATTACH_FILE}（$(hsize "$ASIZE")）"
        [ "$ASIZE" -gt 9961472 ] && warn "附件超过 9.5 MB，部分邮件网关会拒收"
        unset ASIZE
    else
        rm -f "$TMP_PKG"
        warn "打包失败（rc=${PKG_RC}），本次仅发送正文（报告已落盘：${OUT_DIR}）"
    fi
    unset TMP_PKG PKG_RC
else
    case "$DO_MAIL" in
        never) info "已指定 -m，跳过打包与发信（报告已落盘：${OUT_DIR}）" ;;
        *)     info "本轮无命中且无采集失败：按 --mail-on-alarm 跳过打包与发信（报告已落盘：${OUT_DIR}）；要每轮都发加 -M" ;;
    esac
fi

# ---------------------------------------------------------------------------
# 11. 发信
# ---------------------------------------------------------------------------
MAIL_RC=0
if [ "$SHOULD_MAIL" != "1" ]; then
    :
else
    # 收件人：命令行 -r > 环境变量 > config.env 的 RECP_LIST
    if [ -z "${RECP_TO:-}" ] && [ -n "${RECP_LIST+x}" ]; then
        RECP_TO="$(IFS=';'; printf '%s' "${RECP_LIST[*]:-}")"
    fi
    [ -n "${RECP_TO:-}" ] || die "收件人为空：检查 ${CONFIG_ENV} 的 RECP_LIST，或用 -r 指定"
    RECP_CNT=$(( $(printf '%s' "$RECP_TO" | tr -cd ';' | wc -c) + 1 ))

    SMTP_SH=""
    for c in "${BIN_PATH}/smtp_send_mail.sh" "${SELF_DIR}/smtp_send_mail.sh" "${BIN_PATH}/../scripts/smtp_send_mail.sh"; do
        [ -f "$c" ] && { SMTP_SH="$c"; break; }
    done
    [ -n "$SMTP_SH" ] || die "找不到发信脚本 smtp_send_mail.sh（已查找：${BIN_PATH} / ${SELF_DIR}）"

    export EMAIL_SERVER_IP EMAIL_SERVER_PORT EMAIL_FROM EMAIL_LOGPATH
    export RECP_TO
    TITLE_SUF="${TOTAL_ROWS} over ${THRESH_S}s"
    [ "${FAIL_CNT:-0}" -gt 0 ] && TITLE_SUF="${TITLE_SUF}, ${FAIL_CNT} inst failed"
    export EMAIL_TITLE="A7 ZAIN CRM Long SQL Check $(date '+%Y-%m-%d %H:%M') (${TITLE_SUF})"
    export EMAIL_CONTENT="$MAIL_HTML"
    if [ "$HAS_ATTACH" = "1" ]; then export EMAIL_ATTACHMENT="$ATTACH_FILE"; else unset EMAIL_ATTACHMENT; fi

    info "--- 发送邮件（${RECP_CNT} 个收件人）---"
    ATTEMPT=1
    while : ; do
        SMTP_OUT="$( cd "$(dirname "$SMTP_SH")" && bash "./$(basename "$SMTP_SH")" 2>&1 )"
        MAIL_RC=$?
        printf '\n===== SMTP attempt %s %s =====\n%s\n' "$ATTEMPT" "$(date '+%Y-%m-%d %H:%M:%S')" "$SMTP_OUT" >> "$RUN_LOG"
        if [ "$MAIL_RC" -eq 0 ]; then
            printf '%s\n' "$SMTP_OUT" | grep -aE '收件人|附件|投递成功|结果:' | sed 's/^/    /'
            ok "邮件发送成功"
            break
        fi
        # rc=1 是参数/环境错误，重试无意义
        if [ "$MAIL_RC" -eq 1 ] || [ "$ATTEMPT" -ge 3 ]; then
            err "邮件发送失败，rc=${MAIL_RC}（完整输出见 ${RUN_LOG} 的 SMTP 段）"
            break
        fi
        warn "第 ${ATTEMPT} 次发信失败（rc=${MAIL_RC}），10s 后重试"
        sleep 10
        ATTEMPT=$((ATTEMPT + 1))
    done
    unset SMTP_OUT
fi

# ---------------------------------------------------------------------------
# 12. 清理历史任务目录
# ---------------------------------------------------------------------------
if [ "$PRUNE" = "1" ]; then
    info "--- 清理 ${KEEP_DAYS} 天前的历史任务目录 ---"
    OLD="$(find "$EMAIL_BASE" -mindepth 1 -maxdepth 1 -type d -name 'A7_Zain_CRM_LongSQL_*' \
             -mtime +"$KEEP_DAYS" 2>/dev/null | sort)"
    if [ -z "$OLD" ]; then
        info "    无超过 ${KEEP_DAYS} 天的目录"
    else
        printf '%s\n' "$OLD" | while IFS= read -r d; do
            case "$d" in
                "${EMAIL_BASE%/}"/A7_Zain_CRM_LongSQL_*)
                    if [ "$(readlink -f "$d" 2>/dev/null)" = "$(readlink -f "$OUT_DIR" 2>/dev/null)" ]; then
                        warn "    跳过当前任务目录：$d"; continue
                    fi
                    rm -rf -- "$d" && info "    已删除：$d" || warn "    删除失败：$d"
                    ;;
                *) warn "    跳过非预期路径：$d" ;;
            esac
        done
    fi
fi

# ---------------------------------------------------------------------------
# 13. 收尾
# ---------------------------------------------------------------------------
hr
info "汇总：实例 ${#SEL_ALIAS[@]} 个（失败 ${FAIL_CNT}）｜命中 ${TOTAL_ROWS} 条｜CRIT ${TOTAL_CRIT}｜WARN ${TOTAL_WARN}｜最长 $(hum_sec "$MAX_ELAPSED")"
info "报告：${REPORT_HTML}"
[ "$HAS_ATTACH" = "1" ] && info "附件：${ATTACH_FILE}"
case "$DO_MAIL" in
    never)       MAIL_STATE="未发送（-m）" ;;
    *) if [ "$SHOULD_MAIL" = "1" ]; then
           [ "$MAIL_RC" -eq 0 ] && MAIL_STATE="已发送 -> ${RECP_CNT:-?} 个收件人" || MAIL_STATE="发送失败（rc=${MAIL_RC}）"
       else MAIL_STATE="未发送（无告警，--mail-on-alarm）"; fi ;;
esac
info "邮件：${MAIL_STATE}"
hr

if [ "$FAIL_CNT" -gt 0 ]; then exit 3; fi
if [ "$TOTAL_CRIT" -gt 0 ]; then exit 2; fi
if [ "$TOTAL_WARN" -gt 0 ]; then exit 1; fi
exit 0

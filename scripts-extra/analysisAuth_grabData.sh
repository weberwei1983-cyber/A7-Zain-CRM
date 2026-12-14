#!/bin/bash
# =============================================================================
#  analysisAuth_grabData.sh — A7 ZAIN CRM 鉴权数据抓取（INGP_AUTH 9 表 DDL + CSV → 邮件）
#
#  执行环境 : 10.11.139.85，用户 bservice（ssh omm 免密登录数据库节点）
#  参照脚本 : generateWSRReport.sh（同目录、同参数风格、同发信重试与退出码约定）
#  依赖     : bash 4+ / ssh / scp / awk / sed / zip（缺失回退 tar.gz）
#             ${BIN_PATH}/smtp_send_mail.sh  （纯 bash SMTP 发信）
#             ${BIN_PATH}/config.env         （收件人 RECP_LIST、SMTP 参数）
#
#  用途
#    一次性抓取 INGP_AUTH 鉴权模型的核心 9 张表：表 DDL（含索引/注释）+ 全表数据
#    （每表一个 CSV），本地留存并打包 zip 邮件外发，供鉴权关系分析使用。
#
#  抓取清单（t0~t6，顺序固定）
#    t0  SYS_APP                 应用
#    t1  SYS_ACCOUNT             账号
#    t11 SYS_USER                用户
#    t12 SYS_COMPANY             公司
#    t2  SYS_ACCOUNT_ROLE_RELA   账号-角色关系
#    t3  SYS_ROLE                角色
#    t4  SYS_FUNCTION            功能（菜单/按钮）
#    t5  SYS_ROLE_FUNCTION_RELA  角色-功能关系
#    t6  SYS_GROUP               用户组
#
#  用法
#    ./analysisAuth_grabData.sh                    # 当前时间戳建任务目录，导出并发信
#    ./analysisAuth_grabData.sh -t A7_Auth_probe   # 指定任务名（同名目录清空重建）
#    ./analysisAuth_grabData.sh -n                 # 试运行：只打印 SQL/命令，不执行
#    ./analysisAuth_grabData.sh -m                 # 只导出打包，不发信
#    ./analysisAuth_grabData.sh --no-ddl           # 只导数据 CSV
#    ./analysisAuth_grabData.sh --exp-tables       # 实验：先试 EXP TABLES=（本环境会被拒，自动回退）
#    ./analysisAuth_grabData.sh --no-data          # 只导 DDL
#    ./analysisAuth_grabData.sh --max-rows 50000 --max-mb 64
#    ./analysisAuth_grabData.sh --mask             # 口令/证件/手机号脱敏（默认原样导出）
#    ./analysisAuth_grabData.sh --db-ip 10.11.139.120    # 强制节点（默认 b→a 回退）
#    ./analysisAuth_grabData.sh -r "a@x.com;b@y.com"     # 临时换收件人
#    ./analysisAuth_grabData.sh -p 7               # 历史任务目录保留 7 天（默认 3）
#    ./analysisAuth_grabData.sh -h                 # 帮助
#
#  产出（${LOCAL_DIR} = ${EMAIL_BASE}/${TASKNAME}）
#    ddl/INGP_AUTH_all_ddl.sql      9 表合并 DDL（EXP USERS= 整 schema 导出后筛选）
#    ddl/per_table/<表>.sql         每表一份，自带会话前言（CURRENT_SCHEMA 等）
#    csv/<表>.csv                   每表一个 CSV，UTF-8 带 BOM（Excel 直开），首行列名
#    _manifest.tsv                  表名/行数/列数/字节/状态/耗时
#    _README.txt                    导出口径与脱敏说明
#    email_body_<时间戳>.html       邮件正文（9 表汇总 + 失败清单）
#    ${TASKNAME}.zip                附件（ddl/ + csv/ + manifest + README，不含 log/）
#    log/analysisAuth_grabData.log  编排日志
#    status.tsv                     结构化结果
#
#  CSV 口径（详见 _README.txt）
#    · 字符串    ：双引号包裹，内部 " → ""，换行/回车 → 空格
#    · 日期/时间 ：TO_CHAR(...,'YYYY-MM-DD HH24:MI:SS')
#    · 数值      ：TO_CHAR() 十进制（含 BINARY_BIGINT / NUMBER）
#    · 布尔      ：TRUE / FALSE
#    · 二进制/LOB：空字段占位（保证列数对齐）
#    · NULL      ：空字段（不加引号）
#    · 每表行数与 SELECT COUNT(1) 逐表核对，不一致标 FAIL
#
#  退出码 : 0 全部成功 | 1 部分表/DDL 失败（仍发信，正文标注）
#           2 前置检查失败 | 3 发信失败
# =============================================================================

# 自举：保证跑在真正的 bash 里（POSIX 模式下 dash 缺少 ${var//} 等语法）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
# 不强制改 LC_ALL：SUSE 上 C.UTF-8 未必存在，强行设置会让 grep/sed 处理中文出错
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# ---------------------------------------------------------------------------
# 0. 环境变量（全部可用外部环境变量覆盖）
# ---------------------------------------------------------------------------
export SCRIPT_PATH="${SCRIPT_PATH:-/home/bservice/email}"    # 任务目录建在这里
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"        # 辅助脚本所在地

### 共享配置：收件人清单、SMTP 参数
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

### 目标库：INGP_AUTH 在 smc 实例。节点候选链 b → a（与 export_ddl.sh 同口径：b 优先）
DB_ALIAS="${DB_ALIAS:-smc}"
SCHEMA_NAME="${SCHEMA_NAME:-INGP_AUTH}"
CANDIDATE_IPS="${CANDIDATE_IPS:-10.11.139.121 10.11.139.120}"
SSH_USER="${SSH_USER:-omm}"
SSH_PORT="${SSH_PORT:-22}"
DB_LOGIN="${DB_LOGIN:-/ as SYSDBA}"
REMOTE_DIR="${REMOTE_DIR:-/home/omm/auth_export}"
ZSQL_REMOTE="${ZSQL_REMOTE:-zsql}"
ZSQL_FALLBACK="/opt/gaussdb/app/zengine/bin/zsql"
SSH_OPTS="-o ConnectTimeout=15 -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR"
KEEP_REMOTE=0            # 1=保留远端工作目录（--keep-remote）

### 抓取清单（顺序即 t0..t6 的呈现顺序，勿随意调整）
TABLE_LIST=(
    "SYS_APP"
    "SYS_ACCOUNT"
    "SYS_USER"
    "SYS_COMPANY"
    "SYS_ACCOUNT_ROLE_RELA"
    "SYS_ROLE"
    "SYS_FUNCTION"
    "SYS_ROLE_FUNCTION_RELA"
    "SYS_GROUP"
)

### 任务目录与产物路径
TS_NOW="$(date +%Y%m%d_%H%M%S)"
export EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"
export TASKNAME="${TASKNAME:-A7_Auth_Analysis_${TS_NOW}}"
export LOCAL_DIR="${LOCAL_DIR:-${EMAIL_BASE}/${TASKNAME}}"
export LOG_DIR="${LOCAL_DIR}/log"
export LOG_FILE="${LOG_DIR}/analysisAuth_grabData.log"
export DDL_DIR="${LOCAL_DIR}/ddl"
export DDL_TABLE_DIR="${DDL_DIR}/per_table"
export CSV_DIR="${LOCAL_DIR}/csv"
export MANIFEST="${LOCAL_DIR}/_manifest.tsv"
export README="${LOCAL_DIR}/_README.txt"
export STATUS_TSV="${LOCAL_DIR}/status.tsv"
export EMAIL_CONTENT="${LOCAL_DIR}/email_body_${TS_NOW}.html"
export EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"
export EMAIL_LOGPATH="${LOG_DIR}"
export TASKDIR="${SCRIPT_PATH}/${TASKNAME}"
# SCRIPT_PATH 与 EMAIL_BASE 相同时（当前默认就是），TASKDIR 与 LOCAL_DIR 是同一目录
if [ "${SCRIPT_PATH%/}" = "${EMAIL_BASE%/}" ]; then
    TASKDIR="${LOCAL_DIR}"
fi

### 邮件环境
export EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
export EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
export EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"
export EMAIL_TITLE="${EMAIL_TITLE:-A7 ZAIN CRM Authority Analysis Data ${TS_NOW}}"

### 收件人：唯一定义处是 config.env 的 RECP_LIST（与 generateWSRReport.sh 共用）
if [ -z "${RECP_LIST+x}" ]; then
    echo "错误：未从 ${CONFIG_ENV} 读取到 RECP_LIST（收件人清单只在 config.env 中定义）。" >&2
    echo "      请确认配置文件存在且可读，或显式 export RECP_TO=\"a@x.com;b@y.com\"。" >&2
    exit 2
fi
RECP_TO_DEFAULT="$(IFS=';'; printf '%s' "${RECP_LIST[*]:-}")"
export RECP_TO="${RECP_TO:-${RECP_TO_DEFAULT}}"
if [ -z "$RECP_TO" ]; then
    echo "错误：收件人为空，请检查 ${CONFIG_ENV} 的 RECP_LIST，或显式 -r 指定" >&2
    exit 2
fi
RECP_CNT=$(( $(printf '%s' "$RECP_TO" | tr -cd ';' | wc -c) + 1 ))
export RECP_CNT

### 其它可调参数
KEEP_DAYS="${KEEP_DAYS:-3}"
PRUNE_OLD=1              # 1=结束时清理超期任务目录（--no-prune 关闭）
CLEAN_DIR=1              # 1=同名任务目录先清空重建（--keep-old 关闭）
DO_DDL=1                 # 1=导 DDL（--no-ddl 关闭）
DO_DATA=1                # 1=导 CSV（--no-data 关闭）
DO_MAIL=1                # 0=不发信（-m）
DRY_RUN=0                # 1=只打印（-n）
MASK=0                   # 1=敏感列脱敏（--mask），默认原样导出
CSV_BOM=1                # 1=CSV 带 UTF-8 BOM（--no-bom 关闭）
MAX_ROWS="${MAX_ROWS:-0}"        # 单表行数上限，0=不限
EXP_TRY_TABLES="${EXP_TRY_TABLES:-0}"  # 1=先试 EXP TABLES=（本环境被拒，仅实验用）
MAX_MB="${MAX_MB:-128}"          # CSV 总体积上限（MB），0=不限
DDL_RETRY="${DDL_RETRY:-3}"      # EXP 失败重试次数
LOCK_FILE="/tmp/analysisAuth_grabData.lock"
MAIL_RETRY_MAX="${MAIL_RETRY_MAX:-5}"
MAIL_RETRY_INTERVAL="${MAIL_RETRY_INTERVAL:-300}"

### 只清理严格命名的任务目录，避免误删手工建的目录
PRUNE_PATTERN='A7_Auth_Analysis_[0-9A-Za-z._-]*'

# ---------------------------------------------------------------------------
# 1. 基础函数
# ---------------------------------------------------------------------------
MKLOG=0
log() {
    local lvl="$1"; shift
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] [${lvl}] $*"
    printf '%s\n' "$line"
    [ "$MKLOG" = "1" ] && [ -d "$LOG_DIR" ] && printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null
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

### 人类可读大小
hsize() {
    local n="${1:-0}" t
    if   [ "$n" -lt 1024 ];      then printf '%s B' "$n"
    elif [ "$n" -lt 1048576 ];   then printf '%s KB' "$(( (n + 512) / 1024 ))"
    else
        t=$(( (n * 10 + 524288) / 1048576 ))
        printf '%s.%s MB' "$((t / 10))" "$((t % 10))"
    fi
}

### 纯数字提取（去掉 \r、空格、非数字字符）
num_only() { printf '%s' "${1:-}" | tr -cd '0-9'; }

# ---------------------------------------------------------------------------
# 2. 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -t|--taskname)
            [ $# -ge 2 ] || die "$1 需要一个任务名"
            case "$2" in
                ''|*[!A-Za-z0-9._-]*) die "任务名只允许字母/数字/._-：'$2'" ;;
            esac
            TASKNAME="$2"
            LOCAL_DIR="${EMAIL_BASE}/${TASKNAME}"
            LOG_DIR="${LOCAL_DIR}/log"
            LOG_FILE="${LOG_DIR}/analysisAuth_grabData.log"
            DDL_DIR="${LOCAL_DIR}/ddl"
            DDL_TABLE_DIR="${DDL_DIR}/per_table"
            CSV_DIR="${LOCAL_DIR}/csv"
            MANIFEST="${LOCAL_DIR}/_manifest.tsv"
            README="${LOCAL_DIR}/_README.txt"
            STATUS_TSV="${LOCAL_DIR}/status.tsv"
            EMAIL_CONTENT="${LOCAL_DIR}/email_body_${TS_NOW}.html"
            EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"
            EMAIL_LOGPATH="${LOG_DIR}"
            TASKDIR="${SCRIPT_PATH}/${TASKNAME}"
            [ "${SCRIPT_PATH%/}" = "${EMAIL_BASE%/}" ] && TASKDIR="${LOCAL_DIR}"
            shift 2 ;;
        -o|--outdir)
            [ $# -ge 2 ] || die "$1 需要一个目录"
            EMAIL_BASE="${2%/}"
            LOCAL_DIR="${EMAIL_BASE}/${TASKNAME}"
            LOG_DIR="${LOCAL_DIR}/log"
            LOG_FILE="${LOG_DIR}/analysisAuth_grabData.log"
            DDL_DIR="${LOCAL_DIR}/ddl"
            DDL_TABLE_DIR="${DDL_DIR}/per_table"
            CSV_DIR="${LOCAL_DIR}/csv"
            MANIFEST="${LOCAL_DIR}/_manifest.tsv"
            README="${LOCAL_DIR}/_README.txt"
            STATUS_TSV="${LOCAL_DIR}/status.tsv"
            EMAIL_CONTENT="${LOCAL_DIR}/email_body_${TS_NOW}.html"
            EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"
            EMAIL_LOGPATH="${LOG_DIR}"
            TASKDIR="${SCRIPT_PATH}/${TASKNAME}"
            [ "${SCRIPT_PATH%/}" = "${EMAIL_BASE%/}" ] && TASKDIR="${LOCAL_DIR}"
            shift 2 ;;
        --db-ip)
            [ $# -ge 2 ] || die "$1 需要一个 IP"
            CANDIDATE_IPS="$2"; shift 2 ;;
        --schema)
            [ $# -ge 2 ] || die "$1 需要一个 schema 名"
            SCHEMA_NAME="$2"; shift 2 ;;
        --tables)
            [ $# -ge 2 ] || die "$1 需要空格分隔的表名（用引号包住）"
            read -r -a TABLE_LIST <<< "$2"
            [ "${#TABLE_LIST[@]}" -gt 0 ] || die "--tables 解析为空"
            shift 2 ;;
        --exp-tables) EXP_TRY_TABLES=1; shift ;;
        --max-rows)
            [ $# -ge 2 ] || die "$1 需要一个非负整数"
            case "$2" in ''|*[!0-9]*) die "--max-rows 必须是非负整数：'$2'" ;; esac
            MAX_ROWS="$2"; shift 2 ;;
        --max-mb)
            [ $# -ge 2 ] || die "$1 需要一个非负整数"
            case "$2" in ''|*[!0-9]*) die "--max-mb 必须是非负整数：'$2'" ;; esac
            MAX_MB="$2"; shift 2 ;;
        --mask)     MASK=1; shift ;;
        --no-bom)   CSV_BOM=0; shift ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -m|--no-mail) DO_MAIL=0; shift ;;
        --no-ddl)   DO_DDL=0; shift ;;
        --no-data)  DO_DATA=0; shift ;;
        --keep-remote) KEEP_REMOTE=1; shift ;;
        -r|--recp)
            [ $# -ge 2 ] || die "$1 需要收件人（分号分隔）"
            RECP_TO="$2"
            RECP_CNT=$(( $(printf '%s' "$RECP_TO" | tr -cd ';' | wc -c) + 1 ))
            shift 2 ;;
        -p|--prune-old)
            PRUNE_OLD=1
            if [ $# -ge 2 ] && [ -z "$(printf '%s' "$2" | tr -d '0-9')" ]; then
                KEEP_DAYS="$2"; shift 2
            else
                shift
            fi ;;
        --no-prune) PRUNE_OLD=0; shift ;;
        --keep-old) CLEAN_DIR=0; shift ;;
        --mail-retry)
            [ $# -ge 2 ] || die "$1 需要一个非负整数"
            case "$2" in ''|*[!0-9]*) die "重试次数必须是非负整数：'$2'" ;; esac
            MAIL_RETRY_MAX="$2"; shift 2 ;;
        --mail-retry-interval)
            [ $# -ge 2 ] || die "$1 需要一个非负整数秒"
            case "$2" in ''|*[!0-9]*) die "重试间隔必须是非负整数秒：'$2'" ;; esac
            MAIL_RETRY_INTERVAL="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

[ "$DO_DDL" = "1" ] || [ "$DO_DATA" = "1" ] || die "--no-ddl 与 --no-data 不能同时使用"

export TASKNAME LOCAL_DIR LOG_DIR LOG_FILE DDL_DIR DDL_TABLE_DIR CSV_DIR
export MANIFEST README STATUS_TSV EMAIL_CONTENT EMAIL_ATTACHMENT EMAIL_LOGPATH TASKDIR

# ---------------------------------------------------------------------------
# 3. 单实例锁
# ---------------------------------------------------------------------------
if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE" || die "无法创建锁文件：$LOCK_FILE"
    flock -n 9 || die "已有另一个 analysisAuth_grabData.sh 在运行（锁：$LOCK_FILE）"
fi

# ---------------------------------------------------------------------------
# 4. 目录准备（同名任务先归档日志，再清空重建）
# ---------------------------------------------------------------------------
is_task_dir() {
    case "${LOCAL_DIR%/}" in
        "${EMAIL_BASE%/}"/A7_Auth_Analysis_*) return 0 ;;
        *) return 1 ;;
    esac
}

ARCHIVE_NOTE=""; CLEAN_NOTE=""
if [ -d "$LOCAL_DIR" ] && [ "$DRY_RUN" = "0" ]; then
    if [ -s "$LOG_FILE" ]; then
        ARCH_DIR="${EMAIL_BASE%/}/.prevlog"
        if mkdir -p "$ARCH_DIR" 2>/dev/null \
           && cp -f "$LOG_FILE" "${ARCH_DIR}/${TASKNAME}.${TS_NOW}.log" 2>/dev/null; then
            ARCHIVE_NOTE="上一轮日志已归档：${ARCH_DIR}/${TASKNAME}.${TS_NOW}.log"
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
        CLEAN_NOTE="--keep-old：保留同名目录的历史文件（旧文件会被打进附件）"
    fi
fi

if [ "$DRY_RUN" = "0" ]; then
    mkdir -p "$LOCAL_DIR" "$LOG_DIR" "$DDL_DIR" "$DDL_TABLE_DIR" "$CSV_DIR" 2>/dev/null \
        || die "目录创建失败：$LOCAL_DIR / $LOG_DIR / $DDL_DIR / $CSV_DIR"
    : > "$LOG_FILE" 2>/dev/null || die "日志文件不可写：$LOG_FILE"
fi
MKLOG=1

[ -n "$ARCHIVE_NOTE" ] && info "$ARCHIVE_NOTE"
[ -n "$CLEAN_NOTE" ]   && info "$CLEAN_NOTE"

info "=========================================================="
info " A7 ZAIN CRM 鉴权数据抓取（INGP_AUTH）"
info " 执行主机   : $(hostname) ($(whoami))"
info " 任务名     : ${TASKNAME}"
info " 目标       : ${DB_ALIAS} / ${SCHEMA_NAME} / ${#TABLE_LIST[@]} 张表"
info " 节点候选   : ${CANDIDATE_IPS}（b 优先，失败自动回退）"
if [ "${TASKDIR%/}" = "${LOCAL_DIR%/}" ]; then
    info " 输出目录   : ${LOCAL_DIR}（任务目录与输出目录同一个）"
else
    info " 任务目录   : ${TASKDIR}"
    info " 输出目录   : ${LOCAL_DIR}"
fi
info " 日志       : ${LOG_FILE}"
info " 配置文件   : ${CONFIG_ENV}$( [ "$CONFIG_ENV_LOADED" = "1" ] && echo "（已加载）" || echo "（未找到，使用内置默认值）" )"
info " 收件人     : ${RECP_CNT} 个（${RECP_TO}）"
info " 导出范围   : DDL=$( [ "$DO_DDL" = 1 ] && echo 是 || echo 否 )  CSV=$( [ "$DO_DATA" = 1 ] && echo 是 || echo 否 )"
info " 脱敏       : $( [ "$MASK" = 1 ] && echo "开启（口令/证件/手机号）" || echo "关闭（原样导出）" )"
info " 行数上限   : $( [ "$MAX_ROWS" -gt 0 ] && echo "${MAX_ROWS} 行/表" || echo "不限" )  体积上限：$( [ "$MAX_MB" -gt 0 ] && echo "${MAX_MB} MB" || echo "不限" )"
[ "$DRY_RUN" = "1" ] && info " 模式       : DRY-RUN（只打印，不执行）"
info "=========================================================="

# ---------------------------------------------------------------------------
# 5. 前置检查 + 节点选择
# ---------------------------------------------------------------------------
info "--- 前置检查 ---"

find_helper() {
    local name="$1" d
    for d in "$BIN_PATH" "$SCRIPT_PATH" "$_SELF_DIR"; do
        [ -n "$d" ] && [ -f "${d}/${name}" ] && { printf '%s' "${d}/${name}"; return 0; }
    done
    return 1
}

SMTP_SH="$(find_helper smtp_send_mail.sh)"
if [ "$DO_MAIL" = "1" ]; then
    [ -n "$SMTP_SH" ] || die "找不到发信脚本 smtp_send_mail.sh
       已查找：${BIN_PATH} / ${SCRIPT_PATH} / ${_SELF_DIR}
       只导出不发信请加 -m。"
    [ -r "$SMTP_SH" ] || die "发信脚本不可读：$SMTP_SH"
    ok "发信脚本：$SMTP_SH"
fi

ARCHIVER="zip"
if ! command -v zip >/dev/null 2>&1; then
    ARCHIVER="tar"
    warn "未找到 zip，改用 tar.gz 打包"
    EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.tar.gz"
    export EMAIL_ATTACHMENT
fi
ok "打包工具：${ARCHIVER} -> $(basename "$EMAIL_ATTACHMENT")"

for c in ssh scp awk sed tr; do
    command -v "$c" >/dev/null 2>&1 || die "缺少依赖命令：$c"
done

### 远端封装
MODE="ssh"
rsh() {
    ssh $SSH_OPTS -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" "$1"
}
rlogin() {
    local q
    q="$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
    ssh $SSH_OPTS -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" "bash -lc '${q}'"
}
### zsql 会话：stdin 透传 SQL，登录串 DB_LOGIN（/ as SYSDBA）
zsql_do() {
    ssh $SSH_OPTS -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" "${REMOTE_ZSQL} '${DB_LOGIN}'"
}
rcopy() {
    scp $SSH_OPTS -P "$SSH_PORT" "${SSH_USER}@${DB_IP}:$1" "$2" >/dev/null 2>&1
}

### 单个候选节点三连检：ssh 互信 → zsql 存在 → 登录自测
probe_node() {
    local ip="$1" z out
    DB_IP="$ip"
    if ! rsh "echo OK" 2>/dev/null | grep -q '^OK'; then
        warn "  节点 ${ip}：ssh 互信不可用，跳过"
        return 1
    fi
    z="$(rlogin 'command -v zsql 2>/dev/null' 2>/dev/null | tr -d '\r' | head -1)"
    [ -n "$z" ] || z="$(rlogin "test -x ${ZSQL_FALLBACK} && echo ${ZSQL_FALLBACK}" 2>/dev/null | tr -d '\r' | head -1)"
    [ -n "$z" ] || z="$ZSQL_FALLBACK"
    if ! rsh "test -x '${z}'" 2>/dev/null; then
        warn "  节点 ${ip}：zsql 不存在（试过 ${z}），跳过"
        return 1
    fi
    REMOTE_ZSQL="$z"
    out="$(printf 'SELECT 1 AS PROBE_OK FROM SYS_DUMMY;\n' | zsql_do 2>&1 | tr -d '\r')"
    if printf '%s' "$out" | grep -qE 'GS-[0-9]{5}|ORA-[0-9]{5}'; then
        warn "  节点 ${ip}：登录自测失败（$(printf '%s' "$out" | grep -oE '(GS|ORA)-[0-9]{5}[^ ]*' | head -1)），跳过"
        return 1
    fi
    if ! printf '%s' "$out" | grep -q 'rows* fetched'; then
        warn "  节点 ${ip}：登录自测无有效输出，跳过"
        return 1
    fi
    ok "  节点 ${ip}：可用（zsql=${z}）"
    return 0
}

DB_IP=""; REMOTE_ZSQL=""
if [ "$DRY_RUN" = "1" ]; then
    DB_IP="$(printf '%s' "$CANDIDATE_IPS" | awk '{print $1}')"
    REMOTE_ZSQL="$ZSQL_FALLBACK"
    info "[DRY] 跳过节点探测，假定使用 ${DB_IP}"
else
    NODE_OK=0
    for ip in $CANDIDATE_IPS; do
        info "探测节点：${ip}"
        if probe_node "$ip"; then NODE_OK=1; break; fi
    done
    [ "$NODE_OK" = "1" ] || die "所有候选节点均不可用（${CANDIDATE_IPS}）"
fi
ok "目标节点：${DB_IP}    实例：${DB_ALIAS}    schema：${SCHEMA_NAME}"

### 远端工作目录（每次运行独立子目录，便于整目录清理）
RUN_TAG="$(printf '%s' "$TASKNAME" | tr -c 'A-Za-z0-9._-' '_')"
REMOTE_RUN="${REMOTE_DIR}/${RUN_TAG}"

if [ "$DRY_RUN" = "0" ]; then
    rsh "mkdir -p '${REMOTE_RUN}'" 2>/dev/null || die "远端目录创建失败：${REMOTE_RUN}"
    ok "远端工作目录：${REMOTE_RUN}"
fi

hr

# ---------------------------------------------------------------------------
# 6. 阶段一：DDL（EXP CONTENT=METADATA_ONLY FILETYPE=TXT，一次提交 9 张表）
# ---------------------------------------------------------------------------
T_ALL0=$(date +%s)
DDL_RC=0
DDL_BYTES=0
DDL_TB=0

### 结构化结果文件（DDL 段与 CSV 段共同写入）
: > "$STATUS_TSV" 2>/dev/null || true
printf 'stage\titem\tstatus\tdetail\n' >> "$STATUS_TSV" 2>/dev/null || true

build_table_csv_list() {
    local t out=""
    for t in "${TABLE_LIST[@]}"; do
        out="${out}${out:+,}${SCHEMA_NAME}.${t}"
    done
    printf '%s' "$out"
}

if [ "$DO_DDL" = "1" ]; then
    info "--- 阶段一：导出表 DDL（METADATA_ONLY / TXT）---"
    TBL_CSV="$(build_table_csv_list)"
    DDL_FILE_REMOTE="${REMOTE_RUN}/${SCHEMA_NAME}_all_ddl.sql"
    DDL_SQL="EXP TABLES=${TBL_CSV} CONTENT=METADATA_ONLY FILETYPE=TXT SKIP_COMMENTS=N LOG=\"${REMOTE_RUN}/ddl.log\" FILE=\"${DDL_FILE_REMOTE}\";"
    DDL_SQL_USERS="EXP USERS=${SCHEMA_NAME} CONTENT=METADATA_ONLY FILETYPE=TXT SKIP_COMMENTS=N LOG=\"${REMOTE_RUN}/ddl.log2\" FILE=\"${DDL_FILE_REMOTE}\";"
    # 本环境（GaussDB 100 / Zengine）不接受 EXP TABLES=<schema>.<table>,... （实测 GS-00601），
    # 故默认直接走 EXP USERS= 整 schema，导完再按目标表筛选；--exp-tables 可恢复先试 TABLES= 的行为。
    if [ "$EXP_TRY_TABLES" = "1" ]; then
        DDL_CANDS=("$DDL_SQL" "$DDL_SQL_USERS")
        info "EXP 顺序：① TABLES=（实验） ② USERS=（整 schema 回退）"
        info "  ① ${DDL_SQL}"
        info "  ② ${DDL_SQL_USERS}"
    else
        DDL_CANDS=("$DDL_SQL_USERS")
        info "EXP 语句（整 schema，导后按 ${#TABLE_LIST[@]} 张目标表筛选）：${DDL_SQL_USERS}"
    fi

    if [ "$DRY_RUN" = "1" ]; then
        info "[DRY] 将执行：printf '%s' \"\$DDL_TRY\" | zsql_do（共 ${#DDL_CANDS[@]} 套语句）"
        info "[DRY] 将回传：${REMOTE_RUN}/${SCHEMA_NAME}_all_ddl.sql → ${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql"
    else
        rsh "rm -f '${DDL_FILE_REMOTE}' '${REMOTE_RUN}/ddl.log' '${REMOTE_RUN}/ddl.log2'" >/dev/null 2>&1 || true
        RSIZE=0
        EXP_DONE=0
        EXP_CAND=0
        cand=0
        EXP_SCOPE=""
        for DDL_TRY in "${DDL_CANDS[@]}"; do
            cand=$((cand+1))
            n=0
            while [ "$n" -lt "$DDL_RETRY" ]; do
                n=$((n+1))
                info "  EXP 候选 ${cand} 第 ${n}/${DDL_RETRY} 次 ..."
                printf '%s\n' "$DDL_TRY" | zsql_do > "${LOCAL_DIR}/.ddl_exp.out" 2>&1
                RSIZE="$(num_only "$(rsh "wc -c < '${DDL_FILE_REMOTE}' 2>/dev/null" 2>/dev/null | tr -d ' \r' | head -1)")"
                if [ -n "$RSIZE" ] && [ "$RSIZE" -gt 0 ]; then
                    ok "  EXP 产出 ${RSIZE} 字节（候选 ${cand}）"
                    EXP_DONE=1
                    EXP_CAND=$cand
                    if [ "$DDL_TRY" = "$DDL_SQL_USERS" ]; then EXP_SCOPE="users"; else EXP_SCOPE="tables"; fi
                    break
                fi
                # 失败时必须把 zsql 的原始输出打出来，否则无从定位（首版就是丢了这段输出）
                warn "  未产出文件，zsql 输出（末 15 行）："
                tr -d '\r' < "${LOCAL_DIR}/.ddl_exp.out" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -15 | while IFS= read -r l; do info "    | $l"; done
                warn "  远端 EXP 日志（末 10 行）："
                rsh "tail -10 '${REMOTE_RUN}/ddl.log' '${REMOTE_RUN}/ddl.log2' 2>/dev/null" 2>/dev/null | while IFS= read -r l; do info "    | $l"; done
                # 语法错误（GS-0060x）重试也不会变好：直接放弃本候选，切下一套
                if tr -d '\r' < "${LOCAL_DIR}/.ddl_exp.out" 2>/dev/null | grep -qE 'GS-0060[0-9]'; then
                    warn "  语法错误（GS-0060x），本候选不再重试"
                    break
                fi
            done
            [ "$EXP_DONE" = "1" ] && break
            warn "  候选 ${cand} 全部尝试失败，切换下一套 EXP 语法"
        done
        DDL_EXP_TAIL="$(tr -d '\r' < "${LOCAL_DIR}/.ddl_exp.out" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -6)"

        if [ "$EXP_DONE" != "1" ] || [ "${RSIZE:-0}" -le 0 ]; then
            err "DDL 导出失败：两套 EXP 语法均未生成文件"
            [ -n "$DDL_EXP_TAIL" ] && printf '%s\n' "$DDL_EXP_TAIL" | while IFS= read -r l; do err "  zsql| $l"; done
            DDL_RC=1
        else
            if rcopy "${REMOTE_RUN}/${SCHEMA_NAME}_all_ddl.sql" "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql"; then
                DDL_BYTES="$(num_only "$(wc -c < "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql" 2>/dev/null)")"
                DDL_TB="$(grep -c '^CREATE TABLE' "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql" 2>/dev/null | tr -d ' ')"
                ok "  DDL 回传成功：$(hsize "${DDL_BYTES:-0}")，CREATE TABLE ${DDL_TB:-0} 处$( [ "${EXP_SCOPE:-tables}" = "users" ] && echo "（整 schema，稍后按目标表筛选）" || echo "（期望 ${#TABLE_LIST[@]}）" )"
                if [ "${EXP_SCOPE:-tables}" = "tables" ] && [ "${DDL_TB:-0}" -lt "${#TABLE_LIST[@]}" ]; then
                    warn "  DDL 表数少于期望，逐表核对："
                    for t in "${TABLE_LIST[@]}"; do
                        if grep -q "^CREATE TABLE \"${t}\"" "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql" 2>/dev/null; then
                            info "    ✓ ${t}"
                        else
                            err "    ✗ ${t}（DDL 中缺失）"
                            DDL_RC=1
                        fi
                    done
                fi
            else
                err "DDL 回传失败（scp）"
                DDL_RC=1
            fi
        fi
        rm -f "${LOCAL_DIR}/.ddl_exp.out" 2>/dev/null

        # 拆分成每表一份（自带会话前言，单文件可直接执行）
        if [ "$DDL_RC" = "0" ] && [ -s "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql" ]; then
            info "  拆分每表 DDL ..."
            awk -v outdir="$DDL_TABLE_DIR" -v keep="${TABLE_LIST[*]}" '
                BEGIN { kn = split(keep, KL, " "); for (i = 1; i <= kn; i++) K[KL[i]] = 1 }
                { L[NR] = $0 }
                END {
                    n = 0
                    for (i = 1; i <= NR; i++) {
                        if (L[i] ~ /^(DROP TABLE IF EXISTS|CREATE TABLE) "/) {
                            t = L[i]
                            sub(/^(DROP TABLE IF EXISTS|CREATE TABLE) "/, "", t)
                            sub(/".*/, "", t)
                            if (t == "" || seen[t]++) continue
                            n++; pos[n] = i; nm[n] = t        # ⚠️ 边界必须按全部表计算
                        }
                    }
                    if (n == 0) { print "NODDL" > "/dev/stderr"; exit 3 }
                    pre = ""
                    for (i = 1; i < pos[1]; i++) pre = pre L[i] "\n"
                    f = outdir "/_preamble.sql"; printf "%s", pre > f; close(f)
                    cnt = 0
                    for (k = 1; k <= n; k++) {
                        if (!(nm[k] in K)) continue             # 只写目标表，但区间仍用全量边界
                        f = outdir "/" nm[k] ".sql"
                        printf "%s", pre > f
                        e = (k < n) ? pos[k+1] - 1 : NR
                        for (i = pos[k]; i <= e; i++) print L[i] > f
                        close(f)
                        cnt++
                    }
                    print cnt
                }
            ' "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql" > "${LOCAL_DIR}/.split_n" 2>"${LOCAL_DIR}/.split_err"
            SPLIT_N="$(num_only "$(cat "${LOCAL_DIR}/.split_n" 2>/dev/null)")"
            if [ -n "$SPLIT_N" ] && [ "$SPLIT_N" -gt 0 ]; then
                ok "  已拆分 ${SPLIT_N} 张表的 DDL → ${DDL_TABLE_DIR}/"

                # 整 schema 回退时：合并版会含 72 张（含备份表），这里重建为「仅 9 张目标表」的干净版本
                if [ "${EXP_SCOPE:-tables}" = "users" ]; then
                    PL="$(wc -l < "${DDL_TABLE_DIR}/_preamble.sql" 2>/dev/null | tr -d ' ')"
                    PL="${PL:-0}"
                    : > "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql.new"
                    cat "${DDL_TABLE_DIR}/_preamble.sql" >> "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql.new" 2>/dev/null
                    for t in "${TABLE_LIST[@]}"; do
                        [ -s "${DDL_TABLE_DIR}/${t}.sql" ] || continue
                        tail -n "+$((PL + 1))" "${DDL_TABLE_DIR}/${t}.sql" >> "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql.new"
                    done
                    if [ -s "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql.new" ]; then
                        DDL_TB_FULL="${DDL_TB:-0}"
                        mv -f "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql.new" "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql"
                        DDL_BYTES="$(num_only "$(wc -c < "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql")")"
                        DDL_TB="$SPLIT_N"
                        info "  整 schema 导出：合并版已重建为仅 ${SPLIT_N} 张目标表（原 ${DDL_TB_FULL} 张已剔除）"
                    else
                        rm -f "${DDL_DIR}/${SCHEMA_NAME}_all_ddl.sql.new"
                    fi
                fi

                if [ "$SPLIT_N" -lt "${#TABLE_LIST[@]}" ]; then
                    err "  DDL 表数不足：拆出 ${SPLIT_N} / 期望 ${#TABLE_LIST[@]}"
                    for t in "${TABLE_LIST[@]}"; do
                        [ -s "${DDL_TABLE_DIR}/${t}.sql" ] || { err "    ✗ ${t}（缺少 DDL）"; DDL_RC=1; }
                    done
                fi
            else
                warn "  DDL 拆分未识别到表边界（$(cat "${LOCAL_DIR}/.split_err" 2>/dev/null | head -1)），仅保留合并版"
            fi
            rm -f "${LOCAL_DIR}/.split_n" "${LOCAL_DIR}/.split_err" 2>/dev/null
        fi
    fi
else
    info "--- 阶段一：按 --no-ddl 跳过 DDL 导出 ---"
fi

if [ "$DO_DDL" = "1" ] && [ "$DRY_RUN" = "0" ]; then
    printf 'ddl\t%s\t%s\tbytes=%s create_table=%s expect=%s\n' "$SCHEMA_NAME" \
        "$( [ "$DDL_RC" = "0" ] && echo ok || echo FAIL )" \
        "${DDL_BYTES:-0}" "${DDL_TB:-0}" "${#TABLE_LIST[@]}" >> "$STATUS_TSV"
fi

hr

# ---------------------------------------------------------------------------
# 7. 阶段二：数据（逐表 SELECT → 标准 CSV）
# ---------------------------------------------------------------------------
### 生成 SELECT 投影（按列类型分流，规避 BOOLEAN / BINARY_BIGINT 直接 || 的类型错误）
write_awk_proj() {
    cat > "$1" <<'AWK'
# 输入行：列名|类型     输出：一条 SELECT 的字段列表（不含 SELECT 前缀与 FROM）
BEGIN {
    FS = "|"
    if (mask == 1 && masklist != "") {
        k = split(masklist, A, " ")
        for (i = 1; i <= k; i++) mm[A[i]] = 1
    }
}
{
    name = $1
    type = toupper($2)
    gsub(/\(.*/, "", type)      # VARCHAR(32 BYTE) → VARCHAR
    sub(/[ \t].*/, "", type)    # DATE DEFAULT NULL → DATE
    gsub(/[ \t\r]+$/, "", type)
    if (NR > 1) printf "||','||"    # ⚠️ 必须用 || 串成一个字段：多列会被 zsql 用空格分列，CSV 就废了
    masked = (mask == 1 && (name in mm))
    if (masked) {
        printf "CASE WHEN \"%s\" IS NULL THEN '' ELSE '\"***\"' END", name
        next
    }
    if (type ~ /^(CHAR|VARCHAR|VARCHAR2|NCHAR|NVARCHAR|NVARCHAR2|STRING|TEXT|CLOB|NCLOB)$/) {
        printf "CASE WHEN \"%s\" IS NULL THEN '' ELSE '\"' || REPLACE(REPLACE(REPLACE(\"%s\",'\"','\"\"'),CHR(10),' '),CHR(13),' ') || '\"' END", name, name
    } else if (type ~ /^(DATE|DATETIME|TIMESTAMP|TIMESTAMPTZ|SMALLDATETIME)$/) {
        printf "CASE WHEN \"%s\" IS NULL THEN '' ELSE '\"' || TO_CHAR(\"%s\",'YYYY-MM-DD HH24:MI:SS') || '\"' END", name, name
    } else if (type ~ /^(BOOLEAN|BOOL)$/) {
        printf "CASE WHEN \"%s\" = TRUE THEN '\"TRUE\"' WHEN \"%s\" = FALSE THEN '\"FALSE\"' ELSE '' END", name, name
    } else if (type ~ /^(NUMBER|NUMERIC|DECIMAL|DEC|INT|INTEGER|BIGINT|SMALLINT|TINYINT|BYTEINT|FLOAT|DOUBLE|REAL|SERIAL|BINARY_BIGINT|BINARY_INTEGER|BINARY_DOUBLE|BINARY_FLOAT|BIT|MONEY)$/) {
        printf "CASE WHEN \"%s\" IS NULL THEN '' ELSE '\"' || REPLACE(TO_CHAR(\"%s\"),'\"','\"\"') || '\"' END", name, name
    } else {
        printf "''"              # 二进制/LOB/未知类型：空字段占位，保证列数对齐
    }
}
END {
    printf " FROM \"%s\".\"%s\"", sch, tbl
    if (maxr + 0 > 0) printf " WHERE ROWNUM <= %d", maxr
    printf ";\n"
}
AWK
}

### 从 zsql 输出中抽取 CSV 行（每行以 @R@ 开头；折行则拼接）
write_awk_rows() {
    cat > "$1" <<'AWK'
/^@R@/ { if (buf != "") print buf; buf = substr($0, 4); next }
/rows* fetched\./                    { next }
/^[[:space:]]*SQL>[[:space:]]*$/     { next }
/^[[:space:]]*$/                     { next }
/^[[:space:]]*-+[[:space:]]*$/       { next }
/GS-[0-9][0-9][0-9][0-9][0-9]|ORA-[0-9]/ { next }
{ if (buf != "") buf = buf $0 }        # 续行：zsql 按列宽折行，拼回同一行
END { if (buf != "") print buf }
AWK
}

### 敏感列清单（--mask 时生效；默认原样导出）
mask_columns_of() {
    case "$1" in
        SYS_ACCOUNT) printf 'LOGIN_PASS SALT' ;;
        SYS_USER)    printf 'ID_CARD_NUMBER MOBILE TELEPHONE_NUMBER FACSIMILE_TELEPHONE_NUMBER' ;;
        *)           printf '' ;;
    esac
}

AWK_PROJ="$(mktemp)"
AWK_ROWS="$(mktemp)"
write_awk_proj "$AWK_PROJ"
write_awk_rows "$AWK_ROWS"

TBL_OK=0; TBL_FAIL=0; TBL_ROWS=0; TBL_BYTES=0; FAIL_LIST=""
UNKNOWN_TYPES=""

: > "$MANIFEST" 2>/dev/null || true
printf 'table\trows\tcolumns\tbytes\tcost_s\tstatus\n' >> "$MANIFEST" 2>/dev/null || true

if [ "$DO_DATA" = "1" ]; then
    info "--- 阶段二：导出表数据为 CSV（${#TABLE_LIST[@]} 张）---"
    CSV_MB=0
    for t in "${TABLE_LIST[@]}"; do
        T0=$(date +%s)
        COLF="${LOCAL_DIR}/.cols.${t}"
        OUTF="${CSV_DIR}/${t}.csv"
        SQLF="${LOCAL_DIR}/.sel.${t}.sql"
        RAWF="${LOCAL_DIR}/.raw.${t}.txt"
        CNTF="${LOCAL_DIR}/.cnt.${t}.txt"

        # 1) 列元数据
        Q="$(printf "SELECT '@C@'||column_name||'|'||data_type FROM ADM_TAB_COLUMNS WHERE owner='%s' AND table_name='%s' ORDER BY column_id;" "$SCHEMA_NAME" "$t")"
        if [ "$DRY_RUN" = "1" ]; then
            info "[DRY] ${t}: ${Q}"
            info "[DRY] ${t}: 将生成 SELECT → ${OUTF}"
            continue
        fi
        printf '%s\n' "$Q" > "$SQLF"
        zsql_do < "$SQLF" 2>&1 | tr -d '\r' | grep '^@C@' | sed 's/^@C@//' > "$COLF"

        C_CNT=0
        [ -s "$COLF" ] && C_CNT="$(wc -l < "$COLF" | tr -d ' ')"

        if [ "${C_CNT:-0}" -eq 0 ]; then
            err "  ${t}：取不到列元数据（ADM_TAB_COLUMNS 无记录）"
            printf '%s\t0\t0\t0\t0\tFAIL: 列元数据缺失\n' "$t" >> "$MANIFEST"
            printf 'data\t%s\tFAIL\t列元数据缺失\n' "$t" >> "$STATUS_TSV"
            TBL_FAIL=$((TBL_FAIL+1)); FAIL_LIST="${FAIL_LIST} ${t}"
            rm -f "$COLF" "$SQLF" 2>/dev/null
            continue
        fi

        # 2) 生成 SELECT（前缀 @R@ 便于行边界判定）
        printf "SELECT '@R@'||" > "$SQLF"
        awk -v sch="$SCHEMA_NAME" -v tbl="$t" -v maxr="$MAX_ROWS" \
            -v mask="$MASK" -v masklist="$(mask_columns_of "$t")" \
            -f "$AWK_PROJ" "$COLF" >> "$SQLF"

        if [ ! -s "$SQLF" ]; then
            err "  ${t}：SELECT 生成失败"
            printf '%s\t0\t%s\t0\t0\tFAIL: SELECT 生成失败\n' "$t" "$C_CNT" >> "$MANIFEST"
            printf 'data\t%s\tFAIL\tSELECT 生成失败\n' "$t" >> "$STATUS_TSV"
            TBL_FAIL=$((TBL_FAIL+1)); FAIL_LIST="${FAIL_LIST} ${t}"
            rm -f "$COLF" "$SQLF" 2>/dev/null
            continue
        fi

        # 未知类型提示（占位列会输出空字段）
        awk -F'|' -v t="$t" '
            { ty = toupper($2); gsub(/\(.*/, "", ty); sub(/[ \t].*/, "", ty); gsub(/[ \t\r]+$/, "", ty)
              if (ty !~ /^(CHAR|VARCHAR|VARCHAR2|NCHAR|NVARCHAR|NVARCHAR2|STRING|TEXT|CLOB|NCLOB)$/ &&
                  ty !~ /^(DATE|DATETIME|TIMESTAMP|TIMESTAMPTZ|SMALLDATETIME)$/ &&
                  ty !~ /^(BOOLEAN|BOOL)$/ &&
                  ty !~ /^(NUMBER|NUMERIC|DECIMAL|DEC|INT|INTEGER|BIGINT|SMALLINT|TINYINT|BYTEINT|FLOAT|DOUBLE|REAL|SERIAL|BINARY_BIGINT|BINARY_INTEGER|BINARY_DOUBLE|BINARY_FLOAT|BIT|MONEY)$/)
                 printf "%s:%s ", t, $1 }
        ' "$COLF" >> "${LOCAL_DIR}/.unknown_types"

        # 3) 执行并抽行
        zsql_do < "$SQLF" 2>&1 | tr -d '\r' > "$RAWF"

        if grep -qE 'GS-[0-9]{5}|ORA-[0-9]{5}' "$RAWF"; then
            E="$(grep -oE '(GS|ORA)-[0-9]{5}[^\r]*' "$RAWF" | head -1 | cut -c1-160)"
            err "  ${t}：导出失败 —— ${E}"
            printf '%s\t0\t%s\t0\t0\tFAIL: %s\n' "$t" "$C_CNT" "$E" >> "$MANIFEST"
            printf 'data\t%s\tFAIL\t%s\n' "$t" "$E" >> "$STATUS_TSV"
            TBL_FAIL=$((TBL_FAIL+1)); FAIL_LIST="${FAIL_LIST} ${t}"
            rm -f "$COLF" "$SQLF" "$RAWF" 2>/dev/null
            continue
        fi

        : > "$OUTF"
        [ "$CSV_BOM" = "1" ] && printf '\xef\xbb\xbf' >> "$OUTF"
        awk -F'|' 'BEGIN{ORS=""} { if (NR>1) printf ","; printf "\"%s\"", $1 } END{printf "\n"}' "$COLF" >> "$OUTF"
        awk -f "$AWK_ROWS" "$RAWF" >> "$OUTF"

        ROWS_CSV=$(( $(wc -l < "$OUTF" | tr -d ' ') - 1 ))
        [ "$ROWS_CSV" -lt 0 ] && ROWS_CSV=0
        B_CSV="$(num_only "$(wc -c < "$OUTF" 2>/dev/null)")"

        # 4) 行数核对：优先 COUNT(*)，取不到退化用数据查询的 "N rows fetched"
        printf "SELECT '@N@'||TO_CHAR(COUNT(*)) FROM \"%s\".\"%s\";\n" "$SCHEMA_NAME" "$t" > "$CNTF"
        zsql_do < "$CNTF" 2>&1 | tr -d '\r' > "${CNTF}.raw"
        ROWS_DB="$(grep -o '@N@[0-9][0-9]*' "${CNTF}.raw" | head -1 | sed 's/@N@//')"
        ROWS_DB="$(num_only "$ROWS_DB")"
        ROWS_FETCH="$(grep -oE '[0-9]+ rows? fetched' "$RAWF" | tail -1 | grep -oE '^[0-9]+')"
        EXPECT="$ROWS_DB"
        [ -z "$EXPECT" ] && [ "$MAX_ROWS" -eq 0 ] && EXPECT="$ROWS_FETCH"
        if [ "$MAX_ROWS" -gt 0 ] && [ -n "$ROWS_DB" ] && [ "$ROWS_DB" -gt "$MAX_ROWS" ]; then
            EXPECT="$MAX_ROWS"
        fi

        ST="ok"; NOTE=""
        if [ -z "$EXPECT" ]; then
            ST="WARN"; NOTE=" COUNT 与 rows fetched 均未取到，跳行数核对"
        elif [ "$ROWS_CSV" -ne "$EXPECT" ]; then
            ST="FAIL"; NOTE=" 行数不符：CSV=${ROWS_CSV} 期望=${EXPECT}$( [ -n "$ROWS_DB" ] && echo "（DB=${ROWS_DB}）" || echo "（源自 rows fetched）" )"
        elif [ -z "$ROWS_DB" ]; then
            NOTE=" 行数按 rows fetched 核对（COUNT 未取到）"
        fi

        COST=$(( $(date +%s) - T0 ))
        if [ "$ST" = "ok" ]; then
            ok "  ${t}：${ROWS_CSV} 行 / ${C_CNT} 列 / $(hsize "${B_CSV:-0}") / ${COST}s${NOTE}"
            TBL_OK=$((TBL_OK+1))
        else
            warn "  ${t}：${ST}${NOTE}（CSV=${ROWS_CSV} 行 / ${C_CNT} 列 / $(hsize "${B_CSV:-0}") / ${COST}s）"
            [ "$ST" = "FAIL" ] && { TBL_FAIL=$((TBL_FAIL+1)); FAIL_LIST="${FAIL_LIST} ${t}"; }
        fi
        TBL_ROWS=$((TBL_ROWS + ROWS_CSV))
        TBL_BYTES=$((TBL_BYTES + B_CSV))
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$t" "$ROWS_CSV" "$C_CNT" "$B_CSV" "$COST" "$ST${NOTE}" >> "$MANIFEST"
        printf 'data\t%s\t%s\trows=%s db=%s cols=%s bytes=%s\n' "$t" "$ST" "$ROWS_CSV" "$ROWS_DB" "$C_CNT" "$B_CSV" >> "$STATUS_TSV"

        CSV_MB=$(( CSV_MB + B_CSV / 1048576 ))
        if [ "$MAX_MB" -gt 0 ] && [ "$CSV_MB" -ge "$MAX_MB" ]; then
            warn "  CSV 累计已达 ${CSV_MB} MB（上限 ${MAX_MB} MB），后续表不再导出"
            printf 'data\t-\tWARN\t体积触顶 %s MB，后续表已跳过\n' "$CSV_MB" >> "$STATUS_TSV"
            break
        fi

        rm -f "$COLF" "$SQLF" "$RAWF" "$CNTF" "${CNTF}.raw" 2>/dev/null
    done
else
    info "--- 阶段二：按 --no-data 跳过数据导出 ---"
fi

rm -f "$AWK_PROJ" "$AWK_ROWS" 2>/dev/null

# 未知类型汇总（出现即说明该列按空字段占位导出，需人工确认）
if [ -s "${LOCAL_DIR}/.unknown_types" ]; then
    UNKNOWN_TYPES="$(sort -u "${LOCAL_DIR}/.unknown_types" | tr '\n' ' ')"
    warn "未识别列类型（按空字段占位导出）：${UNKNOWN_TYPES}"
    printf 'data\t-\tWARN\t未识别类型：%s\n' "$UNKNOWN_TYPES" >> "$STATUS_TSV"
    mv -f "${LOCAL_DIR}/.unknown_types" "${LOCAL_DIR}/_unknown_types.txt" 2>/dev/null
else
    rm -f "${LOCAL_DIR}/.unknown_types" 2>/dev/null
fi

T_ALL=$(( $(date +%s) - T_ALL0 ))

# ---------------------------------------------------------------------------
# 8. README / 邮件正文
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "0" ]; then
    {
        printf '%s\n' "A7 ZAIN CRM 鉴权数据导出说明"
        printf '%s\n' "============================================================"
        printf '任务名   : %s\n' "$TASKNAME"
        printf '导出时间 : %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '执行主机 : %s (%s)\n' "$(hostname)" "$(whoami)"
        printf '目标实例 : %s  节点 %s   schema %s\n' "$DB_ALIAS" "$DB_IP" "$SCHEMA_NAME"
        printf '表数量   : %s 张\n' "${#TABLE_LIST[@]}"
        printf '行数上限 : %s\n' "$( [ "$MAX_ROWS" -gt 0 ] && echo "${MAX_ROWS} 行/表（超出截断）" || echo "不限（全表导出）" )"
        printf '脱敏     : %s\n' "$( [ "$MASK" = 1 ] && echo "开启（SYS_ACCOUNT.LOGIN_PASS/SALT、SYS_USER 证件与电话输出 ***）" || echo "关闭（原样导出，含口令散列与个人信息）" )"
        printf '\n%s\n' "文件清单"
        printf '%s\n' "------------------------------------------------------------"
        printf 'ddl/%s_all_ddl.sql  %s 表合并 DDL（EXP CONTENT=METADATA_ONLY FILETYPE=TXT）\n' "$SCHEMA_NAME" "${#TABLE_LIST[@]}"
        printf '%s\n' "ddl/per_table/<表>.sql        每表一份，含会话前言，可单独执行"
        printf '%s\n' "csv/<表>.csv                  每表一个，UTF-8$( [ "$CSV_BOM" = 1 ] && echo " 带 BOM" )，首行列名"
        printf '%s\n' "_manifest.tsv                 表名/行数/列数/字节/状态/耗时"
        printf '\n%s\n' "CSV 口径"
        printf '%s\n' "------------------------------------------------------------"
        printf '%s\n' "· 字符串列：双引号包裹，内部双引号转义为两个，换行/回车替换为空格"
        printf '%s\n' "· 日期时间：格式 YYYY-MM-DD HH24:MI:SS"
        printf '%s\n' "· 数值列  ：十进制文本（含 BINARY_BIGINT）"
        printf '%s\n' "· 布尔列  ：TRUE / FALSE"
        printf '%s\n' "· 二进制/LOB：输出空字段占位，仅保证列数对齐，内容不导出"
        printf '%s\n' "· NULL    ：空字段（不带引号）"
        printf '%s\n' "· 行序    ：无 ORDER BY 时数据库不保证顺序，如需稳定顺序请按主键自行排序"
        printf '%s\n' "· 行数核对：每表与 SELECT COUNT(1) 比对，不一致在 manifest 标 FAIL"
        printf '\n%s\n' "表序对照"
        printf '%s\n' "------------------------------------------------------------"
        printf '%s\n' "t0 SYS_APP / t1 SYS_ACCOUNT / t11 SYS_USER / t12 SYS_COMPANY"
        printf '%s\n' "t2 SYS_ACCOUNT_ROLE_RELA / t3 SYS_ROLE / t4 SYS_FUNCTION"
        printf '%s\n' "t5 SYS_ROLE_FUNCTION_RELA / t6 SYS_GROUP"
    } > "$README"
    ok "说明文件：$README"
fi

build_email_body() {
    local f="$1" ddl_row tbl_row t rows cols bytes st cost
    local ddl_txt="未导出"
    if [ "$DO_DDL" = "1" ]; then
        if [ "$DDL_RC" = "0" ]; then
            ddl_txt="成功（$(hsize "${DDL_BYTES:-0}")，${DDL_TB:-0} 张表）"
        else
            ddl_txt="<span style=\"color:#c00;font-weight:600\">失败（EXP/回传异常，详见 log 与 status.tsv）</span>"
        fi
    fi

    {
        printf '%s\n' '<!DOCTYPE html><html><head><meta charset="utf-8"></head>'
        printf '%s\n' "<body style=\"margin:0;padding:18px;background:#f5f6f8;font-family:'Microsoft YaHei',Arial,sans-serif;color:#222;font-size:13px;\">"
        printf '%s\n' '<div style="max-width:860px;margin:0 auto;background:#fff;border:1px solid #e2e5ea;border-radius:6px;overflow:hidden;">'
        printf '%s\n' '<div style="background:#1f3a5f;color:#fff;padding:16px 20px;">'
        printf '<div style="font-size:17px;font-weight:600;">A7 ZAIN CRM 鉴权数据导出（%s）</div>\n' "$SCHEMA_NAME"
        printf '<div style="opacity:.85;margin-top:4px;">任务 %s ｜ %s ｜ 节点 %s</div>\n' "$TASKNAME" "$(date '+%Y-%m-%d %H:%M:%S')" "$DB_IP"
        printf '%s\n' '</div><div style="padding:18px 20px;">'

        printf '%s\n' '<table style="width:100%;border-collapse:collapse;font-size:13px;">'
        printf '%s\n' '<tr><td style="padding:5px 8px;color:#666;width:110px;">目标实例</td><td style="padding:5px 8px;">'"${DB_ALIAS} / ${SCHEMA_NAME}"'</td></tr>'
        printf '%s\n' '<tr><td style="padding:5px 8px;color:#666;">DDL</td><td style="padding:5px 8px;">'"$ddl_txt"'</td></tr>'
        printf '%s\n' '<tr><td style="padding:5px 8px;color:#666;">CSV</td><td style="padding:5px 8px;">'"成功 ${TBL_OK} / 失败 ${TBL_FAIL} 张，合计 ${TBL_ROWS} 行，$(hsize "${TBL_BYTES:-0}")"'</td></tr>'
        printf '%s\n' '<tr><td style="padding:5px 8px;color:#666;">脱敏</td><td style="padding:5px 8px;">'"$( [ "$MASK" = 1 ] && echo "开启（口令/证件/电话 → ***）" || echo "关闭（<b>原样导出</b>，含口令散列与个人信息，请注意保管）" )"'</td></tr>'
        printf '%s\n' '<tr><td style="padding:5px 8px;color:#666;">耗时</td><td style="padding:5px 8px;">'"${T_ALL} 秒"'</td></tr>'
        printf '%s\n' '</table>'

        printf '%s\n' '<div style="margin:18px 0 8px;font-weight:600;font-size:14px;border-left:3px solid #1f3a5f;padding-left:8px;">各表导出明细</div>'
        printf '%s\n' '<table style="width:100%;border-collapse:collapse;font-size:12.5px;">'
        printf '%s\n' '<tr style="background:#eef2f7;"><th style="text-align:left;padding:6px 8px;border-bottom:1px solid #d7dde5;">表</th><th style="text-align:right;padding:6px 8px;border-bottom:1px solid #d7dde5;">行数</th><th style="text-align:right;padding:6px 8px;border-bottom:1px solid #d7dde5;">列数</th><th style="text-align:right;padding:6px 8px;border-bottom:1px solid #d7dde5;">大小</th><th style="text-align:center;padding:6px 8px;border-bottom:1px solid #d7dde5;">状态</th></tr>'

        if [ -s "$MANIFEST" ]; then
            while IFS="$(printf '\t')" read -r t rows cols bytes cost st; do
                [ "$t" = "table" ] && continue
                [ -z "$t" ] && continue
                local color="#137333"
                case "$st" in
                    FAIL*) color="#c00" ;;
                    WARN*) color="#b26a00" ;;
                esac
                printf '<tr><td style="padding:5px 8px;border-bottom:1px solid #f0f2f5;">%s</td><td style="padding:5px 8px;text-align:right;border-bottom:1px solid #f0f2f5;">%s</td><td style="padding:5px 8px;text-align:right;border-bottom:1px solid #f0f2f5;">%s</td><td style="padding:5px 8px;text-align:right;border-bottom:1px solid #f0f2f5;">%s</td><td style="padding:5px 8px;text-align:center;border-bottom:1px solid #f0f2f5;color:%s;">%s</td></tr>\n' \
                    "$t" "${rows:-0}" "${cols:-0}" "$(hsize "${bytes:-0}")" "$color" "$st"
            done < "$MANIFEST"
        else
            printf '%s\n' '<tr><td colspan="5" style="padding:10px;color:#c00;">本次未导出数据（--no-data）</td></tr>'
        fi
        printf '%s\n' '</table>'

        if [ -n "$FAIL_LIST" ] || [ "$DDL_RC" != "0" ]; then
            printf '%s\n' '<div style="margin:16px 0 6px;font-weight:600;font-size:14px;color:#c00;">失败项</div>'
            printf '<div style="background:#fdf1f1;border:1px solid #f3d2d2;border-radius:4px;padding:10px 12px;color:#a00;line-height:1.7;">%s<br>DDL：%s</div>\n' \
                "$(echo "${FAIL_LIST:-无}" | sed 's/^ *//')" "$ddl_txt"
        fi

        printf '%s\n' '<div style="margin-top:18px;color:#666;line-height:1.7;">附件 <b>'"$(basename "$EMAIL_ATTACHMENT")"'</b> 内含 ddl/ 与 csv/ 及 _README.txt（导出口径说明）。<br>CSV 为 UTF-8'"$( [ "$CSV_BOM" = 1 ] && echo " 带 BOM，可被 Excel 直接正确识别" )"'。</div>'
        printf '%s\n' '</div></div></body></html>'
    } > "$f"
}

if [ "$DRY_RUN" = "0" ]; then
    build_email_body "$EMAIL_CONTENT"
    ok "邮件正文：$EMAIL_CONTENT"
fi

hr

# ---------------------------------------------------------------------------
# 9. 打包
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "0" ]; then
    info "--- 打包附件 ---"
    rm -f "$EMAIL_ATTACHMENT" 2>/dev/null
    PK_ITEMS=""
    [ -d "$DDL_DIR" ] && [ "$DO_DDL" = "1" ] && PK_ITEMS="${PK_ITEMS} ddl"
    [ -d "$CSV_DIR" ] && [ "$DO_DATA" = "1" ] && PK_ITEMS="${PK_ITEMS} csv"
    [ -s "$MANIFEST" ] && PK_ITEMS="${PK_ITEMS} _manifest.tsv"
    [ -s "$README" ]   && PK_ITEMS="${PK_ITEMS} _README.txt"

    if [ -z "${PK_ITEMS// /}" ]; then
        err "没有可打包的产物"
    else
        if [ "$ARCHIVER" = "zip" ]; then
            ( cd "$LOCAL_DIR" && zip -q -r "$EMAIL_ATTACHMENT" $PK_ITEMS ) 2>/dev/null
        else
            ( cd "$LOCAL_DIR" && tar -czf "$EMAIL_ATTACHMENT" $PK_ITEMS ) 2>/dev/null
        fi
        if [ -s "$EMAIL_ATTACHMENT" ]; then
            ok "附件：$(basename "$EMAIL_ATTACHMENT")  $(hsize "$(num_only "$(wc -c < "$EMAIL_ATTACHMENT")")")  含${PK_ITEMS}"
        else
            err "打包失败：$EMAIL_ATTACHMENT"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 10. 发信（失败按 2/3/4 重试）
# ---------------------------------------------------------------------------
MAIL_RC=0
if [ "$DO_MAIL" = "1" ]; then
    if [ "$DRY_RUN" = "1" ]; then
        info "[DRY] 将调用：${SMTP_SH}  收件人=${RECP_TO}  附件=${EMAIL_ATTACHMENT}"
    elif [ ! -s "$EMAIL_ATTACHMENT" ]; then
        err "附件不存在或为空，跳过发信：$EMAIL_ATTACHMENT"
        MAIL_RC=3
    else
        info "--- 发送邮件 ---"
        export EMAIL_TITLE EMAIL_CONTENT EMAIL_ATTACHMENT EMAIL_LOGPATH
        export EMAIL_SERVER_IP EMAIL_SERVER_PORT EMAIL_FROM RECP_TO
        attempt=0
        while : ; do
            attempt=$((attempt+1))
            info "  发信第 ${attempt} 次（最多 $((MAIL_RETRY_MAX+1)) 次）..."
            sh "$SMTP_SH"
            MAIL_RC=$?
            [ "$MAIL_RC" = "0" ] && { ok "  发信成功"; break; }
            case "$MAIL_RC" in
                2|3|4) ;;
                *) err "  发信失败 rc=${MAIL_RC}（参数/环境错误，不重试）"; break ;;
            esac
            if [ "$attempt" -ge "$((MAIL_RETRY_MAX+1))" ]; then
                err "  发信重试已用尽（rc=${MAIL_RC}）"; break
            fi
            warn "  发信失败 rc=${MAIL_RC}，${MAIL_RETRY_INTERVAL} 秒后重试"
            sleep "$MAIL_RETRY_INTERVAL"
        done
    fi
else
    info "--- 按 -m 跳过发信 ---"
fi

# ---------------------------------------------------------------------------
# 11. 清理
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "0" ]; then
    if [ "$KEEP_REMOTE" = "0" ]; then
        rsh "rm -rf '${REMOTE_RUN}'" >/dev/null 2>&1 && info "已清理远端目录：${REMOTE_RUN}" \
            || warn "远端目录清理失败（可手工删）：${REMOTE_RUN}"
    else
        info "--keep-remote：保留远端目录 ${REMOTE_RUN}"
    fi

    if [ "$PRUNE_OLD" = "1" ]; then
        P_CNT=0
        while IFS= read -r d; do
            [ -z "$d" ] && continue
            [ "${d%/}" = "${LOCAL_DIR%/}" ] && continue
            if rm -rf "$d" 2>/dev/null; then P_CNT=$((P_CNT+1)); fi
        done <<EOF
$(find "$EMAIL_BASE" -mindepth 1 -maxdepth 1 -type d -name 'A7_Auth_Analysis_*' -mtime +"$KEEP_DAYS" 2>/dev/null)
EOF
        [ "$P_CNT" -gt 0 ] && info "已清理 ${P_CNT} 个超过 ${KEEP_DAYS} 天的历史任务目录"
    fi
fi

# ---------------------------------------------------------------------------
# 12. 汇总
# ---------------------------------------------------------------------------
hr
ST_DDL="$( [ "$DO_DDL" = 1 ] || echo "已跳过" )$( [ "$DO_DDL" = 1 ] && { if [ "$DRY_RUN" = 1 ]; then echo "未执行（DRY-RUN）"; elif [ "$DDL_RC" = 0 ]; then echo "成功（$(hsize "${DDL_BYTES:-0}")，${DDL_TB:-0} 张表）"; else echo "失败"; fi; } )"
ST_CSV="$( if [ "$DRY_RUN" = 1 ]; then echo "未执行（DRY-RUN）"; else echo "成功 ${TBL_OK} / 失败 ${TBL_FAIL}，合计 ${TBL_ROWS} 行，$(hsize "${TBL_BYTES:-0}")"; fi )"
ST_MAIL="$( if [ "$DO_MAIL" != 1 ]; then echo "未发送（-m）"; elif [ "$DRY_RUN" = 1 ]; then echo "未发送（DRY-RUN）"; elif [ "$MAIL_RC" = 0 ]; then echo "已发送（${RECP_CNT} 人）"; else echo "发送失败 rc=${MAIL_RC}"; fi )"

info "================== 本次结果 =================="
info " 任务目录 : $LOCAL_DIR"
info " DDL      : $ST_DDL"
info " CSV      : $ST_CSV"
info " 邮件     : $ST_MAIL"
info " 总耗时   : ${T_ALL} 秒"
info " 日志     : $LOG_FILE"
info "=============================================="

if [ "$DRY_RUN" = "1" ]; then
    exit 0
fi
if [ "$DO_MAIL" = "1" ] && [ "$MAIL_RC" != "0" ]; then
    exit 3
fi
if [ "$DDL_RC" != "0" ] || [ "$TBL_FAIL" -gt 0 ]; then
    exit 1
fi
exit 0

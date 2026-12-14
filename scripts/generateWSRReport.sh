#!/bin/bash
# =============================================================================
#  generateWSRReport.sh — A7 ZAIN CRM 多库 WSR 日报（导出 → 打包 → 邮件）
#
#  执行环境 : 10.11.139.85，用户 bservice
#  依赖     : ${BIN_PATH}/export_wsr.sh      （单库 WSR 导出器，跨机 ssh + zsql）
#             ${BIN_PATH}/smtp_send_mail.sh   （纯 bash SMTP 发信）
#             ${BIN_PATH}/check_GaussDB_status.sh （多库巡检采集，缺失则自动跳过巡检）
#             ${BIN_PATH}/check_GaussDB_tablespace.sh （表空间巡检，缺失则自动跳过）
#             ${BIN_PATH}/config.env          （共享配置：收件人、SMTP 参数；收件人缺失则报错退出）
#             bash 4+ / date / zip（缺失时自动回退 tar.gz）/ awk / sed
#             BIN_PATH 默认 /home/bservice/scripts；SCRIPT_PATH 只决定任务目录放哪
#
#  用法
#    ./generateWSRReport.sh                  # 导出「昨天」00~24 的 WSR 并发送邮件
#    ./generateWSRReport.sh -d 20261110      # 指定日期（yyyyMMdd）
#    ./generateWSRReport.sh -t 24            # 最近 24 小时（锚点=当前时刻，按整点对齐）：昨天 05:00 ~ 今天 05:00
#    ./generateWSRReport.sh -t 6             # 最近 6 小时（可写 6h）：05:05 触发 = 昨天 23:00 ~ 今天 05:00
#    ./generateWSRReport.sh -t 24 -n         # 配合 -n 先看窗口对不对
#    ./generateWSRReport.sh -schema csa,com  # 只导指定实例（逗号分隔，可一个或多个）；不传=全部
#    ./generateWSRReport.sh -schema com -n   # 配合 -n 先看筛出来的实例对不对
#    ./generateWSRReport.sh -n               # 试运行：只打印将要执行的命令，不动真格
#    ./generateWSRReport.sh -m               # 只导出 + 打包，不发邮件
#    ./generateWSRReport.sh --no-prune       # 不清理历史目录（默认清理 3 天前的，由 config.env KEEP_DAYS 决定）
#    ./generateWSRReport.sh -p 30            # 自定义保留天数（默认 3 天）
#    ./generateWSRReport.sh --keep-old       # 不清空同名任务目录（默认清空重建）
#    ./generateWSRReport.sh --no-ddl         # 只导 WSR，不导 DDL
#    ./generateWSRReport.sh --no-status      # 不做数据库巡检，邮件里不带巡检摘要
#    ./generateWSRReport.sh --no-tablespace  # 不做表空间巡检
#    ./generateWSRReport.sh --deep           # 巡检追加 --deep 项（段排行/统计信息/Flowable，慢）
#    ./generateWSRReport.sh --mail-retry 3   # 发信失败最多重试 3 次（默认 5 次，0=不重试）
#    ./generateWSRReport.sh --mail-retry-interval 60   # 重试间隔秒数（默认 300 秒 = 5 分钟）
#    ./generateWSRReport.sh -h               # 帮助
#
#  产出（都在 ${LOCAL_DIR} = ${EMAIL_BASE}/${TASKNAME} 下）
#    wsr/wsr_<库>_<起>_<止>.html    所选实例的 WSR 报告（不传 -schema 时 5 份；export_wsr.sh 产出）
#    ddl/<库>/<SCHEMA> ...          各实例 DDL（export_ddl.sh 产出，每实例一个子目录）
#    db_status/                     巡检产物（check_GaussDB_status.sh 产出），与 wsr/、ddl/ 同级
#      db_status_<库>.tsv           单库明细（机读长表：库/检查项/对象/指标/数值/级别/建议）
#      db_status_all.tsv            所选实例合并明细（默认全部 5 个）
#      db_status_<日期>.html        巡检报告（告警汇总 + 分实例明细）
#      db_status_email.html         邮件正文用的巡检摘要片段（只含告警）
#      summary.txt                  巡检计数（CRIT/WARN/UNKNOWN/STATUS_RC）
#    db_tablespace_status/          表空间巡检产物（check_GaussDB_tablespace.sh 产出），与上面三个目录同级
#      db_tablespace_status_<库>.tsv   单库表空间明细（含总/已用/剩余/使用率）
#      db_tablespace_status_all.tsv    所选实例合并明细（默认全部 5 个）
#      db_tablespace_status_<日期>.html  表空间报告（含单位判定依据）
#      db_tablespace_status_email.html   邮件用的表空间片段
#    email_body_<日期>.html         邮件正文（动态生成）
#    ${TASKNAME}.zip                邮件附件（含 wsr/ + ddl/ + 巡检产物，**不含 log/**）
#    status.tsv                     本次运行的结构化结果（WSR + DDL 两段）
#    ${WSR_LOG_FILE}                编排日志
#
#  执行顺序：WSR 全部导完 → DDL 全部导完 → 汇总 → 打包 → 发信
#            WSR 与 DDL 互不影响：任一库失败都只记该库失败，不中断其余
#
#  目录约定：SCRIPT_PATH=${EMAIL_BASE} 时，TASKDIR 与 LOCAL_DIR 是同一个目录
#            （都等于 ${EMAIL_BASE}/${TASKNAME}），status.tsv 直接落在报告目录里
#
#  保留策略：① 同名任务重跑时，先清空 ${LOCAL_DIR} 再重建，不留上一轮的 .bak/旧 html
#              （上一轮日志会被归档到 ${EMAIL_BASE}/.prevlog/，不丢排障线索；--keep-old 保留目录）
#            ② ${EMAIL_BASE}/A7_Zain_CRM_WSR_Report_<yyyyMMdd>00 目录只保留 KEEP_DAYS 天（默认 3），
#              每次运行结束时自动清理更早的（--no-prune 可关闭）；
#              改名前的 generateWSRReport<yyyyMMdd>00 目录同样按此策略清理
#
#  退出码 : 0 全部成功 | 1 WSR/DDL 部分失败，或巡检出现严重告警/采集失败
#           2 前置检查失败或 0 份报告 | 3 邮件发送失败
#           （巡检仅有「警告」不改变退出码，只在邮件摘要里体现，避免日常 85% 表空间把作业判失败）
#
#  发信容错（2026-11-24 新增）
#    现象：凌晨 SMTP 偶发「连接后未收到任何响应（端口假通 / 中间设备半开连接）」，
#          09:11 版 mt 报 rc=3 后整批 WSR 就没发出去（对方 6 小时后才补发）。
#    策略：仅对「连接/传输类」失败重试 —— rc=2 连接失败 / rc=3 协议或传输失败 /
#          rc=4 全部收件人被拒（可能是中继临时拒绝或灰名单）。
#          rc=1 参数环境错误不重试（重试也不会成功），rc=90 cd 失败同样不重试。
#    节奏：失败后等待 MAIL_RETRY_INTERVAL 秒（默认 300 = 5 分钟）再试，
#          最多重试 MAIL_RETRY_MAX 次（默认 5），即最多 1+5=6 次尝试。
#          ⚠️ 最坏情况发信段占用 25 分钟；凌晨批次无影响，交互调试可加 --mail-retry 0。
#    幂等：重试只重跑 smtp_send_mail.sh，不重新导出/打包，附件与正文完全不变。
# =============================================================================

# 自举：保证跑在「真正的 bash」里。
#   · dash/ksh 等非 bash：BASH_VERSION 为空，直接换 bash
#   · 用 `sh 脚本` 调用时，SUSE 的 /bin/sh 是 bash 的 POSIX 模式：会禁掉部分语法，
#     这里靠 `-o posix` 识别并重入（trace 不丢，参数原样带过去）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
# 不强制改 LC_ALL：SUSE 上 C.UTF-8 未必存在，强行设置会让 grep/sed 处理中文出错
# cron 的 PATH 极精简，这里补全常用路径（crontab 里也能直接跑）
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# ---------------------------------------------------------------------------
# 0. 环境变量（全部可用外部环境变量覆盖，正常不用改）
# ---------------------------------------------------------------------------
### 定义脚本目录（任务目录 TASKDIR 建在这里）
export SCRIPT_PATH="${SCRIPT_PATH:-/home/bservice/email}"
### 辅助脚本目录：export_wsr.sh / smtp_send_mail.sh 实际所在位置
### 与 SCRIPT_PATH 解耦——脚本放哪和任务目录放哪是两件事
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"

### 共享配置文件：收件人清单、SMTP 参数等集中放在这里，两个脚本共用
###   查找顺序：显式 CONFIG_ENV > ${BIN_PATH}/config.env > 脚本自身目录/config.env
###   文件不存在或未定义某项时，自动回落到下面脚本内置的默认值。
###   优先级：调用时显式 export 的变量 > config.env > 脚本内置默认值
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

### 定义任务目录：TASKNAME = A7_Zain_CRM_WSR_Report_ + 日期 + 时间
export DDATE="${DDATE:-$(date -d yesterday +%Y%m%d)}"
export TASKNAME="${TASKNAME:-A7_Zain_CRM_WSR_Report_${DDATE}00}"

### WSR 本地导出目录
export EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"
export LOCAL_DIR="${LOCAL_DIR:-${EMAIL_BASE}/${TASKNAME}}"
export LOG_DIR="${LOCAL_DIR}/log"
export WSR_LOG_FILE="${LOG_DIR}/${TASKNAME}.log"
export WSR_DIR="${LOCAL_DIR}/wsr"          # WSR 报告（html）落地目录
export DDL_DIR="${LOCAL_DIR}/ddl"          # DDL 导出落地目录，每个实例一个子目录
export STATUS_DIR="${LOCAL_DIR}/db_status"  # 巡检产物落地目录（与 wsr/、ddl/ 同级）
export TS_DIR="${LOCAL_DIR}/db_tablespace_status"  # 表空间巡检产物目录（同级）
export TASKDIR="${SCRIPT_PATH}/${TASKNAME}"          # 任务目录（SCRIPT_PATH 下）
# SCRIPT_PATH 与 EMAIL_BASE 相同时（当前默认就是），TASKDIR 与 LOCAL_DIR 本就是同一个目录，
# 直接对齐，避免后面出现"同一路径打印两行"
if [ "${SCRIPT_PATH%/}" = "${EMAIL_BASE%/}" ]; then
    TASKDIR="${LOCAL_DIR}"
fi

### WSR 快照开始时间、结束时间（yyyyMMddhh，hh 只能 00~23）
export SNAP_STARTTIME="${DDATE}00"
### 结束时间取「次日 00:00」，等价于覆盖 ${DDATE} 当天 00:00 ~ 24:00 的全部快照。
### 不能写成 ${DDATE}24：export_wsr.sh 的 check_time 会判 hh 非法（只允许 00~23）。
export DDATE_NEXT="${DDATE_NEXT:-$(date -d "${DDATE:0:4}-${DDATE:4:2}-${DDATE:6:2} +1 day" +%Y%m%d)}"
export SNAP_ENDTIME="${DDATE_NEXT}00"

### 窗口的人类可读描述（-t 会改这两项，报告/邮件正文里不要硬编码「00:00~24:00」）
export WINDOW_DESC="00:00 ~ 24:00"
export WINDOW_EDGE="次日 00:00 为右边界"
export HOURS_GIVEN=0
export DDATE_GIVEN_BY_ARG=0
### -t 的上限：7 天。防止手滑写成 -t 240 去导十天数据，把五个库一起拖慢。
export HOURS_MAX="${HOURS_MAX:-168}"
export HOURS="${HOURS:-24}"

### 邮件环境变量
export EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
export EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
export EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"

### 收件人清单
### 唯一定义处是 config.env 的 RECP_LIST，脚本内不再保留副本。
### 未加载到配置时直接报错，避免"改了 config.env 却仍在发旧地址"这种不一致。
if [ -z "${RECP_LIST+x}" ]; then
    echo "错误：未从 ${CONFIG_ENV} 读取到 RECP_LIST（收件人清单只在 config.env 中定义）。" >&2
    echo "      请确认配置文件存在且可读，或显式 export RECP_TO=\"a@x.com;b@y.com\"。" >&2
    exit 2
fi
RECP_TO_DEFAULT="$(IFS=';'; printf '%s' "${RECP_LIST[*]:-}")"
export RECP_TO="${RECP_TO:-${RECP_TO_DEFAULT}}"
# 此处 die 尚未定义（基础函数在第 1 节），直接用 echo 退出
if [ -z "$RECP_TO" ]; then
    echo "错误：收件人为空，请检查 ${CONFIG_ENV} 的 RECP_LIST，或显式 export RECP_TO" >&2
    exit 2
fi
RECP_CNT=$(( $(printf '%s' "$RECP_TO" | tr -cd ';' | wc -c) + 1 ))
export RECP_CNT

export EMAIL_TITLE="A7 ZAIN CRM WSR ${DDATE}"
export EMAIL_CONTENT="${LOCAL_DIR}/email_body_${DDATE}.html"
export EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"
export EMAIL_LOGPATH="${LOG_DIR}"

### 要导出的数据库清单：<WSR标识> <IP> <DDL别名>
###   WSR 标识：拼进 wsr_<标识>_<起>_<止>.html 文件名
###   DDL 别名：export_ddl.sh 的 schema 映射键；写 auto 或留空 = 自动发现 schema
###   （export_ddl.sh 的登记名是 platform 而不是 plt、his 未登记，所以这两台要单独给）
DB_LIST=(
    "csa 10.11.139.114 csa"
    "com 10.11.139.111 com"
    "his 10.11.139.123 auto"
    "plt 10.11.139.118 platform"
    "smc 10.11.139.120 smc"
)

### 实例筛选：-schema 传进来的原始串（空 = 导全部）；解析后统一收敛到 DB_LIST
SCHEMA_SEL=""

### 其它可调参数
KEEP_DAYS="${KEEP_DAYS:-3}"   # 历史目录保留天数，超期自动清理（config.env / -p 可覆盖）
PRUNE_OLD=1           # 1=每次运行结束清理超期目录（--no-prune 可关闭）
CLEAN_DIR=1           # 1=同名任务目录先清空再重建（--keep-old 可关闭）
DO_DDL=1              # 1=WSR 导出后继续导出各实例 DDL（--no-ddl 可关闭）
DO_STATUS=1           # 1=DDL 之后再做一轮数据库巡检（--no-status 可关闭）
DO_TABLESPACE=1       # 1=巡检之后再采集表空间（--no-tablespace 可关闭）
STATUS_DEEP=0         # 1=巡检追加 --deep 项（--deep 打开，开销大，只手工用）
DO_MAIL=1
DRY_RUN=0
LOCK_FILE="/tmp/generateWSRReport.lock"

### 发信重试：首发失败后等待 MAIL_RETRY_INTERVAL 秒再试，最多重试 MAIL_RETRY_MAX 次
###   MAIL_RETRY_MAX=0 表示不重试（只发一次），调试时可临时关掉
###   两个变量都可用环境变量覆盖，也可用 --mail-retry / --mail-retry-interval 传参
MAIL_RETRY_MAX="${MAIL_RETRY_MAX:-5}"
MAIL_RETRY_INTERVAL="${MAIL_RETRY_INTERVAL:-300}"

# 只认严格命名的任务目录：A7_Zain_CRM_WSR_Report_ + 10 位数字（yyyyMMdd + 00），
# 避免把手工建的、或名字相近的目录误删。
# ⚠️ 改 TASKNAME 前缀时必须同步改这里，否则「清空重建」和「KEEP_DAYS 清理」都会静默失效。
PRUNE_PATTERN='A7_Zain_CRM_WSR_Report_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
# 兼容改名前的旧目录：仍按同一策略清理，避免历史垃圾永久滞留
LEGACY_PATTERN='generateWSRReport[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'

# ---------------------------------------------------------------------------
# 1. 基础函数
# ---------------------------------------------------------------------------
MKLOG=0               # 日志文件可用后置 1

log() {
    local lvl="$1"; shift
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] [${lvl}] $*"
    printf '%s\n' "$line"
    [ "$MKLOG" = "1" ] && printf '%s\n' "$line" >> "$WSR_LOG_FILE" 2>/dev/null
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

### 从 WSR_LOG_FILE 中截取某个库的日志块（剔除 bash -x 跟踪行）
block_of() {
    awk -v tag="$1" '
        index($0, "===== BEGIN " tag " ") == 1 { inb=1; next }
        index($0, "===== END "   tag " ") == 1 { inb=0; next }
        inb && $0 !~ /^\+/ { print }
    ' "$WSR_LOG_FILE" 2>/dev/null
}

### 同上，取 DDL 段（标记前缀不同，避免和 WSR 段混淆）
block_of_ddl() {
    awk -v tag="$1" '
        index($0, "===== DDL BEGIN " tag " ") == 1 { inb=1; next }
        index($0, "===== DDL END "   tag " ") == 1 { inb=0; next }
        inb && $0 !~ /^\+/ { print }
    ' "$WSR_LOG_FILE" 2>/dev/null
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
                *) die "日期格式错误：'$2'，应为 yyyyMMdd" ;;
            esac
            date -d "${2:0:4}-${2:4:2}-${2:6:2}" +%Y%m%d >/dev/null 2>&1 \
                || die "不是有效日期：$2"
            DDATE="$2"
            DDATE_GIVEN_BY_ARG=1
            TASKNAME="A7_Zain_CRM_WSR_Report_${DDATE}00"
            LOCAL_DIR="${EMAIL_BASE}/${TASKNAME}"
            LOG_DIR="${LOCAL_DIR}/log"
            WSR_LOG_FILE="${LOG_DIR}/${TASKNAME}.log"
            WSR_DIR="${LOCAL_DIR}/wsr"          # 必须跟着重算，否则 -d 会把产物写到默认日期目录
            DDL_DIR="${LOCAL_DIR}/ddl"
            STATUS_DIR="${LOCAL_DIR}/db_status"
            TS_DIR="${LOCAL_DIR}/db_tablespace_status"
            TASKDIR="${SCRIPT_PATH}/${TASKNAME}"
            [ "${SCRIPT_PATH%/}" = "${EMAIL_BASE%/}" ] && TASKDIR="${LOCAL_DIR}"
            SNAP_STARTTIME="${DDATE}00"
            DDATE_NEXT="$(date -d "${DDATE:0:4}-${DDATE:4:2}-${DDATE:6:2} +1 day" +%Y%m%d)"
            SNAP_ENDTIME="${DDATE_NEXT}00"
            EMAIL_TITLE="A7 ZAIN CRM WSR ${DDATE}"
            EMAIL_CONTENT="${LOCAL_DIR}/email_body_${DDATE}.html"
            EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"
            EMAIL_LOGPATH="${LOG_DIR}"
            shift 2 ;;
        -t|--hours)
            [ $# -ge 2 ] || die "$1 需要小时数（如 24，或 24h）"
            _h="$2"
            case "$_h" in *[hH]) _h="${_h%[hH]}" ;; esac   # 允许 24h / 24H
            case "$_h" in
                ''|*[!0-9]*) die "小时数必须是正整数：'$2'（可写 24 或 24h）" ;;
            esac
            _h="$((10#$_h))"                               # 10# 防止 08/09 被当八进制
            [ "$_h" -ge 1 ] && [ "$_h" -le "$HOURS_MAX" ] \
                || die "小时数必须在 1~${HOURS_MAX} 之间：'$2'"
            HOURS="$_h"; HOURS_GIVEN=1; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -m|--no-mail) DO_MAIL=0; shift ;;
        -p|--prune-old)
            PRUNE_OLD=1
            if [ $# -ge 2 ] && [ -n "$(printf '%s' "$2" | tr -d '0-9')" ] ; then
                shift                      # 下一个参数不是数字，视为不带天数
            elif [ $# -ge 2 ]; then
                KEEP_DAYS="$2"; shift 2
            else
                shift
            fi ;;
        --no-prune) PRUNE_OLD=0; shift ;;
        --no-ddl)   DO_DDL=0; shift ;;
        --no-status) DO_STATUS=0; shift ;;
        --no-tablespace) DO_TABLESPACE=0; shift ;;
        --deep)     STATUS_DEEP=1; shift ;;
        --keep-old) CLEAN_DIR=0; shift ;;
        --mail-retry)
            [ $# -ge 2 ] || die "$1 需要一个数字参数（重试次数，0=不重试）"
            case "$2" in ''|*[!0-9]*) die "重试次数必须是非负整数：'$2'" ;; esac
            MAIL_RETRY_MAX="$2"; shift 2 ;;
        --mail-retry-interval)
            [ $# -ge 2 ] || die "$1 需要一个数字参数（重试间隔秒数）"
            case "$2" in ''|*[!0-9]*) die "重试间隔必须是非负整数秒：'$2'" ;; esac
            MAIL_RETRY_INTERVAL="$2"; shift 2 ;;
        -schema|--schema)
            [ $# -ge 2 ] || die "$1 需要实例名（逗号分隔，如 csa,com；可选：csa/com/his/plt/smc，all=全部）"
            SCHEMA_SEL="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

# ---------------------------------------------------------------------------
# 2.0 实例筛选（-schema / --schema）
# ---------------------------------------------------------------------------
# 不传 -schema：DB_LIST 原样保留，导出全部实例（既有行为，cron 不受影响）。
# 传 -schema：只保留指定实例。生效范围是**全链路**——因为 WSR/DDL/巡检/表空间都是
#   for 循环遍历 DB_LIST（或由它派生的 ALIAS_ARR），过滤一次，后面五段自动只处理选中实例，
#   邮件表格行数、status.tsv 段、巡检采集目标也一并收敛，不会出现「邮件写 2 个实例、
#   巡检却采了 5 个」这种口子。
#
# 解析规则（故意做宽松，少一类"格式不对就退出"的手滑）：
#   · 分隔符：逗号 / 分号 / 空格都认（-schema csa,com 与 -schema 'csa; com' 等价）
#   · 大小写不敏感（CSA 等同 csa），前后空白自动忽略
#   · 重复项自动去重
#   · all 或 *：显式表示全部，等同不传
#   · 名字写错（如 csa1）：直接报错退出，**不做静默忽略**
#     —— 少导一个库却照常发信，收件人只会看到"少了台实例"，很难发现是拼错
if [ -n "${SCHEMA_SEL:-}" ]; then
    [ "${#DB_LIST[@]}" -gt 0 ] || die "DB_LIST 为空，无法按 -schema 筛选实例"

    WANT_ALL=0; WANT_ARR=()
    for _tok in $(printf '%s' "$SCHEMA_SEL" | tr ',;' '  '); do
        _tok="$(printf '%s' "$_tok" | tr 'A-Z' 'a-z')"
        [ -n "$_tok" ] || continue
        case "$_tok" in
            all|'*') WANT_ALL=1; continue ;;
        esac
        _dup=0
        for _w in ${WANT_ARR[@]+"${WANT_ARR[@]}"}; do
            [ "$_w" = "$_tok" ] && { _dup=1; break; }
        done
        [ "$_dup" = "1" ] || WANT_ARR+=("$_tok")
    done

    if [ "$WANT_ALL" = "0" ]; then
        [ "${#WANT_ARR[@]}" -gt 0 ] \
            || die "-schema 没有解析出实例名：'${SCHEMA_SEL}'（用法：-schema csa,com；all=全部）"

        # 先全量校验名字，避免"过滤完才发现有拼错的"导致半截状态
        _valid=""
        for _item in "${DB_LIST[@]}"; do
            _a=""; _b=""; _c=""
            read -r _a _b _c <<< "$_item"
            _valid="${_valid}${_valid:+/}${_a}"
        done
        for _w in "${WANT_ARR[@]}"; do
            _hit=0
            for _item in "${DB_LIST[@]}"; do
                _a=""; _b=""; _c=""
                read -r _a _b _c <<< "$_item"
                [ "$_a" = "$_w" ] && { _hit=1; break; }
            done
            [ "$_hit" = "1" ] \
                || die "-schema 指定的实例不存在：'${_w}'（可选：${_valid}；all=全部）"
        done

        # 按 DB_LIST 的声明顺序过滤，不跟随用户输入顺序：
        # 邮件表格、status.tsv、日志的行序要跨次可对比，csa 永远在 com 前面
        _new=()
        for _item in "${DB_LIST[@]}"; do
            _a=""; _b=""; _c=""
            read -r _a _b _c <<< "$_item"
            for _w in "${WANT_ARR[@]}"; do
                [ "$_a" = "$_w" ] && { _new+=("$_item"); break; }
            done
        done
        DB_LIST=("${_new[@]}")
        unset _new
    fi

    if [ "$WANT_ALL" = "1" ]; then
        SCOPE_DESC="全部 ${#DB_LIST[@]} 个（-schema all）"
    else
        _al=""
        for _item in "${DB_LIST[@]}"; do
            _a=""; _b=""; _c=""
            read -r _a _b _c <<< "$_item"
            _al="${_al}${_al:+,}${_a}"
        done
        SCOPE_DESC="指定 ${#DB_LIST[@]} 个（${_al}）"
        unset _al
    fi
    unset WANT_ARR _tok _w _a _b _c _item _valid _hit _dup
else
    SCOPE_DESC="全部 ${#DB_LIST[@]} 个"
fi

# ---------------------------------------------------------------------------
# 2.1 最近 N 小时窗口（-t / --hours）
# ---------------------------------------------------------------------------
# 默认窗口是「${DDATE} 00:00 ~ 次日 00:00」，即自然日。
# 传 -t N 时改成「最近 N 小时」，锚点是**当前时刻**，两端按整点快照对齐（WSR 快照按小时切）：
#   -t 24，05:05 触发  → 昨天 05:00 ~ 今天 05:00
#   -t 24，23:30 触发  → 今天 23:00 ~ 昨天 23:00（跨日自动处理）
#   -t 6，  05:05 触发  → 昨天 23:00 ~ 今天 05:00
# 因为锚点是"现在"，改 cron 时间不用同步改参数；这与「把某个小时写死」的用法不同。
# -t 与 -d 互斥：-d 是"指定某一天"，-t 是"从此刻往回推"，两个锚点放一起没有意义。
#
# 取整规则：右端 = 当前整点（floor），左端 = 右端 - N 小时。N 为整数小时，
# 所以 floor(now) - N == floor(now - N)，直接对 now 做 -N hours 即可，不会差一分钟。
# 右端必须落在整点：export_wsr.sh 的 check_time 只认 yyyyMMddhh（hh 00~23）。
if [ "${HOURS_GIVEN:-0}" = "1" ]; then
    [ "${DDATE_GIVEN_BY_ARG:-0}" = "1" ] \
        && die "-t 与 -d 不能同时使用：-t 的锚点是当前时刻，-d 是指定日期，二者冲突"

    SNAP_ENDTIME="$(date +%Y%m%d%H)"                       # 现在，向下取整到整点
    SNAP_STARTTIME="$(date -d "-${HOURS} hours" +%Y%m%d%H)" # 右端 -N 小时
    # DDATE = 窗口左端日期：邮件标题、status.tsv、下游基线比对都靠它，保持"数据日"语义不变。
    # 例：-t 24 在 05:xx 跑，左端是昨天 05:00 → DDATE=昨天，与自然日口径的标题一致。
    DDATE="${SNAP_STARTTIME:0:8}"
    DDATE_NEXT="${SNAP_ENDTIME:0:8}"

    # 任务目录用窗口左端命名：${SNAP_STARTTIME} 是 10 位数字，
    # 与默认的 ..._${DDATE}00 同构（无 -t 时两者本来就相等），PRUNE_PATTERN 不需要动。
    TASKNAME="A7_Zain_CRM_WSR_Report_${SNAP_STARTTIME}"
    LOCAL_DIR="${EMAIL_BASE}/${TASKNAME}"
    LOG_DIR="${LOCAL_DIR}/log"
    WSR_LOG_FILE="${LOG_DIR}/${TASKNAME}.log"
    WSR_DIR="${LOCAL_DIR}/wsr"
    DDL_DIR="${LOCAL_DIR}/ddl"
    STATUS_DIR="${LOCAL_DIR}/db_status"
    TS_DIR="${LOCAL_DIR}/db_tablespace_status"
    TASKDIR="${SCRIPT_PATH}/${TASKNAME}"
    [ "${SCRIPT_PATH%/}" = "${EMAIL_BASE%/}" ] && TASKDIR="${LOCAL_DIR}"
    EMAIL_TITLE="A7 ZAIN CRM WSR ${DDATE}"
    EMAIL_CONTENT="${LOCAL_DIR}/email_body_${DDATE}.html"
    EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"
    EMAIL_LOGPATH="${LOG_DIR}"

    # 人类可读描述（报告头/邮件正文用，别在别处再硬编码 00:00~24:00）
    _sd="${SNAP_STARTTIME:4:2}-${SNAP_STARTTIME:6:2}"
    _ed="${SNAP_ENDTIME:4:2}-${SNAP_ENDTIME:6:2}"
    WINDOW_DESC="${_sd} ${SNAP_STARTTIME:8:2}:00 ~ ${_ed} ${SNAP_ENDTIME:8:2}:00，最近 ${HOURS} 小时"
    WINDOW_EDGE="右端按整点快照对齐"
fi

export DDATE TASKNAME LOCAL_DIR LOG_DIR WSR_LOG_FILE TASKDIR
export SNAP_STARTTIME SNAP_ENDTIME DDATE_NEXT
export WINDOW_DESC WINDOW_EDGE
export EMAIL_TITLE EMAIL_CONTENT EMAIL_ATTACHMENT EMAIL_LOGPATH

# ---------------------------------------------------------------------------
# 3. 单实例锁（防止 cron 与手工执行撞车）
# ---------------------------------------------------------------------------
if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE" || die "无法创建锁文件：$LOCK_FILE"
    flock -n 9 || die "已有另一个 generateWSRReport.sh 实例在运行（锁：$LOCK_FILE）"
fi

# ---------------------------------------------------------------------------
# 4. 目录准备
# ---------------------------------------------------------------------------
# 同名任务重跑：先把上一轮日志归档到 ${EMAIL_BASE}/.prevlog/（任务目录外面），
# 再把任务目录整个清空重建 —— 避免上一轮的 .bak 报告、旧 html、过期 zip 混进本次附件。
# 归档位置刻意放在 LOCAL_DIR 之外：目录要干净，但排障线索不该丢。
is_task_dir() {
    case "${LOCAL_DIR%/}" in
        "${EMAIL_BASE%/}"/${PRUNE_PATTERN}) return 0 ;;
        *) return 1 ;;
    esac
}

ARCHIVE_NOTE=""; CLEAN_NOTE=""
if [ -d "$LOCAL_DIR" ]; then
    if [ -s "$WSR_LOG_FILE" ] && [ "$DRY_RUN" = "0" ]; then
        ARCH_DIR="${EMAIL_BASE%/}/.prevlog"
        if mkdir -p "$ARCH_DIR" 2>/dev/null \
           && cp -f "$WSR_LOG_FILE" "${ARCH_DIR}/${TASKNAME}.$(date +%Y%m%d%H%M%S).log" 2>/dev/null; then
            ARCHIVE_NOTE="上一轮日志已归档：${ARCH_DIR}/${TASKNAME}.<时间戳>.log"
        else
            ARCHIVE_NOTE="[WARN] 上一轮日志归档失败（${ARCH_DIR} 不可写），继续"
        fi
    fi

    if [ "$CLEAN_DIR" = "1" ] && [ "$DRY_RUN" = "0" ] && is_task_dir; then
        CLEAN_CNT="$(find "$LOCAL_DIR" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
        if [ "${CLEAN_CNT:-0}" -gt 0 ]; then
            CLEAN_SZ="$(du -sh "$LOCAL_DIR" 2>/dev/null | awk '{print $1}')"
            if find "$LOCAL_DIR" -mindepth 1 -delete 2>/dev/null; then
                CLEAN_NOTE="已清空同名任务目录（${CLEAN_CNT} 项，${CLEAN_SZ:-?}）"
            else
                CLEAN_NOTE="[WARN] 任务目录清空未完全成功，检查属主：${LOCAL_DIR}"
            fi
        fi
    elif [ "$CLEAN_DIR" = "0" ] && [ "$DRY_RUN" = "0" ]; then
        CLEAN_NOTE="--keep-old：保留同名目录的历史文件（旧 .bak 会被打进附件）"
    fi
fi

mkdir -p "$LOCAL_DIR" "$LOG_DIR" "$TASKDIR" "$WSR_DIR" "$DDL_DIR" 2>/dev/null \
    || die "目录创建失败：$LOCAL_DIR / $LOG_DIR / $TASKDIR / $WSR_DIR / $DDL_DIR"
[ -w "$LOCAL_DIR" ] && [ -w "$LOG_DIR" ] && [ -w "$WSR_DIR" ] && [ -w "$DDL_DIR" ] \
    || die "目录不可写（检查属主）：$LOCAL_DIR / $LOG_DIR / $WSR_DIR / $DDL_DIR"

: > "$WSR_LOG_FILE" 2>/dev/null || die "日志文件不可写：$WSR_LOG_FILE"
MKLOG=1

[ -n "$ARCHIVE_NOTE" ] && info "$ARCHIVE_NOTE"
[ -n "$CLEAN_NOTE" ]   && info "$CLEAN_NOTE"

info "=========================================================="
info " A7 ZAIN CRM WSR 日报"
info " 执行主机   : $(hostname) ($(whoami))"
info " 数据日期   : ${DDATE}（快照区间 ${SNAP_STARTTIME} ~ ${SNAP_ENDTIME}，覆盖 ${WINDOW_DESC}）"
info " 实例范围   : ${SCOPE_DESC}"
info " 任务名     : ${TASKNAME}"
if [ "${TASKDIR%/}" = "${LOCAL_DIR%/}" ]; then
    info " 输出目录   : ${LOCAL_DIR}（任务目录与输出目录同一个）"
else
    info " 任务目录   : ${TASKDIR}"
    info " 输出目录   : ${LOCAL_DIR}"
fi
info " 日志       : ${WSR_LOG_FILE}"
info " 配置文件   : ${CONFIG_ENV}$( [ "$CONFIG_ENV_LOADED" = "1" ] && echo "（已加载）" || echo "（未找到，使用脚本内置默认值）" )"
info " 收件人     : ${RECP_CNT} 个（${RECP_TO}）"
[ "$DRY_RUN" = "1" ] && info " 模式       : DRY-RUN（只打印，不执行）"
info "=========================================================="

# ---------------------------------------------------------------------------
# 5. 前置检查
# ---------------------------------------------------------------------------
info "--- 前置检查 ---"

# 辅助脚本定位：优先 BIN_PATH，其次 SCRIPT_PATH，最后脚本自身所在目录。
# 这样 SCRIPT_PATH 改成 /home/bservice/email 之后，脚本仍能从 scripts 目录找到。
find_helper() {
    local name="$1" d self_dir
    self_dir="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
    for d in "$BIN_PATH" "$SCRIPT_PATH" "$self_dir"; do
        [ -n "$d" ] && [ -f "${d}/${name}" ] && { printf '%s' "${d}/${name}"; return 0; }
    done
    return 1
}

EXPORT_SH="$(find_helper export_wsr.sh)"
[ -n "$EXPORT_SH" ] || die "找不到导出脚本 export_wsr.sh
       已查找：${BIN_PATH} / ${SCRIPT_PATH} / $(dirname "$0")
       请把它放到 ${BIN_PATH} 并 chmod 755，或用 BIN_PATH=/path 指定。"
SMTP_SH="$(find_helper smtp_send_mail.sh)"
DDL_SH="$(find_helper export_ddl.sh)"

[ -r "$EXPORT_SH" ]   || die "导出脚本不可读：$EXPORT_SH"
chmod +x "$EXPORT_SH" 2>/dev/null || warn "chmod +x 失败（非属主？），改用 sh 显式调用，不影响执行"
ok "导出脚本：$EXPORT_SH"

if [ "$DO_DDL" = "1" ]; then
    [ -n "$DDL_SH" ] || die "找不到 DDL 导出脚本 export_ddl.sh
       已查找：${BIN_PATH} / ${SCRIPT_PATH} / $(dirname "$0")
       想跳过 DDL 导出请加 --no-ddl。"
    [ -r "$DDL_SH" ] || die "DDL 导出脚本不可读：$DDL_SH"
    ok "DDL 脚本：$DDL_SH"
fi

STATUS_SH=""
if [ "$DO_STATUS" = "1" ]; then
    STATUS_SH="$(find_helper check_GaussDB_status.sh)"
    if [ -n "$STATUS_SH" ] && [ -r "$STATUS_SH" ]; then
        ok "巡检脚本：$STATUS_SH"
    else
        # 巡检是附加能力，缺脚本不让整条日报失败，降级为「不做巡检」
        warn "找不到 check_GaussDB_status.sh（已查找：${BIN_PATH} / ${SCRIPT_PATH} / $(dirname "$0")），本次跳过巡检"
        DO_STATUS=0
    fi
fi

TS_SH=""
if [ "$DO_TABLESPACE" = "1" ]; then
    TS_SH="$(find_helper check_GaussDB_tablespace.sh)"
    if [ -n "$TS_SH" ] && [ -r "$TS_SH" ]; then
        ok "表空间脚本：$TS_SH"
    else
        warn "找不到 check_GaussDB_tablespace.sh（已查找：${BIN_PATH} / ${SCRIPT_PATH} / $(dirname "$0")），本次跳过表空间巡检"
        DO_TABLESPACE=0
    fi
fi

if [ "$DO_MAIL" = "1" ]; then
    [ -n "$SMTP_SH" ] || die "找不到发信脚本 smtp_send_mail.sh
       已查找：${BIN_PATH} / ${SCRIPT_PATH} / $(dirname "$0")"
    ok "发信脚本：$SMTP_SH"
fi

# 打包工具：zip 优先，缺失则 tar.gz
ARCHIVER="zip"
if ! command -v zip >/dev/null 2>&1; then
    ARCHIVER="tar"
    warn "未找到 zip，改用 tar.gz 打包"
    EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.tar.gz"
    export EMAIL_ATTACHMENT
fi
ok "打包工具：$ARCHIVER -> $(basename "$EMAIL_ATTACHMENT")"

hr

# ---------------------------------------------------------------------------
# 6. 逐个库导出 WSR
# ---------------------------------------------------------------------------
ALIAS_ARR=(); IP_ARR=(); RC_ARR=(); SIZE_ARR=(); FILE_ARR=(); SNAP_ARR=(); COVER_ARR=(); DDL_ALIAS_ARR=()
OK_CNT=0; FAIL_CNT=0; FAIL_LIST=""
T_ALL0=$(date +%s)

for item in "${DB_LIST[@]}"; do
    # 三个字段：WSR标识 IP DDL别名（DDL 别名可省略，省略时沿用 WSR 标识）
    DB_ALIAS=""; DB_IP=""; DDL_ALIAS=""
    read -r DB_ALIAS DB_IP DDL_ALIAS <<< "$item"
    [ -n "$DB_ALIAS" ] && [ -n "$DB_IP" ] || { warn "DB_LIST 行格式不对，已跳过：'$item'"; continue; }
    [ -n "$DDL_ALIAS" ] || DDL_ALIAS="$DB_ALIAS"
    DDL_ALIAS_ARR+=("$DDL_ALIAS")

    RPT="${WSR_DIR}/wsr_${DB_ALIAS}_${SNAP_STARTTIME}_${SNAP_ENDTIME}.html"

    info ">>> [$DB_ALIAS] 开始导出：${DB_IP}  区间 ${SNAP_STARTTIME} ~ ${SNAP_ENDTIME}"
    printf '\n===== BEGIN %s %s %s =====\n' "$DB_ALIAS" "$DB_IP" "$(date '+%Y-%m-%d %H:%M:%S')" >> "$WSR_LOG_FILE"

    T0=$(date +%s)
    RC=0
    if [ "$DRY_RUN" = "1" ]; then
        info "    DRY-RUN: cd $(dirname "$EXPORT_SH") && LOCAL_DIR=${WSR_DIR} sh ./$(basename "$EXPORT_SH") ${DB_ALIAS} ${DB_IP} ${SNAP_STARTTIME} ${SNAP_ENDTIME}"
    else
        # 不用 -x：跟踪输出会把日志撑到几十 MB，正常排障看 [OK]/[FAIL] 行 + 各库独立日志足够
        # LOCAL_DIR 只对本次调用生效：export_wsr.sh 据此把 html 写进 wsr/ 子目录；
        # LOG_DIR 仍是全局的 ${LOCAL_DIR}/log，单库日志不会跟着跑进 wsr/
        (
            cd "$(dirname "$EXPORT_SH")" || exit 90
            LOCAL_DIR="$WSR_DIR" sh "./$(basename "$EXPORT_SH")" \
                "$DB_ALIAS" "$DB_IP" "$SNAP_STARTTIME" "$SNAP_ENDTIME"
        ) >> "$WSR_LOG_FILE" 2>&1
        RC=$?
    fi
    T1=$(date +%s)
    COST=$((T1 - T0))

    printf '===== END %s rc=%s cost=%ss =====\n' "$DB_ALIAS" "$RC" "$COST" >> "$WSR_LOG_FILE"

    # 判定：退出码为 0 且报告文件非空
    SIZE=0
    [ -f "$RPT" ] && SIZE=$(stat -c%s "$RPT" 2>/dev/null || echo 0)
    SIZE="${SIZE//[!0-9]/}"; SIZE="${SIZE:-0}"

    if [ "$DRY_RUN" = "1" ]; then
        STATUS="SKIP"; RC_ARR+=("skip")
    elif [ "$RC" -eq 0 ] && [ "$SIZE" -gt 0 ]; then
        STATUS="OK"; OK_CNT=$((OK_CNT + 1)); RC_ARR+=("0")
    else
        STATUS="FAIL"; FAIL_CNT=$((FAIL_CNT + 1)); RC_ARR+=("$RC")
        FAIL_LIST="${FAIL_LIST}${DB_ALIAS}(${DB_IP}) "
    fi

    # 从日志里抠出快照区间与覆盖时间（失败时会为空）
    SNAP_INFO="-"; COVER_INFO="-"
    if [ "$DRY_RUN" = "0" ]; then
        SNAP_INFO="$(block_of "$DB_ALIAS" | sed -n 's/.*快照区间：SNAP \([0-9][0-9]*\) ~ \([0-9][0-9]*\).*/\1 ~ \2/p' | tail -1)"
        COVER_INFO="$(block_of "$DB_ALIAS" | sed -n 's/.*覆盖时间[[:space:]]*:[[:space:]]*//p' | tail -1)"
        [ -n "$SNAP_INFO" ]  || SNAP_INFO="-"
        [ -n "$COVER_INFO" ] || COVER_INFO="-"
    fi

    ALIAS_ARR+=("$DB_ALIAS"); IP_ARR+=("$DB_IP")
    SIZE_ARR+=("$SIZE"); FILE_ARR+=("$(basename "$RPT")")
    SNAP_ARR+=("$SNAP_INFO"); COVER_ARR+=("$COVER_INFO")

    if [ "$STATUS" = "OK" ]; then
        ok "    [$DB_ALIAS] 成功：$(hsize "$SIZE")  快照 ${SNAP_INFO}  耗时 ${COST}s"
    elif [ "$STATUS" = "SKIP" ]; then
        warn "    [$DB_ALIAS] DRY-RUN 跳过"
    else
        err "    [$DB_ALIAS] 失败：rc=${RC}，文件大小 ${SIZE} 字节（详见日志 ${DB_ALIAS} 段）"
        block_of "$DB_ALIAS" | grep -aE '^\[.*\] \[(FAIL|ERROR)\]|^\[.*\] ERROR|die ' | tail -3 | while IFS= read -r l; do
            printf '        %s\n' "$l"
        done
    fi
done

hr
info "WSR 导出汇总：成功 ${OK_CNT} / 失败 ${FAIL_CNT} / 共 ${#DB_LIST[@]}"

# ---------------------------------------------------------------------------
# 6b. 逐个库导出 DDL（export_ddl.sh）
#     WSR 全部导完之后再跑，输出到 ${DDL_DIR}/<库>/，与 WSR 互不阻断
# ---------------------------------------------------------------------------
DDL_RC_ARR=(); DDL_SZ_ARR=(); DDL_CNT_ARR=(); DDL_ST_ARR=()
DDL_OK=0; DDL_FAIL=0; DDL_FAIL_LIST=""

if [ "$DO_DDL" = "1" ]; then
    hr
    info "开始导出 DDL（输出目录：${DDL_DIR}/<库>/）"
    for i in "${!ALIAS_ARR[@]}"; do
        A="${ALIAS_ARR[$i]}"; IP="${IP_ARR[$i]}"; DA="${DDL_ALIAS_ARR[$i]}"
        OUT="${DDL_DIR}/${A}"

        info ">>> [$A] 导出 DDL：${IP}  schema别名 ${DA}"
        printf '\n===== DDL BEGIN %s %s %s =====\n' "$A" "$IP" "$(date '+%Y-%m-%d %H:%M:%S')" >> "$WSR_LOG_FILE"

        T0=$(date +%s); RC=0
        if [ "$DRY_RUN" = "1" ]; then
            info "    DRY-RUN: cd $(dirname "$DDL_SH") && sh ./$(basename "$DDL_SH") ${DA} ${IP} -o ${OUT}"
        else
            (
                cd "$(dirname "$DDL_SH")" || exit 90
                sh "./$(basename "$DDL_SH")" "$DA" "$IP" -o "$OUT"
            ) >> "$WSR_LOG_FILE" 2>&1
            RC=$?
        fi
        T1=$(date +%s); COST=$((T1 - T0))
        printf '===== DDL END %s rc=%s cost=%ss =====\n' "$A" "$RC" "$COST" >> "$WSR_LOG_FILE"

        # 统计产物：schema 文件数（排除 _summary.txt / _objcount.txt / _run.log / *.log）
        DSZ=0; DCNT=0
        if [ -d "$OUT" ]; then
            DSZ="$(du -sb "$OUT" 2>/dev/null | awk '{print $1}')"
            DSZ="${DSZ//[!0-9]/}"; DSZ="${DSZ:-0}"
            DCNT="$(find "$OUT" -maxdepth 1 -type f ! -name '_*' ! -name '*.log' 2>/dev/null | wc -l | tr -d ' ')"
            DCNT="${DCNT:-0}"
        fi

        if   [ "$DRY_RUN" = "1" ];        then DST="SKIP"; DRC="skip"
        elif [ "$RC" -eq 0 ] && [ "$DCNT" -gt 0 ]; then DST="OK";   DRC="0";  DDL_OK=$((DDL_OK + 1))
        elif [ "$RC" -eq 8 ];             then DST="PART"; DRC="8";  DDL_FAIL=$((DDL_FAIL + 1))
                                               DDL_FAIL_LIST="${DDL_FAIL_LIST}${A}(部分) "
        else                                   DST="FAIL"; DRC="$RC"; DDL_FAIL=$((DDL_FAIL + 1))
                                               DDL_FAIL_LIST="${DDL_FAIL_LIST}${A}(rc=${RC}) "
        fi

        DDL_RC_ARR+=("$DRC"); DDL_SZ_ARR+=("$DSZ"); DDL_CNT_ARR+=("$DCNT"); DDL_ST_ARR+=("$DST")

        case "$DST" in
            OK)   ok  "    [$A] DDL 成功：${DCNT} 个 schema，$(hsize "$DSZ")，耗时 ${COST}s" ;;
            SKIP) warn "    [$A] DDL DRY-RUN 跳过" ;;
            PART) err "    [$A] DDL 部分失败：rc=8，已产出 ${DCNT} 个 schema（详见 _run.log）" ;;
            *)    err "    [$A] DDL 失败：rc=${RC}（详见日志 ${A} 的 DDL 段）"
                  block_of_ddl "$A" | grep -aE '\[FAIL\]|\[ERROR\]|找不到|互信不通|GS-[0-9]{5}' | tail -3 | while IFS= read -r l; do
                      printf '        %s\n' "$l"
                  done ;;
        esac
    done
    hr
    info "DDL 导出汇总：成功 ${DDL_OK} / 失败 ${DDL_FAIL} / 共 ${#ALIAS_ARR[@]}"
else
    warn "已指定 --no-ddl，跳过 DDL 导出"
    for i in "${!ALIAS_ARR[@]}"; do
        DDL_RC_ARR+=("skip"); DDL_SZ_ARR+=("0"); DDL_CNT_ARR+=("0"); DDL_ST_ARR+=("OFF")
    done
fi

# ---------------------------------------------------------------------------
# 6c. 数据库巡检（check_GaussDB_status.sh）
#     放在 WSR / DDL 之后：巡检取的是「当前状态」，越靠近发信时间越有意义
#     巡检异常只降级（邮件里注明未采到），不回滚已完成的 WSR / DDL 产物
# ---------------------------------------------------------------------------
STATUS_RC=0; ST_CRIT=0; ST_WARN=0; ST_UNK=0; ST_ROWS=0; ST_FAILDB=0
STATUS_FRAG=""; STATUS_ROW=""; ST_COST=0

if [ "$DO_STATUS" = "1" ]; then
    hr
    info "开始采集数据库巡检数据（输出目录：${STATUS_DIR}）"
    GS_TARGETS=""
    for i in "${!ALIAS_ARR[@]}"; do
        GS_TARGETS="${GS_TARGETS}${GS_TARGETS:+;}${ALIAS_ARR[$i]}|${IP_ARR[$i]}"
    done

    T0=$(date +%s)
    if [ "$DRY_RUN" = "1" ]; then
        info "    DRY-RUN: GS_DB_TARGETS='${GS_TARGETS}' bash $(basename "$STATUS_SH") --out ${STATUS_DIR} $( [ "$STATUS_DEEP" = "1" ] && echo --deep )"
    else
        STATUS_OUT="$(
            cd "$(dirname "$STATUS_SH")" || exit 90
            GS_DB_TARGETS="$GS_TARGETS" bash "./$(basename "$STATUS_SH")" \
                --out "$STATUS_DIR" --date "$DDATE" $( [ "$STATUS_DEEP" = "1" ] && echo --deep ) 2>&1
        )"
        STATUS_RC=$?
        printf '\n===== STATUS %s rc=%s =====\n%s\n' \
            "$(date '+%Y-%m-%d %H:%M:%S')" "$STATUS_RC" "$STATUS_OUT" >> "$WSR_LOG_FILE"
        printf '%s\n' "$STATUS_OUT" | grep -aE '\[OK\]|\[WARN\]|\[FAIL\]|严重 [0-9]+ /' | sed 's/^/    /'
        unset STATUS_OUT
    fi
    T1=$(date +%s); ST_COST=$((T1 - T0))

    # 读巡检自己写的 summary.txt（用 awk 取值，不能 source：变量名会污染本脚本）
    sv() { awk -F= -v k="$1" '$1 == k { print $2; exit }' "${STATUS_DIR}/summary.txt" 2>/dev/null; }
    if [ -f "${STATUS_DIR}/summary.txt" ]; then
        ST_CRIT="$(sv CRIT)";      ST_CRIT="${ST_CRIT:-0}"
        ST_WARN="$(sv WARN)";      ST_WARN="${ST_WARN:-0}"
        ST_UNK="$(sv UNKNOWN)";    ST_UNK="${ST_UNK:-0}"
        ST_ROWS="$(sv ROWS)";      ST_ROWS="${ST_ROWS:-0}"
        ST_FAILDB="$(sv INSTANCES_FAIL)"; ST_FAILDB="${ST_FAILDB:-0}"
        if [ "$ST_CRIT" -gt 0 ] || [ "$ST_FAILDB" -gt 0 ]; then
            err "    巡检结果：严重 ${ST_CRIT} 项 / 警告 ${ST_WARN} 项 / 未采集 ${ST_UNK} 项（共 ${ST_ROWS} 项指标，耗时 ${ST_COST}s）"
        elif [ "$ST_WARN" -gt 0 ] || [ "$ST_UNK" -gt 0 ]; then
            warn "    巡检结果：警告 ${ST_WARN} 项 / 未采集 ${ST_UNK} 项（共 ${ST_ROWS} 项指标，耗时 ${ST_COST}s）"
        else
            ok "    巡检结果：${ST_ROWS} 项指标全部正常（耗时 ${ST_COST}s）"
        fi
    else
        warn "    巡检未产出 summary.txt，本次邮件不带巡检摘要（详见日志 STATUS 段）"
        STATUS_RC=3
    fi

    if [ -s "${STATUS_DIR}/db_status_email.html" ]; then
        STATUS_FRAG="${STATUS_DIR}/db_status_email.html"
    fi
    hr
else
    warn "已指定 --no-status，跳过数据库巡检"
fi

# ---------------------------------------------------------------------------
# 6d. 表空间巡检（check_GaussDB_tablespace.sh）
#     单独一套脚本：单位判定、剩余空间绝对值、碎片对账都在它里面做，
#     与 6c 的实例巡检互不影响，任一段失败都不阻断另一段
# ---------------------------------------------------------------------------
TS_RC=0; TS_CRIT=0; TS_WARN=0; TS_NOTICE=0; TS_UNK=0; TS_N=0; TS_FAILDB=0; TS_COST=0; TS_FRAG=""

if [ "$DO_TABLESPACE" = "1" ]; then
    hr
    info "开始采集表空间数据（输出目录：${TS_DIR}）"
    TS_TARGETS=""
    for i in "${!ALIAS_ARR[@]}"; do
        TS_TARGETS="${TS_TARGETS}${TS_TARGETS:+;}${ALIAS_ARR[$i]}|${IP_ARR[$i]}"
    done

    T0=$(date +%s)
    if [ "$DRY_RUN" = "1" ]; then
        info "    DRY-RUN: GS_DB_TARGETS='${TS_TARGETS}' bash $(basename "$TS_SH") --out ${TS_DIR} $( [ "$STATUS_DEEP" = "1" ] && echo --deep )"
    else
        TS_OUT="$(
            cd "$(dirname "$TS_SH")" || exit 90
            GS_DB_TARGETS="$TS_TARGETS" bash "./$(basename "$TS_SH")" \
                --out "$TS_DIR" --date "$DDATE" $( [ "$STATUS_DEEP" = "1" ] && echo --deep ) 2>&1
        )"
        TS_RC=$?
        printf '\n===== TABLESPACE %s rc=%s =====\n%s\n' \
            "$(date '+%Y-%m-%d %H:%M:%S')" "$TS_RC" "$TS_OUT" >> "$WSR_LOG_FILE"
        printf '%s\n' "$TS_OUT" | grep -aE '\[OK\]|\[WARN\]|\[FAIL\]|表空间 [0-9]+ 个' | sed 's/^/    /'
        unset TS_OUT
    fi
    T1=$(date +%s); TS_COST=$((T1 - T0))

    tsv() { awk -F= -v k="$1" '$1 == k { print $2; exit }' "${TS_DIR}/summary.txt" 2>/dev/null; }
    if [ -f "${TS_DIR}/summary.txt" ]; then
        TS_CRIT="$(tsv CRIT)";         TS_CRIT="${TS_CRIT:-0}"
        TS_NOTICE="$(tsv NOTICE)";     TS_NOTICE="${TS_NOTICE:-0}"
        TS_WARN="$(tsv WARN)";         TS_WARN="${TS_WARN:-0}"
        TS_UNK="$(tsv UNKNOWN)";       TS_UNK="${TS_UNK:-0}"
        TS_N="$(tsv TABLESPACES)";     TS_N="${TS_N:-0}"
        TS_FAILDB="$(tsv INSTANCES_FAIL)"; TS_FAILDB="${TS_FAILDB:-0}"
        if [ "$TS_CRIT" -gt 0 ] || [ "$TS_FAILDB" -gt 0 ]; then
            err "    表空间结果：严重 ${TS_CRIT}(红) / 告警 ${TS_WARN}(橙) / 关注 ${TS_NOTICE}(黄) / 未采集 ${TS_UNK}（共 ${TS_N} 个表空间，耗时 ${TS_COST}s）"
        elif [ "$TS_WARN" -gt 0 ] || [ "$TS_UNK" -gt 0 ]; then
            warn "    表空间结果：告警 ${TS_WARN}(橙) / 关注 ${TS_NOTICE}(黄) / 未采集 ${TS_UNK}（共 ${TS_N} 个表空间，耗时 ${TS_COST}s）"
        else
            ok "    表空间结果：${TS_N} 个表空间全部正常（耗时 ${TS_COST}s）"
        fi
    else
        warn "    表空间巡检未产出 summary.txt，本次邮件不带表空间摘要（详见日志 TABLESPACE 段）"
        TS_RC=3
    fi

    [ -s "${TS_DIR}/db_tablespace_status_email.html" ] && TS_FRAG="${TS_DIR}/db_tablespace_status_email.html"
    hr
else
    warn "已指定 --no-tablespace，跳过表空间巡检"
fi

# 邮件里的「巡检摘要」= 实例巡检片段 + 表空间片段，拼进同一个单元格
SECTION_HTML=""
if [ -n "$STATUS_FRAG" ] && [ -s "$STATUS_FRAG" ]; then
    SECTION_HTML="$(cat "$STATUS_FRAG")"
fi
if [ -n "$TS_FRAG" ] && [ -s "$TS_FRAG" ]; then
    if [ -n "$SECTION_HTML" ]; then
        SECTION_HTML="${SECTION_HTML}"$'\n'"$(cat "$TS_FRAG")"
    else
        SECTION_HTML="$(cat "$TS_FRAG")"
    fi
fi
if [ -n "$SECTION_HTML" ]; then
    STATUS_ROW="  <tr><td style=\"padding:6px 24px 0 24px;\">"$'\n'"${SECTION_HTML}"$'\n'"  </td></tr>"
fi

# 落状态文件，便于事后核对（WSR 段 + DDL 段 + STATUS 段 + TABLESPACE 段）
if [ "$DRY_RUN" = "0" ]; then
    {
        printf 'TASKNAME\t%s\n' "$TASKNAME"
        printf 'DDATE\t%s\n'    "$DDATE"
        printf 'RANGE\t%s_%s\n' "$SNAP_STARTTIME" "$SNAP_ENDTIME"
        printf 'HOST\t%s\t%s\n' "$(hostname)" "$(whoami)"
        printf '\n[WSR]\n'
        printf 'ALIAS\tIP\tRC\tSIZE\tSNAP\tCOVER\tFILE\n'
        for i in "${!ALIAS_ARR[@]}"; do
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "${ALIAS_ARR[$i]}" "${IP_ARR[$i]}" "${RC_ARR[$i]}" \
                "${SIZE_ARR[$i]}" "${SNAP_ARR[$i]}" "${COVER_ARR[$i]}" "${FILE_ARR[$i]}"
        done
        printf '\n[DDL]\n'
        printf 'ALIAS\tIP\tDDL_ALIAS\tRC\tSCHEMAS\tSIZE\tDIR\n'
        for i in "${!ALIAS_ARR[@]}"; do
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "${ALIAS_ARR[$i]}" "${IP_ARR[$i]}" "${DDL_ALIAS_ARR[$i]}" \
                "${DDL_RC_ARR[$i]:-skip}" "${DDL_CNT_ARR[$i]:-0}" \
                "${DDL_SZ_ARR[$i]:-0}" "${DDL_DIR}/${ALIAS_ARR[$i]}"
        done
        if [ "$DO_STATUS" = "1" ]; then
            printf '\n[STATUS]\n'
            printf 'ALIAS\tCRIT\tWARN\tUNKNOWN\tOK\tROWS\n'
            for i in "${!ALIAS_ARR[@]}"; do
                AF="${STATUS_DIR}/db_status_${ALIAS_ARR[$i]}.tsv"
                if [ -f "$AF" ]; then
                    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${ALIAS_ARR[$i]}" \
                        "$(awk -F'\t' '$7=="CRIT"'    "$AF" 2>/dev/null | wc -l | tr -d ' ')" \
                        "$(awk -F'\t' '$7=="WARN"'    "$AF" 2>/dev/null | wc -l | tr -d ' ')" \
                        "$(awk -F'\t' '$7=="UNKNOWN"' "$AF" 2>/dev/null | wc -l | tr -d ' ')" \
                        "$(awk -F'\t' '$7=="OK"'      "$AF" 2>/dev/null | wc -l | tr -d ' ')" \
                        "$(awk -F'\t' 'END{print NR+0}' "$AF" 2>/dev/null)"
                else
                    printf '%s\t-\t-\t-\t-\t-\n' "${ALIAS_ARR[$i]}"
                fi
            done
            printf 'STATUS_RC\t%s\n' "${STATUS_RC:-0}"
        fi
        if [ "$DO_TABLESPACE" = "1" ]; then
            printf '\n[TABLESPACE]\n'
            printf 'ALIAS\tCRIT\tWARN\tUNKNOWN\tTABLESPACES\n'
            for i in "${!ALIAS_ARR[@]}"; do
                TF="${TS_DIR}/db_tablespace_status_${ALIAS_ARR[$i]}.tsv"
                if [ -f "$TF" ]; then
                    printf '%s\t%s\t%s\t%s\t%s\n' "${ALIAS_ARR[$i]}" \
                        "$(awk -F'\t' '$2=="TS1" && $7=="CRIT"'    "$TF" 2>/dev/null | wc -l | tr -d ' ')" \
                        "$(awk -F'\t' '$2=="TS1" && $7=="WARN"'    "$TF" 2>/dev/null | wc -l | tr -d ' ')" \
                        "$(awk -F'\t' '$2=="TS1" && $7=="UNKNOWN"' "$TF" 2>/dev/null | wc -l | tr -d ' ')" \
                        "$(awk -F'\t' '$2=="TS1" && $4=="USED_PCT"' "$TF" 2>/dev/null | wc -l | tr -d ' ')"
                else
                    printf '%s\t-\t-\t-\t-\n' "${ALIAS_ARR[$i]}"
                fi
            done
            printf 'TS_RC\t%s\n' "${TS_RC:-0}"
        fi
    } > "${TASKDIR}/status.tsv" 2>/dev/null || warn "状态文件写入失败：${TASKDIR}/status.tsv"
fi

# ---------------------------------------------------------------------------
# 7. 生成邮件正文（HTML）
# ---------------------------------------------------------------------------
ROWS=""
for i in "${!ALIAS_ARR[@]}"; do
    A="${ALIAS_ARR[$i]}"; IP="${IP_ARR[$i]}"; R="${RC_ARR[$i]}"
    S="${SIZE_ARR[$i]}"; SN="${SNAP_ARR[$i]}"; CV="${COVER_ARR[$i]}"; F="${FILE_ARR[$i]}"
    if [ "$R" = "0" ]; then
        BG="#f6fbf7"; ST="<span style=\"color:#1a7f37;font-weight:bold\">成功</span>"; SZT="$(hsize "$S")"
    elif [ "$R" = "skip" ]; then
        BG="#fbfbfb"; ST="<span style=\"color:#8a8a8a\">跳过</span>"; SZT="-"
    else
        BG="#fdf6f6"; ST="<span style=\"color:#c62828;font-weight:bold\">失败</span>"; SZT="$(hsize "$S")"
    fi

    # DDL 单元格
    DS="${DDL_ST_ARR[$i]:-OFF}"; DC="${DDL_CNT_ARR[$i]:-0}"; DZ="${DDL_SZ_ARR[$i]:-0}"
    case "$DS" in
        OK)   DCELL="<span style=\"color:#1a7f37\">成功</span> <span style=\"color:#888;font-size:11.5px\">${DC} 个 / $(hsize "$DZ")</span>" ;;
        PART) DCELL="<span style=\"color:#b26a00;font-weight:bold\">部分失败</span> <span style=\"color:#888;font-size:11.5px\">${DC} 个</span>" ;;
        FAIL) DCELL="<span style=\"color:#c62828;font-weight:bold\">失败</span>" ;;
        SKIP) DCELL="<span style=\"color:#8a8a8a\">跳过</span>" ;;
        *)    DCELL="<span style=\"color:#aaa\">未执行</span>" ;;
    esac

    ROWS="${ROWS}<tr style=\"background:${BG}\">
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;font-weight:bold;color:#222\">${A}</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;color:#444\">${IP}</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;color:#444\">${SN}</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;color:#444\">${CV}</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;color:#444;text-align:right\">${SZT}</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;text-align:center\">${ST}</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;text-align:center\">${DCELL}</td>
    </tr>
"
done

if [ "$DRY_RUN" = "1" ]; then
    BANNER_BG="#eef4fd"; BANNER_TX="#1a4b8c"; BANNER="DRY-RUN 试运行：未真实导出，也未发送邮件"
elif [ "$FAIL_CNT" -gt 0 ] || [ "${DDL_FAIL:-0}" -gt 0 ] || [ "${ST_CRIT:-0}" -gt 0 ] || [ "${ST_FAILDB:-0}" -gt 0 ] \
     || [ "${TS_CRIT:-0}" -gt 0 ] || [ "${TS_FAILDB:-0}" -gt 0 ]; then
    BANNER_BG="#fdf0f0"; BANNER_TX="#a12020"
    BANNER="存在失败项："
    [ "$FAIL_CNT" -gt 0 ]       && BANNER="${BANNER}WSR 失败 ${FAIL_LIST}"
    [ "${DDL_FAIL:-0}" -gt 0 ]  && BANNER="${BANNER}DDL 失败 ${DDL_FAIL_LIST}"
    [ "${ST_CRIT:-0}" -gt 0 ]   && BANNER="${BANNER}库巡检严重 ${ST_CRIT} 项；"
    [ "${ST_FAILDB:-0}" -gt 0 ] && BANNER="${BANNER}库巡检采集失败 ${ST_FAILDB} 个库；"
    [ "${TS_CRIT:-0}" -gt 0 ]   && BANNER="${BANNER}表空间严重 ${TS_CRIT} 项；"
    [ "${TS_FAILDB:-0}" -gt 0 ] && BANNER="${BANNER}表空间采集失败 ${TS_FAILDB} 个库；"
elif [ "${ST_WARN:-0}" -gt 0 ] || [ "${ST_UNK:-0}" -gt 0 ] || [ "${TS_WARN:-0}" -gt 0 ] \
     || [ "${TS_NOTICE:-0}" -gt 0 ] || [ "${TS_UNK:-0}" -gt 0 ]; then
    BANNER_BG="#fdf6ec"; BANNER_TX="#8a5a00"
    BANNER="WSR / DDL 全部成功；巡检警告 ${ST_WARN} 项、表空间告警 ${TS_WARN} 项 / 关注 ${TS_NOTICE} 项（详见下方巡检摘要）"
else
    BANNER_BG="#eef8f1"; BANNER_TX="#1a7f37"
    if [ "$DO_DDL" = "1" ]; then
        BANNER="全部 ${OK_CNT} 个实例导出成功：WSR ${OK_CNT} 份，DDL ${DDL_OK} 套"
    else
        BANNER="全部 ${OK_CNT} 个数据库 WSR 导出成功（本次未导 DDL）"
    fi
fi

# 附件里实际有几份 WSR：DRY-RUN 没真导，按计划数量展示（否则正文写"0 份"变成误导）
if [ "$DRY_RUN" = "1" ]; then WSR_ATTACH_CNT="${#DB_LIST[@]}"; else WSR_ATTACH_CNT="${OK_CNT}"; fi

cat > "$EMAIL_CONTENT" <<EOF
<!DOCTYPE html>
<html><head><meta charset="UTF-8"></head>
<body style="margin:0;padding:0;background:#f4f5f7;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f5f7;padding:24px 0;">
<tr><td align="center">
<table role="presentation" width="860" cellpadding="0" cellspacing="0" style="background:#ffffff;border:1px solid #e3e5e8;border-radius:6px;font-family:'Microsoft YaHei',Arial,sans-serif;font-size:13px;color:#333;">

  <tr><td style="background:#12395c;padding:18px 24px;border-radius:6px 6px 0 0;">
    <div style="color:#ffffff;font-size:18px;font-weight:bold;">A7 ZAIN CRM &nbsp;|&nbsp; WSR &amp; DDL &amp; 巡检 日报</div>
    <div style="color:#bcd0e4;font-size:12px;margin-top:6px;">Workload Statistics Report &nbsp;·&nbsp; Database DDL Snapshot &nbsp;·&nbsp; Instance Health Check &nbsp;·&nbsp; ${DDATE}</div>
  </td></tr>

  <tr><td style="padding:18px 24px 6px 24px;">
    <div style="background:${BANNER_BG};color:${BANNER_TX};padding:10px 14px;border-radius:4px;font-weight:bold;">${BANNER}</div>
  </td></tr>

  <tr><td style="padding:10px 24px 0 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="font-size:12px;color:#555;">
      <tr>
        <td style="padding:3px 0;">统计日期：<b style="color:#222">${DDATE}（${WINDOW_DESC}）</b></td>
        <td style="padding:3px 0;">快照区间：<b style="color:#222">${SNAP_STARTTIME} ~ ${SNAP_ENDTIME}</b>（${WINDOW_EDGE}）</td>
      </tr>
      <tr>
        <td style="padding:3px 0;">生成主机：<b style="color:#222">10.11.139.85 / $(hostname)</b></td>
        <td style="padding:3px 0;">生成时间：<b style="color:#222">$(date '+%Y-%m-%d %H:%M:%S')</b></td>
      </tr>
      <tr>
        <td style="padding:3px 0;">导出范围：<b style="color:#222">${#DB_LIST[@]} 个实例（WSR + DDL）</b></td>
        <td style="padding:3px 0;">DDL schema：<b style="color:#222">$( [ "$DO_DDL" = "1" ] && echo "$(IFS=' '; printf '%s' "${DDL_ALIAS_ARR[*]}")" || echo "未执行" )</b></td>
      </tr>
    </table>
  </td></tr>

  <tr><td style="padding:14px 24px 0 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12.5px;">
      <tr style="background:#f0f3f7;">
        <th align="left"   style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">数据库</th>
        <th align="left"   style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">实例 IP</th>
        <th align="left"   style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">快照区间</th>
        <th align="left"   style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">覆盖时间</th>
        <th align="right"  style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">WSR大小</th>
        <th align="center" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">WSR</th>
        <th align="center" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">DDL</th>
      </tr>
${ROWS}    </table>
  </td></tr>
${STATUS_ROW}

  <tr><td style="padding:16px 24px 4px 24px;font-size:12px;color:#666;line-height:1.9;">
    <div>· 附件 <b>$(basename "$EMAIL_ATTACHMENT")</b> 内含 <b>wsr/</b>（${WSR_ATTACH_CNT} 份 WSR 报告，.html 用浏览器打开）、<b>ddl/</b>（各实例 DDL，每实例一个子目录）、<b>db_status/</b> 与 <b>db_tablespace_status/</b>（巡检明细）。<b>日志目录未打入附件</b>，需要时登录执行机查看 <code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">${LOG_DIR}</code>。</div>
    <div>· 附件 <b>db_status/</b> 是巡检明细：<code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">db_status_all.tsv</code> 为机读长表，<code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">db_status_&lt;日期&gt;.html</code> 为完整巡检报告（含正常项）。</div>
    <div>· 附件 <b>db_tablespace_status/</b> 是表空间明细：<code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">db_tablespace_status_all.tsv</code> 为机读长表，<code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">db_tablespace_status_&lt;日期&gt;.html</code> 为完整报告（含 TOTAL_SIZE 单位判定依据）。</div>
    <div>· DDL 目录里 <code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">_summary.txt</code> 是汇总、<code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">_objcount.txt</code> 是对象数量基线（可用来对账），<code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">_run.log</code> 是执行日志。</div>
    <div>· 报告由 GaussDB T 的 <code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">zsql / as SYSDBA</code> 在本机生成后回传，WSR 每份约 5~7 MB。</div>
    <div>· 快照默认 30 分钟一个，实际覆盖区间会比参数略窄，属正常现象；精确端点请用快照号指定。</div>
  </td></tr>

  <tr><td style="padding:14px 24px 22px 24px;">
    <div style="border-top:1px solid #eceef1;padding-top:12px;font-size:11.5px;color:#9aa0a6;">
      本邮件由 generateWSRReport.sh 自动生成并发送，请勿直接回复。<br>
      Inspur &nbsp;|&nbsp; A7 ZAIN CRM Delivery Team &nbsp;|&nbsp; 任务 ${TASKNAME}
    </div>
  </td></tr>

</table>
</td></tr>
</table>
</body></html>
EOF

if [ -f "$EMAIL_CONTENT" ]; then
    ok "邮件正文已生成：${EMAIL_CONTENT}（$(hsize "$(stat -c%s "$EMAIL_CONTENT" 2>/dev/null || echo 0)")）"
else
    die "邮件正文生成失败：${EMAIL_CONTENT}"
fi

# 想用现成的正文模板（例如 /home/bservice/email/email1.html）就设这个变量，模板优先
if [ -n "${EMAIL_CONTENT_TEMPLATE:-}" ]; then
    [ -r "$EMAIL_CONTENT_TEMPLATE" ] || die "EMAIL_CONTENT_TEMPLATE 不可读：$EMAIL_CONTENT_TEMPLATE"
    cp -f "$EMAIL_CONTENT_TEMPLATE" "$EMAIL_CONTENT" || die "复制正文模板失败"
    ok "邮件正文改用外部模板：${EMAIL_CONTENT_TEMPLATE}"
fi

# ---------------------------------------------------------------------------
# 8. 打包附件
# ---------------------------------------------------------------------------
HAS_ATTACH=1
if [ "$DRY_RUN" = "1" ]; then
    warn "DRY-RUN：跳过打包与发信"
    HAS_ATTACH=0
elif [ "$OK_CNT" -eq 0 ]; then
    warn "本次 0 份报告成功导出，附件无内容，改为仅发送失败通知邮件"
    unset EMAIL_ATTACHMENT
    HAS_ATTACH=0
else
    info "--- 打包 ${LOCAL_DIR}（不含日志目录）---"
    TMP_PKG="$(mktemp "/tmp/${TASKNAME}.XXXXXX")" || die "无法创建临时文件"
    rm -f "$TMP_PKG"

    # 日志目录不进附件：本机保留即可（编排日志 + 单库日志能占几 MB，收件人用不上）
    LOG_REL=""
    case "$LOG_DIR" in
        "${LOCAL_DIR%/}"/*) LOG_REL="${LOG_DIR#"${LOCAL_DIR%/}"/}" ;;
    esac
    if [ -n "$LOG_REL" ]; then
        info "    打包排除：${LOG_REL}/（日志仅保留在服务器 ${LOG_DIR}）"
    else
        warn "    LOG_DIR 不在任务目录内（${LOG_DIR}），无需排除"
    fi

    if [ "$ARCHIVER" = "zip" ]; then
        (
            cd "$LOCAL_DIR" || exit 90
            if [ -n "$LOG_REL" ]; then
                zip -r -q "$TMP_PKG" . -x "$(basename "$EMAIL_ATTACHMENT")" "${LOG_REL}/*" "${LOG_REL}/"
            else
                zip -r -q "$TMP_PKG" . -x "$(basename "$EMAIL_ATTACHMENT")"
            fi
        )
        PKG_RC=$?
    else
        if [ -n "$LOG_REL" ]; then
            tar -czf "$TMP_PKG" -C "$LOCAL_DIR" --exclude="$(basename "$EMAIL_ATTACHMENT")" \
                --exclude="./${LOG_REL}" --exclude="./${LOG_REL}/*" . 2>/dev/null
        else
            tar -czf "$TMP_PKG" -C "$LOCAL_DIR" --exclude="$(basename "$EMAIL_ATTACHMENT")" . 2>/dev/null
        fi
        PKG_RC=$?
    fi
    if [ "$PKG_RC" -ne 0 ] || [ ! -s "$TMP_PKG" ]; then
        rm -f "$TMP_PKG"
        # 打包失败不再中止：报告目录本身是完整的，降级为「只发正文」，把下载路径写进正文提示
        warn "打包失败（rc=${PKG_RC}），本次仅发送正文，不含附件"
        unset EMAIL_ATTACHMENT
        HAS_ATTACH=0
        if [ -s "$EMAIL_CONTENT" ]; then
            ATTACH_NOTE="<div style=\"margin-top:8px;padding:8px 10px;background:#fdf0f0;color:#a12020;border-radius:4px;\">注意：本次附件打包失败，邮件未附带压缩包。原始报告已保留在服务器 <code>${LOCAL_DIR}</code>，请登录执行机自取。</div>"
            ATTACH_NOTE="$ATTACH_NOTE" awk '{ sub(/<\/body>/, ENVIRON["ATTACH_NOTE"] "</body>") }1' \
                "$EMAIL_CONTENT" > "${EMAIL_CONTENT}.tmp" 2>/dev/null \
                && mv -f "${EMAIL_CONTENT}.tmp" "$EMAIL_CONTENT" \
                || { rm -f "${EMAIL_CONTENT}.tmp"; warn "正文附件提示插入失败，不影响发信"; }
        fi
    else
        mv -f "$TMP_PKG" "$EMAIL_ATTACHMENT" || die "附件移动失败：$EMAIL_ATTACHMENT"
        chmod 644 "$EMAIL_ATTACHMENT" 2>/dev/null || true

        ASIZE=$(stat -c%s "$EMAIL_ATTACHMENT" 2>/dev/null || echo 0)
        ok "附件：${EMAIL_ATTACHMENT}（$(hsize "$ASIZE")）"
        [ "$ASIZE" -gt 9961472 ] && warn "附件超过 9.5 MB，部分邮件网关会拒收（550/552），必要时改用下载链接"
        unset ASIZE
    fi
    unset TMP_PKG PKG_RC
fi

# ---------------------------------------------------------------------------
# 9. 发送邮件（失败自动重试）
# ---------------------------------------------------------------------------
# 单次发信：跑一次 smtp_send_mail.sh，把完整输出落进 WSR_LOG_FILE 的 SMTP 段，
#           屏幕上只摘关键行。返回 smtp_send_mail.sh 的退出码：
#             0 成功 | 1 参数/环境错误 | 2 TCP 连接失败 | 3 SMTP 协议/传输失败 | 4 收件人全被拒
smtp_send_once() {
    local _out _rc
    _out="$(
        cd "$(dirname "$SMTP_SH")" || exit 90
        bash "./$(basename "$SMTP_SH")" 2>&1
    )"
    _rc=$?
    printf '\n===== SMTP %s =====\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$_out" >> "$WSR_LOG_FILE"
    printf '%s\n' "$_out" | grep -aE '收件人|附件|投递成功|投递失败|全部 .* 被拒|结果:' | sed 's/^/    /'
    SMTP_LAST_OUT="$_out"
    return "$_rc"
}

# 哪些失败值得重试：连接类与传输类，过几分钟通常自己好了
#   rc=2 TCP 连不上（防火墙 DROP / 端口假通 / 服务端重启中）
#   rc=3 连上了但会话不走（半开连接、欢迎语超时、DATA 阶段断流）
#   rc=4 全部收件人被拒（中继临时拒绝 / 灰名单，等一会儿常能过）
# 不值得重试：
#   rc=1 参数或环境错误（收件人为空、附件不可读、缺 base64…）重试多少次都一样
#   其它 非预期码一律不重试，交给人工
mail_retryable() {
    case "${1:-}" in
        2|3|4) return 0 ;;
        *)     return 1 ;;
    esac
}

# 重试前探一下 SMTP 端口，端口通不通直接写进日志，省得事后翻半天
# （仅作日志参考，不作为是否重试的依据；timeout 命令缺失时跳过）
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

# 兜底校验：config.env 里可能被人写成非数字，这里回落默认值而不是让算术展开报错
case "${MAIL_RETRY_MAX:-}" in
    ''|*[!0-9]*) warn "MAIL_RETRY_MAX 非法（'${MAIL_RETRY_MAX:-}'），回落为 5"; MAIL_RETRY_MAX=5 ;;
esac
case "${MAIL_RETRY_INTERVAL:-}" in
    ''|*[!0-9]*) warn "MAIL_RETRY_INTERVAL 非法（'${MAIL_RETRY_INTERVAL:-}'），回落为 300"; MAIL_RETRY_INTERVAL=300 ;;
esac

MAIL_RC=0
MAIL_TRY=0          # 实际尝试次数（1 = 首发；2..N = 重试）
MAIL_NOTE=""        # 写进汇总的一句话
if [ "$DO_MAIL" != "1" ]; then
    warn "已指定 -m，跳过发信"
elif [ "$DRY_RUN" = "1" ]; then
    info "DRY-RUN：将执行  cd $(dirname "$SMTP_SH") && bash $(basename "$SMTP_SH")"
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

        # 成功
        if [ "$MAIL_RC" -eq 0 ]; then
            if [ "$MAIL_TRY" -gt 1 ]; then
                ok "邮件发送成功（第 ${MAIL_TRY} 次尝试成功，${RECP_CNT} 个收件人）"
                MAIL_NOTE="（首发失败，第 ${MAIL_TRY} 次重试成功）"
            else
                ok "邮件发送成功（${RECP_CNT} 个收件人）"
            fi
            break
        fi

        # 不可重试：参数/环境类，立刻收工
        if ! mail_retryable "$MAIL_RC"; then
            err "邮件发送失败，rc=${MAIL_RC}；该类错误重试无效（参数/环境问题），不再重试"
            err "    完整输出见 ${WSR_LOG_FILE} 的 SMTP 段"
            MAIL_NOTE="（不可重试的失败，rc=${MAIL_RC}）"
            break
        fi

        # 重试次数已用尽
        if [ "$MAIL_TRY" -ge "$MAIL_MAX_TRY" ]; then
            if [ "$MAIL_RETRY_MAX" -gt 0 ]; then
                err "邮件发送失败，已重试 ${MAIL_RETRY_MAX} 次仍未成功，rc=${MAIL_RC}"
                MAIL_NOTE="（重试 ${MAIL_RETRY_MAX} 次后仍失败，rc=${MAIL_RC}）"
            else
                err "邮件发送失败，rc=${MAIL_RC}（未开启重试）"
                MAIL_NOTE="（rc=${MAIL_RC}）"
            fi
            err "    完整输出见 ${WSR_LOG_FILE} 的 SMTP 段；报告与附件已保留在 ${LOCAL_DIR}，可手工补发"
            break
        fi

        # 还有额度：等一会儿再来
        warn "邮件发送失败 rc=${MAIL_RC}，${MAIL_RETRY_INTERVAL} 秒后重试（第 $(( MAIL_TRY + 1 ))/${MAIL_MAX_TRY} 次，剩余重试额度 $(( MAIL_MAX_TRY - MAIL_TRY ))）"
        probe_smtp_port
        sleep "$MAIL_RETRY_INTERVAL"
    done
    unset MAIL_MAX_TRY
fi
unset SMTP_LAST_OUT 2>/dev/null || true

# ---------------------------------------------------------------------------
# 10. 清理历史任务目录（默认保留 KEEP_DAYS 天=3，--no-prune 关闭）
# ---------------------------------------------------------------------------
if [ "$PRUNE_OLD" = "1" ]; then
    info "--- 清理 ${KEEP_DAYS} 天前的历史目录（${EMAIL_BASE}）---"
    OLD_DIRS="$(find "$EMAIL_BASE" -mindepth 1 -maxdepth 1 -type d \
                    \( -name "${PRUNE_PATTERN}" -o -name "${LEGACY_PATTERN}" \) \
                    -mtime +"$KEEP_DAYS" 2>/dev/null | sort)"
    if [ -z "$OLD_DIRS" ]; then
        info "    无超过 ${KEEP_DAYS} 天的目录，无需清理"
    else
        printf '%s\n' "$OLD_DIRS" | while IFS= read -r d; do
            # 双重保险：命名严格匹配 + 绝不碰当前任务目录
            case "$d" in
                "${EMAIL_BASE%/}"/${PRUNE_PATTERN}|"${EMAIL_BASE%/}"/${LEGACY_PATTERN})
                    if [ "$(readlink -f "$d" 2>/dev/null)" = "$(readlink -f "$LOCAL_DIR" 2>/dev/null)" ]; then
                        warn "    跳过当前任务目录：$d"
                        continue
                    fi
                    D_SZ="$(du -sh "$d" 2>/dev/null | awk '{print $1}')"
                    if [ "$DRY_RUN" = "1" ]; then
                        info "    [DRY-RUN] 将删除：$d（${D_SZ:-?}）"
                    elif rm -rf -- "$d"; then
                        info "    已删除：$d（${D_SZ:-?}）"
                    else
                        warn "    删除失败（权限？）：$d"
                    fi
                    ;;
                *) warn "    跳过非预期路径：$d" ;;
            esac
        done
    fi

    # 上一轮日志归档目录（${EMAIL_BASE}/.prevlog）同样按天清理，避免只增不减
    PREV_DIR="${EMAIL_BASE%/}/.prevlog"
    if [ -d "$PREV_DIR" ]; then
        P_CNT="$(find "$PREV_DIR" -type f -name '*.log' -mtime +"$KEEP_DAYS" 2>/dev/null | wc -l | tr -d ' ')"
        if [ "${P_CNT:-0}" -gt 0 ]; then
            if [ "$DRY_RUN" = "1" ]; then
                info "    [DRY-RUN] 将清理 ${P_CNT} 个超期归档日志（${PREV_DIR}）"
            else
                find "$PREV_DIR" -type f -name '*.log' -mtime +"$KEEP_DAYS" -delete 2>/dev/null \
                    && info "    已清理 ${P_CNT} 个超期归档日志（${PREV_DIR}）"
            fi
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 11. 汇总
# ---------------------------------------------------------------------------
T_ALL1=$(date +%s)
hr
info "=============== 任务结束 ==============="
info " 数据日期 : ${DDATE}（${SNAP_STARTTIME} ~ ${SNAP_ENDTIME}，覆盖 ${WINDOW_DESC}）"
info " WSR 结果 : 成功 ${OK_CNT} / 失败 ${FAIL_CNT} / 共 ${#DB_LIST[@]}"
[ -n "$FAIL_LIST" ] && info " WSR 失败 : ${FAIL_LIST}"
if [ "$DO_DDL" = "1" ]; then
    info " DDL 结果 : 成功 ${DDL_OK} / 失败 ${DDL_FAIL} / 共 ${#ALIAS_ARR[@]}"
    [ -n "$DDL_FAIL_LIST" ] && info " DDL 失败 : ${DDL_FAIL_LIST}"
else
    info " DDL 结果 : 已跳过（--no-ddl）"
fi
if [ "$DO_STATUS" = "1" ]; then
    info " 巡检结果 : 严重 ${ST_CRIT} / 警告 ${ST_WARN} / 未采集 ${ST_UNK} / 共 ${ST_ROWS} 项（${ST_COST}s）"
else
    info " 巡检结果 : 已跳过（--no-status）"
fi
if [ "$DO_TABLESPACE" = "1" ]; then
    info " 表空间   : 严重 ${TS_CRIT}(红) / 告警 ${TS_WARN}(橙) / 关注 ${TS_NOTICE}(黄) / 未采集 ${TS_UNK} / 共 ${TS_N} 个表空间（${TS_COST}s）"
else
    info " 表空间   : 已跳过（--no-tablespace）"
fi
info " 报告目录 : ${LOCAL_DIR}（wsr/ + ddl/ + db_status/ + db_tablespace_status/）"
[ "$PRUNE_OLD" = "1" ] && info " 目录保留 : 最近 ${KEEP_DAYS} 天（更早的已清理）"
# 附件 / 邮件状态：按实际执行结果如实呈现，避免 DRY-RUN 或发信失败时仍显示「已发送」
if [ "$DRY_RUN" = "1" ]; then
    ATTACH_STATE="DRY-RUN，未打包"
elif [ "$HAS_ATTACH" = "1" ]; then
    ATTACH_STATE="${EMAIL_ATTACHMENT}（$(hsize "$(stat -c%s "$EMAIL_ATTACHMENT" 2>/dev/null || echo 0)")）"
else
    ATTACH_STATE="未生成（见上方告警）"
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
info " 日志     : ${WSR_LOG_FILE}"
info "========================================"

if [ "$DRY_RUN" = "1" ]; then exit 0; fi
[ "$MAIL_RC" -ne 0 ] && exit 3
[ "$OK_CNT" -eq 0 ]  && exit 2
[ "$FAIL_CNT" -gt 0 ] && exit 1
[ "${DDL_FAIL:-0}" -gt 0 ] && exit 1
# 巡检：仅「严重告警」或「采集失败」记为失败；一般警告不改变退出码
[ "${STATUS_RC:-0}" -ge 2 ] && exit 1
[ "${TS_RC:-0}" -ge 2 ] && exit 1
exit 0

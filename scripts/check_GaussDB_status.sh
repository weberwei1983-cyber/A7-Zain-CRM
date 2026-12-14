#!/bin/bash
# =============================================================================
#  check_GaussDB_status.sh — GaussDB 100 多库巡检数据采集（跨机 ssh + zsql）
#
#  执行环境 : 10.11.139.85，用户 bservice（与 generateWSRReport.sh 同一台）
#  依赖     : bash 4+ / ssh 免密到各库 omm 用户 / 目标机 zsql
#             可选 config.env（共享配置；缺失用内置默认值）
#
#  用法
#    ./check_GaussDB_status.sh                 # 5 个实例跑 15 项轻量巡检，产物落 ${TASKDIR}/db_status
#                                              #   TASKDIR=${SCRIPT_PATH}/A7_Zain_CRM_WSR_Report_<日期>00
#    ./check_GaussDB_status.sh --deep          # 追加 --deep 项（重查询：段排行/统计信息/Flowable）
#    ./check_GaussDB_status.sh --only com,his  # 只跑指定库
#    ./check_GaussDB_status.sh --out /tmp/x    # 指定产物目录
#    ./check_GaussDB_status.sh --list          # 列出检查项（不连库）
#    ./check_GaussDB_status.sh -n              # 试运行：只打印将要执行的远端命令
#    ./check_GaussDB_status.sh -h              # 帮助
#
#  常驻检查（16 项，毫秒~亚秒级，随 WSR 日报一起跑）
#    A1 关键参数        B1 实例状态        B2 实例启动信息    C1 连接使用率
#    D1 超 30s 长 SQL   D2 锁等待阻塞链    F1 内存            F2 数据缓冲区
#    F3 系统统计(累计)  F4 库缓存命中率    F5 等待事件 Top10
#    G3 归档日志        G4 redo 日志       G6 失效对象与索引
#    H3 主备复制状态（SHIFTING=正常稳态；断连/回放停=严重；延迟按毫秒换算人读时间）
#    L1 主机文件系统（在目标机执行 df -hP，逐挂载点给容量/已用/可用/使用率）
#
#  ★ G6 失效对象与索引（2026-11-29 新增，对应告警「Invalid objects exist in the database」）
#    · 采集 ADM_OBJECTS 三态计数：INVALID_CNT / UNKNOWN_CNT / USABLE_CNT(=STATUS'VALID' 的数量)，
#      口径统一为 TEMPORARY='N'（排除临时对象），外加失效索引用 ADM_INDEXES
#    · GaussDB 100 的 STATUS 是【三态】，比 Oracle 多一个 UNKNOWN。只查 STATUS='INVALID' 会漏掉
#      UNKNOWN，告警一直消除不掉往往就是这个原因 —— 所以本组把 UNKNOWN 一并单列
#    · 官方口径：开发者指南 5.17.14 DBE_UTIL.COMPILE_SCHEMA(schema, all BOOLEAN) 明确
#      「all=false 重编译 invalid 和 unknown 对象」，即 UNKNOWN 与 INVALID 同属待重编译状态
#    · 索引失效口径与引擎自带监控对齐：取 STATUS NOT IN ('VALID','USABLE')
#      （OMM 的 SQL_ID 2184847286 就是这么写的；比死写 ='INVALID' 稳，不会漏掉第三种取值）
#    · 判定：INVALID_CNT>0 → 严重；UNKNOWN_CNT>0 → 警告；失效索引>0 → 警告；全 0 → 正常
#    · 修复动作由判定端按 OBJECT_TYPE 自动生成（语法逐条核对过开发者指南，勿套 Oracle 写法）：
#        VIEW        ALTER VIEW [s.]v COMPILE;              （5.14.18，改他人视图需 ALTER ANY TABLE）
#        SYNONYM     ALTER [PUBLIC] SYNONYM [s.]syn COMPILE;
#        PROCEDURE   ALTER PROCEDURE [s.]p COMPILE;         （5.15.5，改他人过程需 ALTER ANY PROCEDURE）
#        FUNCTION    ALTER FUNCTION [s.]f COMPILE;
#        PACKAGE*    ALTER PACKAGE [s.]pkg COMPILE;         （可选 PACKAGE|BODY）
#        TRIGGER     ALTER TRIGGER [s.]t COMPILE;           （5.21.5，与 ENABLE/DISABLE 同级）
#        TYPE*       ALTER TYPE [s.]t COMPILE;              （5.20.5，改他人类型需 ALTER ANY TYPE）
#        失效索引    ALTER INDEX [s.]i REBUILD ONLINE;
#    · 采集开销：ADM_OBJECTS 三态一次扫描（com 实测约 1.9k 逻辑读）＋ 失效对象/索引明细，
#      全库对象极少失效时明细为空、报告里只显示计数，可随日报常驻
#
#  ★ 表空间已拆到 check_GaussDB_tablespace.sh（含单位判定/剩余空间/碎片对账），本脚本不再查 G1，
#    避免同一个指标两套阈值、邮件里出现两行表空间。
#
#  ★ G3/G4 字段于 2026-11-21 在 pr-db-smc-a 实测确认（见 sql/probe_redo_archive.sql）：
#    · DV_LOG 视图【不存在】，redo 使用率只能由 DV_LOG_FILES 的 (BYTES-FREE_SIZE)/BYTES 得出
#      （实测 FREE_SIZE = BYTES-WRITE_POS，两个字段互为印证；INACTIVE 组重用后只剩 512 字节日志头）
#    · 归档容量上限取参数 MAX_ARCH_FILES_SIZE（实测 42G），超过 ARCH_CLEAN_UPPER_LIMIT(85) 由引擎自动清理
#    · 归档明细 SEQUENCE# / NAME / FIRST_TIME / COMPLETION_TIME / BLOCKS / BLOCK_SIZE 均可用
#      报告里全部列出（不截断），NAME 按绝对路径原样展示
#    · DV_LOG_FILES【没有任何时间列】（实测列：ID/STATUS/TYPE/FILE_NAME/BYTES/WRITE_POS/FREE_SIZE/
#      RESET_ID/ASN/BLOCK_SIZE/CURRENT_POINT/ARCH_POS/FILE_ID/VERSION），
#      所以「本轮起始」只能取上一个归档组的 NEXT_TIME（该组写满切走的时刻 = 本组开始记录的时刻），
#      「预计切换」= 起始 + 剩余容量 ÷ 本轮平均速率。见 G4 CUR_WINDOW（2026-11-21 新增）。
#    · 归档组的 NEXT_TIME 还能反推「切组节奏」：本组 NEXT_TIME − 上组 NEXT_TIME。
#      本库常态约 1440 分钟（每天 02:31 切一组）；11-14 20:42~20:44 曾连续切 3 组、
#      其中一组仅 1.3 分钟写满 2 GB —— 这种瞬时爆发只看使用率百分比是发现不了的，
#      所以 SWITCH_RHYTHM 用【中位数】判常规节奏（一两次爆发会把平均值拉偏）。
#    · 唯一会因 redo 报 WARN 的组合：剩余 <5% 且归档占比 >=92%（马上写满又清不出去）。
#      速率 / ETA 本身只出 INFO —— redo 写满切组是正常循环，不是故障。
#
#  ★ L1 与其余检查项不同：它跑的是主机命令，不是 SQL
#    · 远端执行 df -hP（POSIX 格式，长设备名不会被折成两行，df -h 在部分机型会折行导致解析错位）
#    · 只统计 /dev/* 真实块设备；tmpfs / devtmpfs / shm / overlay 这类伪文件系统不参与判定
#    · 判定取「本机使用率最高的那个挂载点」出 1 行摘要，明细全部落在报告「主机文件系统」一节
#    · 阈值 DF_WARN_PCT / DF_CRIT_PCT（默认 80 / 90），可用环境变量覆盖
#
#  --deep 追加（手工排障用，开销大）
#    C2 连接分布   C3 应急会话   D3 被锁对象   D4 长事务
#    E1 慢SQL聚合  E3 Top SQL    F6 主机视角
#    G2 数据文件   G5 段排行 Top20
#    H1 备份记录   H2 备份进度   H4 归档缺口
#    I1 游标泄漏   I2 统计信息过期  I3 账号状态  I4 悬挂事务  I5 数据库 JOB
#    J1 快照列表   J4 实例指标趋势
#    K1~K7 Flowable 空间诊断（IBS_FLOWABLE，表大，务必低峰期）
#
#  连接方式 : ssh omm@<IP> + 目标机本机 zsql 以 SYSDBA 登录（与 export_wsr.sh 一致）
#             连接串自动在 "/ as SYSDBA" 与 "'/ as SYSDBA'" 两种写法间探测
#
#  产物（--out 目录下）
#    db_status_<库>.tsv        单库明细（长表，机读）
#    db_status_all.tsv         5 库合并明细
#    host_fs_<库>.tsv          主机文件系统明细（df -hP，每条 = 一个挂载点）
#    db_status_email.html      邮件正文用的「巡检摘要」片段（只含告警，内联样式）
#    db_status_<日期>.html     人读报告（告警汇总 + redo/归档 + 主机文件系统 + 分实例明细）
#    summary.txt               计数（INSTANCES/CRIT/WARN/UNKNOWN/STATUS_RC），供上层解析
#    raw/<库>_<检查项>.txt     采集失败或 --deep 项的原始输出（排障用）
#    run.log                   执行日志
#
#  退出码 : 0 正常（无告警） | 1 存在 WARN | 2 存在 CRIT | 3 至少一个库采集失败
#           任何单库失败都不会中断其余库；上层脚本据 2/3 判定是否记失败
# =============================================================================

# 自举：保证跑在真正的 bash 里（SUSE 的 /bin/sh 可能是 POSIX 模式）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi
set -uo pipefail
set +H
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
export LC_ALL=C          # 远端输出含中文时避免 awk 按字节切错，统一按字节处理

# ---------------------------------------------------------------------------
# 0. 配置（都可用环境变量覆盖）
# ---------------------------------------------------------------------------
SELF_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"

# 共享配置：只借用其中的 SSH_USER / SSH_PORT，其余与 WSR 无关
CONFIG_ENV="${CONFIG_ENV:-${BIN_PATH}/config.env}"
[ -r "$CONFIG_ENV" ] || { [ -r "${SELF_DIR}/config.env" ] && CONFIG_ENV="${SELF_DIR}/config.env"; }
if [ -r "$CONFIG_ENV" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_ENV" >/dev/null 2>&1 || true
fi

SSH_USER="${SSH_USER:-omm}"
SSH_PORT="${SSH_PORT:-22}"
SSH_OPTS=(-o ConnectTimeout=15 -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR)
ZSQL_BIN="${ZSQL_BIN:-zsql}"           # 目标机 zsql 命令名或绝对路径
QUERY_TIMEOUT="${QUERY_TIMEOUT:-60}"   # 单条检查的超时秒数（远端有 timeout 才生效）
CONN_CANDIDATES="${CONN_CANDIDATES:-/ as SYSDBA|'/ as SYSDBA'}"
DF_WARN_PCT="${DF_WARN_PCT:-80}"       # L1 主机文件系统：使用率 >= 80% 警告
DF_CRIT_PCT="${DF_CRIT_PCT:-90}"       # L1 主机文件系统：使用率 >= 90% 严重

DDATE="${DDATE:-$(date +%Y%m%d)}"
### 产物目录：空 = 参数解析完按「日报任务目录」算（见第 2 节）
### 以前默认落 ${PWD}/db_status_<时间>，手工在 /home/bservice/scripts 下跑会在脚本目录里堆一堆产物目录
SCRIPT_PATH="${SCRIPT_PATH:-/home/bservice/email}"
OUT_DIR="${OUT_DIR:-}"
DEEP=0
DRY_RUN=0
ONLY=""
CHECK_LIGHT="A1 B1 B2 C1 D1 D2 F1 F2 F3 F4 F5 G3 G4 G6 H3 L1"
CHECK_DEEP="C2 C3 D3 D4 E1 E3 F6 G2 G5 H1 H2 H4 I1 I2 I3 I4 I5 J1 J4 K1 K2 K3 K4 K5 K6 K7"

# 默认巡检目标：别名|IP（5 个实例，与 generateWSRReport.sh 保持一致）
# ★ 2026-12-13 起默认改指【b 节点】（当前主库所在节点；原为 a 节点）：
#     csa .115 (csa-b) / com .112 (com-b) / his .124 (his-b) / smc .121 (smc-b)
#     plt .118 本就是 plt-b，未变
#   要临时回到 a 节点：--db "csa|10.11.139.114" 逐个别名覆盖，或 GS_DB_TARGETS 整体覆盖
DEFAULT_TARGETS="csa|10.11.139.115;com|10.11.139.112;his|10.11.139.124;plt|10.11.139.118;smc|10.11.139.121"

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

usage() { sed -n '2,98p' "$0" | sed 's/^#//; s/^ //' ; }

chk_name() {
    case "$1" in
        A1) echo "关键参数" ;;        B1) echo "实例状态" ;;
        B2) echo "实例启动信息" ;;    C1) echo "连接使用率" ;;
        C2) echo "连接分布" ;;        C3) echo "应急会话" ;;
        D1) echo "长SQL(>30s)" ;;     D2) echo "锁等待阻塞链" ;;
        D3) echo "被锁对象" ;;        D4) echo "长事务" ;;
        E1) echo "慢SQL聚合" ;;       E3) echo "Top SQL" ;;
        F1) echo "内存" ;;            F2) echo "数据缓冲区" ;;
        F3) echo "系统统计" ;;        F4) echo "库缓存命中率" ;;
        F5) echo "等待事件Top10" ;;   F6) echo "主机视角" ;;
        G2) echo "数据文件" ;;
        G3) echo "归档日志" ;;        G4) echo "redo日志" ;;
        G5) echo "段排行Top20" ;;     G6) echo "失效对象与索引" ;;
        H1) echo "备份记录" ;;
        H2) echo "备份进度" ;;        H3) echo "主备延迟" ;;
        H4) echo "归档缺口" ;;        I1) echo "游标泄漏" ;;
        I2) echo "统计信息过期" ;;    I3) echo "账号状态" ;;
        I4) echo "悬挂事务" ;;        I5) echo "数据库JOB" ;;
        J1) echo "快照列表" ;;        J4) echo "实例指标趋势" ;;
        L1) echo "主机文件系统" ;;
        K1) echo "Flowable历史流程" ;;  K2) echo "未结束流程分布" ;;
        K3) echo "停留节点" ;;        K4) echo "bytearray构成" ;;
        K5) echo "大变量体积" ;;      K6) echo "死信任务" ;;
        K7) echo "孤儿bytearray" ;;
        *)  echo "未知检查项" ;;
    esac
}

# ---------------------------------------------------------------------------
# 1. 参数解析
# ---------------------------------------------------------------------------
TARGETS=""
while [ $# -gt 0 ]; do
    case "$1" in
        --deep)      DEEP=1; shift ;;
        --only)
            [ $# -ge 2 ] || die "--only 需要参数（如 com,his）"
            ONLY="$2"; shift 2 ;;
        --out|-o)
            [ $# -ge 2 ] || die "$1 需要目录参数"
            OUT_DIR="$2"; shift 2 ;;
        --db)
            [ $# -ge 2 ] || die "--db 需要 \"别名|IP\" 参数"
            TARGETS="${TARGETS}${TARGETS:+;}${2}"; shift 2 ;;
        -d|--date)
            [ $# -ge 2 ] || die "$1 需要日期参数（yyyyMMdd）"
            DDATE="$2"; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        --list)
            echo "常驻检查（随日报执行）："
            for c in $CHECK_LIGHT; do printf '  %-4s %s\n' "$c" "$(chk_name "$c")"; done
            echo ""
            echo "--deep 追加（手工排障）："
            for c in $CHECK_DEEP; do printf '  %-4s %s\n' "$c" "$(chk_name "$c")"; done
            exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

if [ -z "$TARGETS" ]; then
    TARGETS="${GS_DB_TARGETS:-$DEFAULT_TARGETS}"
fi

# 待跑检查项（CK_ARR 用来取个数，${#CHECKS} 是字符串长度，不能当条数用）
CHECKS="$CHECK_LIGHT"
[ "$DEEP" = "1" ] && CHECKS="$CHECKS $CHECK_DEEP"
read -r -a CK_ARR <<< "$CHECKS"
CHK_CNT="${#CK_ARR[@]}"

# --only 过滤
if [ -n "$ONLY" ]; then
    KEEP=""
    # 目标串是分号分隔（别名|IP;别名|IP），必须显式按 ';' 拆，直接用 for t in $TARGETS 只会拿到一整串，
    # 于是只有第一个别名能匹配、--only com 会误报「不在目标列表里」
    _O_SAVE="${IFS:- }"; IFS=';'
    for t in $TARGETS; do
        IFS="$_O_SAVE"
        a="${t%%|*}"
        case ",${ONLY}," in *",${a},"*) KEEP="${KEEP}${KEEP:+;}${t}" ;; esac
        IFS=';'
    done
    IFS="$_O_SAVE"
    [ -n "$KEEP" ] || die "--only 指定的库不在目标列表里：${ONLY}"
    TARGETS="$KEEP"
    unset KEEP
fi

# 解析成数组
ALIAS_ARR=(); IP_ARR=()
IFS=';' read -r -a _T_ARR <<< "$TARGETS"
for t in "${_T_ARR[@]}"; do
    [ -n "$t" ] || continue
    a="${t%%|*}"; ip="${t#*|}"
    if [ -z "$a" ] || [ -z "$ip" ] || [ "$a" = "$ip" ]; then
        warn "目标行格式不对，已跳过：'$t'（应为 别名|IP）"
        continue
    fi
    ALIAS_ARR+=("$a"); IP_ARR+=("$ip")
done
unset _T_ARR
[ "${#ALIAS_ARR[@]}" -gt 0 ] || die "没有可用的巡检目标（格式：别名|IP，多个用分号分隔）"

# ---------------------------------------------------------------------------
# 2. 目录与日志
# ---------------------------------------------------------------------------
# 默认产物目录：${TASKDIR}/db_status（TASKDIR 与 generateWSRReport.sh 同一套命名规则）
if [ -z "$OUT_DIR" ]; then
    TASKNAME="${TASKNAME:-A7_Zain_CRM_WSR_Report_${DDATE}00}"
    TASKDIR="${TASKDIR:-${SCRIPT_PATH}/${TASKNAME}}"
    OUT_DIR="${TASKDIR}/db_status"
fi
STATUS_DIR="${OUT_DIR}"
RAW_DIR="${STATUS_DIR}/raw"
mkdir -p "$STATUS_DIR" "$RAW_DIR" || die "无法创建产物目录：$STATUS_DIR"
RUN_LOG="${STATUS_DIR}/run.log"
: > "$RUN_LOG" 2>/dev/null || true
MKLOG=1

T_ALL0=$(date +%s)
hr() { printf '%s\n' "----------------------------------------------------------"; }

# ---------------------------------------------------------------------------
# 3. 检查项对应的 SQL（每项一个 .sql 文件，远端逐条执行、互不影响）
#    ⚠ 每个文件头部必须先发这几个 SET：zsql 是 SQL*Plus 兼容模式，
#      默认 LINESIZE=80 会把拼出来的长行折断，解析端只认行首是「检查项|」，
#      折行后整条数据就静默丢掉（看着跑通、其实没数据）。
# ---------------------------------------------------------------------------
SQL_PREAMBLE='SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 32767
SET FEEDBACK OFF
SET TRIMSPOOL ON'

#    统一输出格式：'检查项|对象|指标|数值|说明'
#    · 所有列都套 NVL，避免 NULL 让整行被 || 吞掉（这是最容易静默丢数据的坑）
#    · 自由文本一律 REPLACE 掉 '|' 和换行，保证本地按 '|' 切分安全
#    · 每项文件内多条语句，靠前的放最关键的那条：前一条失败不影响已输出的行
# ---------------------------------------------------------------------------
gen_sql() {
    case "$1" in

A1) cat <<'SQL'
-- A1 关键参数：LONGSQL_TIMEOUT 过高会让慢SQL不进 DV_LONG_SQL；STATS_LEVEL=BASIC 关掉DML变化量统计
SELECT 'A1|' || TRIM(NAME) || '|VALUE|' || TRIM(TO_CHAR(VALUE)) || '|DV_PARAMETERS'
  FROM DV_PARAMETERS
 WHERE NAME IN ('SESSIONS', 'LONGSQL_TIMEOUT', 'STATS_LEVEL', 'TIMED_STATS',
                'MAX_ARCH_FILES_SIZE', 'LOCK_WAIT_TIMEOUT', 'DATA_BUFFER_SIZE',
                'SHARED_POOL_SIZE', 'OPTIMIZED_WORKER_THREADS')
 ORDER BY NAME;
SQL
    ;;

B1) cat <<'SQL'
-- B1 实例状态：STATUS<>OPEN / OPEN_STATUS<>READ WRITE = 严重；LOG_MODE<>ARCHIVELOG = 警告
SELECT 'B1|' || NVL(NAME, '-') || '|STATUS|' || NVL(STATUS, '-') || '|DV_DATABASE'
  FROM DV_DATABASE;
SELECT 'B1|' || NVL(NAME, '-') || '|OPEN_STATUS|' || NVL(OPEN_STATUS, '-') || '|DV_DATABASE'
  FROM DV_DATABASE;
SELECT 'B1|' || NVL(NAME, '-') || '|LOG_MODE|' || NVL(LOG_MODE, '-') || '|DV_DATABASE'
  FROM DV_DATABASE;
SELECT 'B1|' || NVL(NAME, '-') || '|DATABASE_ROLE|' || NVL(DATABASE_ROLE, '-') || '|DV_DATABASE'
  FROM DV_DATABASE;
SELECT 'B1|' || NVL(NAME, '-') || '|DATABASE_CONDITION|' || NVL(DATABASE_CONDITION, '-') || '|DV_DATABASE'
  FROM DV_DATABASE;
SQL
    ;;

B2) cat <<'SQL'
-- B2 实例启动信息（本次不做跨次重启比对，仅记录 STARTUP_TIME 供人工核对）
SELECT 'B2|' || NVL(INSTANCE_NAME, '-') || '|STATUS|' || NVL(STATUS, '-') || '|DV_INSTANCE'
  FROM DV_INSTANCE;
SELECT 'B2|' || NVL(INSTANCE_NAME, '-') || '|STARTUP_TIME|' ||
       NVL(TO_CHAR(STARTUP_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') || '|DV_INSTANCE'
  FROM DV_INSTANCE;
SELECT 'B2|' || NVL(INSTANCE_NAME, '-') || '|HOST_NAME|' || NVL(HOST_NAME, '-') || '|DV_INSTANCE'
  FROM DV_INSTANCE;
SQL
    ;;

C1) cat <<'SQL'
-- C1 连接使用率：使用率在本地按 TOTAL_SESS / SESSIONS 计算
SELECT 'C1|GLOBAL|TOTAL_SESS|' || TO_CHAR(COUNT(*)) || '|DV_SESSIONS TYPE=USER'
  FROM DV_SESSIONS WHERE TYPE = 'USER';
SELECT 'C1|GLOBAL|ACTIVE_SESS|' ||
       TO_CHAR(SUM(CASE WHEN STATUS = 'ACTIVE' THEN 1 ELSE 0 END)) || '|DV_SESSIONS STATUS=ACTIVE'
  FROM DV_SESSIONS WHERE TYPE = 'USER';
SELECT 'C1|GLOBAL|MAX_SESS|' || NVL(TRIM(TO_CHAR(VALUE)), '-') || '|DV_PARAMETERS SESSIONS'
  FROM DV_PARAMETERS WHERE NAME = 'SESSIONS';
SQL
    ;;

D1) cat <<'SQL'
-- D1 正在执行且超过 30 秒的 SQL（单条 >60s 警告，>120s 严重）
--    CURRENT_SQL 只记 DML 且最多 1024 字节，完整文本用 SQL_ID 查 DV_SQLS / WSR
SELECT 'D1|' || SID || '|ELAPSED_S|' || TO_CHAR(ROUND(NVL(ELAPSED_TIME, 0) / 1000000, 1)) || '|' ||
       'user=' || NVL(USERNAME, '-') ||
       ';ip='   || NVL(CLIENT_IP, '-') ||
       ';prog=' || NVL(PROGRAM, '-') ||
       ';event='|| NVL(EVENT, '-') ||
       ';sql_id=' || NVL(SQL_ID, '-') ||
       ';sql=' || REPLACE(REPLACE(SUBSTR(NVL(CURRENT_SQL, '-'), 1, 120), '|', '/'), CHR(10), ' ')
  FROM DV_SESSIONS
 WHERE TYPE = 'USER'
   AND STATUS = 'ACTIVE'
   AND SQL_EXEC_START < SYSDATE - 30 / 86400
 ORDER BY SQL_EXEC_START;
SQL
    ;;

D2) cat <<'SQL'
-- D2 锁等待与阻塞链：谁在等、等谁（单次等待 >30s 警告，>120s 严重）
-- 先跑不依赖 DV_SESSION_WAITS 的兜底查询，再跑带等待秒数的明细：
-- 万一 DV_SESSION_WAITS 在这版实例上不可用，至少还有「有等待的会话」可看
SELECT 'D2|' || SID || '|WAIT|0|' ||
       'blocker=' || NVL(TO_CHAR(WAIT_SID), '-') ||
       ';event='  || NVL(EVENT, '-') ||
       ';w_user=' || NVL(USERNAME, '-') ||
       ';w_ip='   || NVL(CLIENT_IP, '-')
  FROM DV_SESSIONS
 WHERE TYPE = 'USER'
   AND WAIT_SID IS NOT NULL
   AND WAIT_SID <> SID;
SELECT 'D2|' || W.SID || '|WAIT_S|' || TO_CHAR(ROUND(NVL(WT.SECONDS_IN_WAIT, 0))) || '|' ||
       'blocker=' || NVL(TO_CHAR(W.WAIT_SID), '-') ||
       ';event='   || NVL(WT.EVENT, '-') ||
       ';w_user='  || NVL(W.USERNAME, '-') ||
       ';w_ip='    || NVL(W.CLIENT_IP, '-') ||
       ';b_user='  || NVL(B.USERNAME, '-') ||
       ';b_ip='    || NVL(B.CLIENT_IP, '-') ||
       ';b_status='|| NVL(B.STATUS, '-') ||
       ';b_sql='   || REPLACE(REPLACE(SUBSTR(NVL(B.CURRENT_SQL, '-'), 1, 100), '|', '/'), CHR(10), ' ')
  FROM DV_SESSIONS W
  JOIN DV_SESSION_WAITS WT ON WT.SID = W.SID
  LEFT JOIN DV_SESSIONS B  ON B.SID = W.WAIT_SID
 WHERE W.WAIT_SID IS NOT NULL
   AND W.WAIT_SID <> W.SID
 ORDER BY WT.SECONDS_IN_WAIT DESC;
SQL
    ;;

F1) cat <<'SQL'
-- F1 内存使用（容量型资源 >=85 警告，>=95 严重；缓存型池不判档，见判档分支说明）
--
--  ★ 2026-11-21 修复（原 SQL 5 个库全部 GS-00636 Invalid number）：
--    DV_MEM_STATS.USED_PERCENTAGE 是 VARCHAR(10)，值是 '23.08799%' 带百分号，
--    旧 SQL 写 ROUND(USED_PERCENTAGE,1) 直接在字符串上做数值运算 → Invalid number。
--    现在先 REPLACE 掉 % 再交给 awk 取整判定（不在库里 ROUND，避免再踩类型坑）。
SELECT 'F1|' || NVL(NAME, '-') || '|USED_PERCENTAGE|' ||
       NVL(REPLACE(NVL(USED_PERCENTAGE, '0'), '%', ''), '-') || '|' ||
       'total=' || NVL(TO_CHAR(TOTAL), '-') || ';used=' || NVL(TO_CHAR(USED), '-') ||
       ';raw='  || NVL(USED_PERCENTAGE, '-')
  FROM DV_MEM_STATS;
SQL
    ;;

F2) cat <<'SQL'
-- F2 数据缓冲区脏页占比（>=50% 警告，说明脏页刷不过来或有大事务堆积）
SELECT 'F2|' || NVL(NAME, '-') || '|DIRTY_PCT|' ||
       NVL(TO_CHAR(ROUND(CNUM_WRITE * 100 / GREATEST(SET_MSIZE, 1), 1)), '-') || '|' ||
       'set_msize=' || NVL(TO_CHAR(SET_MSIZE), '-') ||
       ';free='    || NVL(TO_CHAR(CNUM_FREE), '-') ||
       ';dirty='   || NVL(TO_CHAR(CNUM_WRITE), '-') ||
       ';pinned='  || NVL(TO_CHAR(CNUM_PINNED), '-')
  FROM DV_BUFFER_POOL_STATS;
SQL
    ;;

F3) cat <<'SQL'
-- F3 系统统计（累计值，自实例启动）：缓冲命中率 <95% 提示
SELECT 'F3|' || NVL(NAME, '-') || '|VALUE|' || NVL(TRIM(TO_CHAR(VALUE)), '-') || '|累计值'
  FROM DV_SYS_STATS
 WHERE NAME IN ('buffer gets', 'disk reads', 'sql executions', 'hard parses',
                'commits', 'rollbacks', 'redo size');
SELECT 'F3|GLOBAL|BUFFER_HIT_PCT|' ||
       TO_CHAR(ROUND((1 - MAX(CASE WHEN NAME = 'disk reads'   THEN TO_NUMBER(VALUE) ELSE 0 END) /
                          GREATEST(MAX(CASE WHEN NAME = 'buffer gets' THEN TO_NUMBER(VALUE) ELSE 0 END), 1)) * 100, 2)) ||
       '|累计值 1 - disk_reads/buffer_gets'
  FROM DV_SYS_STATS
 WHERE NAME IN ('buffer gets', 'disk reads');
SQL
    ;;

F4) cat <<'SQL'
-- F4 库缓存软解析命中率（<90% 提示 SQL 没用绑定变量）
--
--  ★ 2026-11-21 修复：DV_LIBRARY_CACHE 一个 NAMESPACE 可能有多行（实测 smc 的 DML 有两行：
--    一行 gets=9.69 亿、一行 gets=1），旧 SQL 逐行输出，报告取到最后一行 → 命中率显示 0%，
--    把真实的 99.99% 盖掉了。改为按 NAMESPACE 聚合；GETS 太小的样本交给 awk 判 N/A。
SELECT 'F4|' || NVL(NAMESPACE, '-') || '|HIT_PCT|' ||
       NVL(TO_CHAR(ROUND(SUM(GETHITS) * 100 / GREATEST(SUM(GETS), 1), 2)), '-') || '|' ||
       'gets='    || NVL(TO_CHAR(SUM(GETS)), '-') ||
       ';hits='   || NVL(TO_CHAR(SUM(GETHITS)), '-') ||
       ';reloads='|| NVL(TO_CHAR(SUM(RELOADS)), '-') ||
       ';rows='   || NVL(TO_CHAR(COUNT(*)), '-')
  FROM DV_LIBRARY_CACHE
 GROUP BY NAMESPACE;
SQL
    ;;

F5) cat <<'SQL'
-- F5 全实例等待事件 Top10（累计值，非 Idle）
SELECT 'F5|' || NVL(EVENT, '-') || '|WAITED_S|' ||
       NVL(TO_CHAR(ROUND(NVL(TIME_WAITED_MIRCO, 0) / 1000000, 1)), '-') || '|' ||
       'waits='  || NVL(TO_CHAR(TOTAL_WAITS), '-') ||
       ';class=' || NVL(WAIT_CLASS, '-') ||
       ';avg_us='|| NVL(TO_CHAR(AVERAGE_WAIT_MIRCO), '-')
  FROM DV_SYS_EVENTS
 WHERE WAIT_CLASS <> 'Idle'
 ORDER BY TIME_WAITED_MIRCO DESC
 LIMIT 10;
SQL
    ;;

H3) cat <<'SQL'
-- H3 主备复制状态与延迟（未部署备机时该视图不存在 → 本项记 UNKNOWN，不影响其他项）
--
--  ★ 2026-11-21 按 pr-db-smc-a / pr-db-plt-b 实测口径重写（见 sql/probe_ha_mem.sql）：
--    · STATUS 取值实测有 SHIFTING / DISCONNECTED / NOT RUNNING
--      - SHIFTING    ：异步复制的正常稳态（实测 FLUSH_LAG=0、REPLAY_LAG 个位数 ms、
--                      PEER_LSN 紧跟 LOCAL_LSN），**不是异常**，旧版按 <>CONNECTED 判严重属误报
--      - DISCONNECTED / NOT RUNNING：备机真的不可用，严重
--    · REPLAY_LAG / FLUSH_LAG 都是 BINARY_BIGINT，**单位毫秒**（不是 interval）：
--         断开期间该值随墙钟 1:1 增长（26 分钟涨 136 万），即 ms；
--         健康库为 6 / 18 / 116 这种个位~百位毫秒值
--      FLUSH_LAG=-1 表示「不适用」（备机未连上）
--    · PEER_LSN=0 且 LOCAL_SEND_POINT='0-0/0' 是断连的硬证据（plt 实测），
--      用来兜住「状态还显示 SHIFTING 但其实没在同步」的情况
--    · REPLAY_HAS_STOPPED=TRUE 表示回放线程已停 → 严重
--
--  一行一个 THREAD#，把判断所需字段全部塞进 detail，避免跨行判定
SELECT 'H3|' || THREAD# || '|HA_STATE|' || NVL(STATUS, '-') || '|' ||
       'peer='        || NVL(PEER_HOST, '-') ||
       ';net_mode='   || NVL(NET_MODE, '-') ||
       ';sync_status='|| NVL(SYNC_STATUS, '-') ||
       ';role='       || NVL(ROLE_VALID, '-') ||
       ';replay_ms='  || NVL(TO_CHAR(REPLAY_LAG), '-') ||
       ';flush_ms='   || NVL(TO_CHAR(FLUSH_LAG), '-') ||
       ';has_stopped='|| CASE WHEN REPLAY_HAS_STOPPED THEN 'TRUE' ELSE 'FALSE' END ||
       ';peer_lsn='   || NVL(TO_CHAR(PEER_LSN), '-') ||
       ';local_lsn='  || NVL(TO_CHAR(LOCAL_LSN), '-') ||
       ';send_point=' || NVL(LOCAL_SEND_POINT, '-')
  FROM DV_HA_SYNC_INFO;
SQL
    ;;

# ---------------------------- --deep 项 --------------------------------------

C2) cat <<'SQL'
-- C2 连接按客户端 IP / 程序 / 用户分布：看哪个服务占连接最多
SELECT 'C2|' || NVL(CLIENT_IP, '-') || '|CONN|' || TO_CHAR(COUNT(*)) || '|' ||
       'prog=' || NVL(PROGRAM, '-') || ';user=' || NVL(USERNAME, '-') ||
       ';active=' || TO_CHAR(SUM(CASE WHEN STATUS = 'ACTIVE' THEN 1 ELSE 0 END))
  FROM DV_SESSIONS
 WHERE TYPE = 'USER'
 GROUP BY CLIENT_IP, PROGRAM, USERNAME
 ORDER BY COUNT(*) DESC
 LIMIT 15;
SQL
    ;;

C3) cat <<'SQL'
-- C3 应急会话：EMERG_CNT > 0 表示普通连接池已用尽
SELECT 'C3|GLOBAL|EMERG_CNT|' || NVL(TO_CHAR(SUM(EMERG_SESSION_COUNT)), '-') || '|' ||
       'active_agent=' || NVL(TO_CHAR(SUM(ACTIVE_AGENT_COUNT)), '-') ||
       ';max_agent='   || NVL(TO_CHAR(SUM(MAX_AGENT_COUNT)), '-')
  FROM DV_REACTOR_POOLS;
SQL
    ;;

D3) cat <<'SQL'
-- D3 哪些表被锁、被谁锁
SELECT 'D3|' || NVL(OBJECT_NAME, '-') || '|LMODE|' || NVL(TO_CHAR(LMODE), '-') || '|' ||
       'sid='     || NVL(TO_CHAR(SESSION_ID), '-') ||
       ';user='   || NVL(USER_NAME, '-') ||
       ';os='     || NVL(CLIENT_OS_NAME, '-') ||
       ';prog='   || NVL(CLIENT_PROGREM, '-')
  FROM DV_LOCKED_OBJECTS
 ORDER BY OBJECT_NAME;
SQL
    ;;

D4) cat <<'SQL'
-- D4 长事务 / undo 占用（同一事务连续 3 次巡检都在且 UNDO_COUNT 增长 → 建议排查）
SELECT 'D4|' || T.SID || '|UNDO_COUNT|' || NVL(TO_CHAR(T.UNDO_COUNT), '-') || '|' ||
       'user='   || NVL(S.USERNAME, '-') ||
       ';ip='    || NVL(S.CLIENT_IP, '-') ||
       ';prog='  || NVL(S.PROGRAM, '-') ||
       ';status='|| NVL(S.STATUS, '-') ||
       ';logon=' || NVL(TO_CHAR(S.LOGON_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';sql='   || REPLACE(REPLACE(SUBSTR(NVL(S.CURRENT_SQL, '-'), 1, 100), '|', '/'), CHR(10), ' ')
  FROM DV_ALL_TRANS T
  JOIN DV_SESSIONS S ON S.SID = T.SID
 WHERE T.STATUS <> 'END'
 ORDER BY T.UNDO_COUNT DESC;
SQL
    ;;

E1) cat <<'SQL'
-- E1 最近 1 小时慢 SQL 按 SQL_ID 聚合（ELAPSED_TIME 单位毫秒）；重复出现的比单次最慢更值得先治
SELECT 'E1|' || NVL(SQL_ID, '-') || '|CNT|' || TO_CHAR(COUNT(*)) || '|' ||
       'max_ms=' || TO_CHAR(MAX(ELAPSED_TIME)) ||
       ';avg_ms=' || TO_CHAR(ROUND(AVG(ELAPSED_TIME))) ||
       ';ip='    || NVL(MAX(CLIENT_IP), '-') ||
       ';sql='   || REPLACE(REPLACE(SUBSTR(NVL(MAX(SQL_TEXT), '-'), 1, 120), '|', '/'), CHR(10), ' ')
  FROM DV_LONG_SQL
 WHERE CTIME >= SYSDATE - 1 / 24
 GROUP BY SQL_ID
 ORDER BY COUNT(*) * AVG(ELAPSED_TIME) DESC
 LIMIT 20;
SQL
    ;;

E3) cat <<'SQL'
-- E3 SQL 缓存累计最耗时 Top20（自实例启动；看区间变化用 WSR）
--    CON_WAIT_TIME 占比高说明慢在锁上，不是缺索引
SELECT 'E3|' || NVL(SQL_ID, '-') || '|TOTAL_S|' || TO_CHAR(ROUND(ELAPSED_TIME / 1000000, 1)) || '|' ||
       'execs='   || NVL(TO_CHAR(EXECUTIONS), '-') ||
       ';avg_ms=' || NVL(TO_CHAR(ROUND(ELAPSED_TIME / 1000 / GREATEST(EXECUTIONS, 1), 1)), '-') ||
       ';cpu_s='  || NVL(TO_CHAR(ROUND(CPU_TIME / 1000000, 1)), '-') ||
       ';io_s='   || NVL(TO_CHAR(ROUND(IO_WAIT_TIME / 1000000, 1)), '-') ||
       ';lock_s=' || NVL(TO_CHAR(ROUND(CON_WAIT_TIME / 1000000, 1)), '-') ||
       ';gets='   || NVL(TO_CHAR(BUFFER_GETS), '-') ||
       ';user='   || NVL(PARSING_USER_NAME, '-') ||
       ';sql='    || REPLACE(REPLACE(SUBSTR(NVL(SQL_TEXT, '-'), 1, 120), '|', '/'), CHR(10), ' ')
  FROM DV_SQLS
 ORDER BY ELAPSED_TIME DESC
 LIMIT 20;
SQL
    ;;

F6) cat <<'SQL'
-- F6 主机 CPU / 内存（数据库视角；磁盘与 IO 延迟请用主机监控）
SELECT 'F6|' || NVL(NAME, '-') || '|VALUE|' || NVL(TRIM(TO_CHAR(VALUE)), '-') || '|' || NVL(COMMENTS, '-')
  FROM DV_SYSTEM;
SQL
    ;;

G2) cat <<'SQL'
-- G2 数据文件及自动扩展上限（AUTO_EXTEND=N 且已接近满 → 会直接写失败）
SELECT 'G2|' || NVL(FILE_NAME, '-') || '|SIZE_GB|' || NVL(TO_CHAR(ROUND(BYTES / 1073741824, 2)), '-') || '|' ||
       'ts_id='     || NVL(TO_CHAR(TABLESPACE_ID), '-') ||
       ';auto_extend=' || NVL(AUTO_EXTEND, '-') ||
       ';max_gb='   || NVL(TO_CHAR(ROUND(MAX_SIZE / 1073741824, 2)), '-') ||
       ';status='   || NVL(STATUS, '-')
  FROM DV_DATA_FILES
 ORDER BY TABLESPACE_ID;
SQL
    ;;

G3) cat <<'SQL'
-- G3 归档日志：总量 / 容量占比 / 最近归档 / 全部明细（含绝对路径）
--   上限取参数 MAX_ARCH_FILES_SIZE（实测 42G），越过 ARCH_CLEAN_UPPER_LIMIT(85) 由引擎自动清理；
--   占比长期贴上限且不下降 → 归档盘要满，redo 无法切换，实例会被挂起（这才是最危险的场景）
SELECT 'G3|GLOBAL|ARCH_GB|' || NVL(TO_CHAR(ROUND(SUM(BLOCKS * BLOCK_SIZE) / 1073741824, 2)), '-') || '|' ||
       'cnt='          || TO_CHAR(COUNT(*)) ||
       ';min_seq='     || NVL(TO_CHAR(MIN(SEQUENCE#)), '-') ||
       ';max_seq='     || NVL(TO_CHAR(MAX(SEQUENCE#)), '-') ||
       ';last_done='   || NVL(TO_CHAR(MAX(COMPLETION_TIME), 'YYYY-MM-DD HH24:MI:SS'), '-')
  FROM DV_ARCHIVED_LOGS
 WHERE DELETED = 'NO';

-- 距上次归档的分钟数（单独一行：低频库归档本来就稀疏，阈值必须放宽，否则天天误报）
SELECT 'G3|GLOBAL|LAST_AGE_MIN|' || NVL(TO_CHAR(ROUND((SYSDATE - MAX(COMPLETION_TIME)) * 1440)), '-') || '|' ||
       'last_done=' || NVL(TO_CHAR(MAX(COMPLETION_TIME), 'YYYY-MM-DD HH24:MI:SS'), '-')
  FROM DV_ARCHIVED_LOGS
 WHERE DELETED = 'NO';

-- 归档相关参数：容量上限 / 归档目标路径 / 自动清理上下限
SELECT 'G3|' || TRIM(NAME) || '|PARAM|' || NVL(TRIM(TO_CHAR(VALUE)), '-') || '|archive'
  FROM DV_PARAMETERS
 WHERE TRIM(NAME) IN ('MAX_ARCH_FILES_SIZE', 'ARCHIVE_DEST_1', 'ARCH_CLEAN_UPPER_LIMIT', 'ARCH_CLEAN_LOWER_LIMIT', 'ARCHIVE_FORMAT')
 ORDER BY NAME;

-- 全部归档文件明细（不设 LIMIT：归档总量受 MAX_ARCH_FILES_SIZE 约束，本库约 20~40 个，全列不影响性能）
SELECT 'G3|' || TO_CHAR(SEQUENCE#) || '|SIZE_MB|' || NVL(TO_CHAR(ROUND(BLOCKS * BLOCK_SIZE / 1048576)), '-') || '|' ||
       'name='   || NVL(NAME, '-') ||
       ';first=' || NVL(TO_CHAR(FIRST_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';done='  || NVL(TO_CHAR(COMPLETION_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';thread='|| NVL(TO_CHAR(THREAD#), '-') ||
       ';status='|| NVL(STATUS, '-') ||
       ';gap_min='|| NVL(TO_CHAR(ROUND((NEXT_TIME - LAG(NEXT_TIME) OVER (ORDER BY SEQUENCE#)) * 1440)), '-') ||
       ';fill_min='|| NVL(TO_CHAR(ROUND((NEXT_TIME - FIRST_TIME) * 1440, 1)), '-') ||
       ';next_ts='|| NVL(TO_CHAR(NEXT_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-')
  FROM DV_ARCHIVED_LOGS
 WHERE DELETED = 'NO'
 ORDER BY SEQUENCE# DESC, COMPLETION_TIME DESC;
SQL
    ;;

G4) cat <<'SQL'
-- G4 在线 redo 日志：位置 / 大小 / 使用率
--   DV_LOG 视图不存在，使用率 = (BYTES - FREE_SIZE) / BYTES（实测 FREE_SIZE = BYTES - WRITE_POS）
--   INACTIVE 组被重用后重置为 512 字节（只剩日志头），所以真正有意义的只有 CURRENT 组
SELECT 'G4|GLOBAL|REDO_MB|' || NVL(TO_CHAR(ROUND(SUM(BYTES) / 1048576)), '-') || '|' ||
       'files=' || TO_CHAR(COUNT(*))
  FROM DV_LOG_FILES;

-- 当前写入组（使用率在此计算，缺这一行说明没有 CURRENT 组，属异常）
SELECT 'G4|GLOBAL|CUR_PCT|' ||
       NVL(TO_CHAR(ROUND((BYTES - FREE_SIZE) * 100.0 / NULLIF(BYTES, 0), 1)), '-') || '|' ||
       'id='       || NVL(TO_CHAR(ID), '-') ||
       ';size_mb=' || NVL(TO_CHAR(ROUND(BYTES / 1048576)), '-') ||
       ';asn='     || NVL(TO_CHAR(ASN), '-') ||
       ';file='    || NVL(FILE_NAME, '-')
  FROM DV_LOG_FILES
 WHERE STATUS = 'CURRENT';

-- 当前写入组的「起止时间 + 速率 + ETA」
--   DV_LOG_FILES 没有任何时间列（实测只有 ID/STATUS/TYPE/FILE_NAME/BYTES/WRITE_POS/FREE_SIZE/
--   RESET_ID/ASN/BLOCK_SIZE/CURRENT_POINT/ARCH_POS/FILE_ID/VERSION），
--   起点只能靠归档串起来：上一组的 NEXT_TIME 就是本组开始记录的时刻
SELECT 'G4|GLOBAL|CUR_WINDOW|' ||
       NVL(TO_CHAR(ROUND((SYSDATE - x.st) * 1440)), '-') || '|' ||
       'start_ts='   || NVL(TO_CHAR(x.st, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';age_min='   || NVL(TO_CHAR(ROUND((SYSDATE - x.st) * 1440)), '-') ||
       ';written_mb='|| NVL(TO_CHAR(ROUND((l.BYTES - l.FREE_SIZE) / 1048576, 1)), '-') ||
       ';size_mb='   || NVL(TO_CHAR(ROUND(l.BYTES / 1048576, 1)), '-') ||
       ';remain_mb=' || NVL(TO_CHAR(ROUND(l.FREE_SIZE / 1048576, 1)), '-') ||
       ';rate_mb_h=' || NVL(TO_CHAR(ROUND((l.BYTES - l.FREE_SIZE) / 1048576 * 60 /
                                         NULLIF((SYSDATE - x.st) * 1440, 0), 1)), '-') ||
       ';eta_ts='    || NVL(TO_CHAR(SYSDATE + (l.FREE_SIZE / 1048576) * (SYSDATE - x.st) /
                                    NULLIF((l.BYTES - l.FREE_SIZE) / 1048576, 0),
                                    'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';now_ts='    || TO_CHAR(SYSDATE, 'YYYY-MM-DD HH24:MI:SS')
  FROM DV_LOG_FILES l,
       (SELECT MAX(NEXT_TIME) AS st FROM DV_ARCHIVED_LOGS WHERE DELETED = 'NO') x
 WHERE l.STATUS = 'CURRENT';

-- 每个日志文件（含绝对路径，就是「日志位置」）
SELECT 'G4|' || NVL(TO_CHAR(ID), '-') || '|USED_PCT|' ||
       NVL(TO_CHAR(ROUND((BYTES - FREE_SIZE) * 100.0 / NULLIF(BYTES, 0), 1)), '-') || '|' ||
       'status='  || NVL(STATUS, '-') ||
       ';type='   || NVL(TYPE, '-') ||
       ';size_mb='|| NVL(TO_CHAR(ROUND(BYTES / 1048576)), '-') ||
       ';free_mb='|| NVL(TO_CHAR(ROUND(FREE_SIZE / 1048576)), '-') ||
       ';asn='    || NVL(TO_CHAR(ASN), '-') ||
       ';file='   || NVL(FILE_NAME, '-')
  FROM DV_LOG_FILES
 ORDER BY ID;
SQL
    ;;

G5) cat <<'SQL'
-- G5 最大的 20 个段（表大时较慢，放低峰期）
SELECT 'G5|' || NVL(OWNER, '-') || '.' || NVL(SEGMENT_NAME, '-') || '|SIZE_GB|' ||
       NVL(TO_CHAR(ROUND(BYTES / 1073741824, 2)), '-') || '|' ||
       'type=' || NVL(SEGMENT_TYPE, '-') ||
       ';ts='  || NVL(TABLESPACE_NAME, '-') ||
       ';part='|| NVL(PARTITION_NAME, '-')
  FROM ADM_SEGMENTS
 ORDER BY BYTES DESC
 LIMIT 20;
SQL
    ;;

G6) cat <<'SQL'
-- G6 失效对象与索引（对应告警「Invalid objects exist in the database」）
--   三态：INVALID / UNKNOWN / VALID(=USABLE)。GaussDB 100 比 Oracle 多一个 UNKNOWN，
--   只查 INVALID 会漏，告警消不掉往往就是 UNKNOWN 在作祟（文档 5.17.14 把它与 INVALID 并列待重编译）。

-- G6-1 对象三态计数：一次全扫算完，判定端再拆成 INVALID_CNT / UNKNOWN_CNT / USABLE_CNT 三个指标
SELECT 'G6|GLOBAL|OBJ_STAT|' || NVL(TO_CHAR(COUNT(*)), '0') || '|' ||
       'invalid=' || NVL(TO_CHAR(SUM(CASE WHEN STATUS = 'INVALID' THEN 1 ELSE 0 END)), '0') ||
       ';unknown=' || NVL(TO_CHAR(SUM(CASE WHEN STATUS = 'UNKNOWN' THEN 1 ELSE 0 END)), '0') ||
       ';usable='  || NVL(TO_CHAR(SUM(CASE WHEN STATUS = 'VALID'   THEN 1 ELSE 0 END)), '0') ||
       ';now='     || TO_CHAR(SYSDATE, 'YYYY-MM-DD HH24:MI:SS')
  FROM ADM_OBJECTS
 WHERE TEMPORARY = 'N';

-- G6-2 索引可用性计数：失效 = STATUS NOT IN ('VALID','USABLE')
--   口径与引擎自带监控（OMM SQL_ID 2184847286）一致，比死写 ='INVALID' 稳，不会漏第三种取值
SELECT 'G6|GLOBAL|BAD_INDEX_CNT|' ||
       NVL(TO_CHAR(SUM(CASE WHEN STATUS NOT IN ('VALID', 'USABLE') THEN 1 ELSE 0 END)), '0') || '|' ||
       'dup='   || NVL(TO_CHAR(SUM(CASE WHEN IS_DUPLICATE = 'Y' THEN 1 ELSE 0 END)), '0') ||
       ';total=' || NVL(TO_CHAR(COUNT(*)), '0')
  FROM ADM_INDEXES
 WHERE OWNER NOT IN ('SYS');

-- G6-3 失效对象明细（不排 SYS：告警是全库的，SYS 侧失效同样要看见）
--   保留 SUBOBJECT_NAME 级：分区/子分区自身的失效不能靠父对象代表
SELECT 'G6|' || NVL(OWNER, '-') || '.' || NVL(OBJECT_NAME, '-') || '|BAD_OBJECT|' ||
       NVL(OBJECT_TYPE, '-') || '|' ||
       'status='     || NVL(STATUS, '-') ||
       ';last_ddl='  || NVL(TO_CHAR(LAST_DDL_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';sub='       || NVL(SUBOBJECT_NAME, '-') ||
       ';created='   || NVL(TO_CHAR(CREATED, 'YYYY-MM-DD HH24:MI:SS'), '-')
  FROM ADM_OBJECTS
 WHERE TEMPORARY = 'N'
   AND STATUS IN ('INVALID', 'UNKNOWN')
 ORDER BY CASE WHEN STATUS = 'INVALID' THEN 1 ELSE 2 END, OWNER, OBJECT_TYPE, OBJECT_NAME;

-- G6-4 失效/重复索引明细（重复索引 IS_DUPLICATE='Y' 是库自己标出来的可清理项）
SELECT 'G6|' || NVL(OWNER, '-') || '.' || NVL(INDEX_NAME, '-') || '|BAD_INDEX|' ||
       NVL(STATUS, '-') || '|' ||
       'table='  || NVL(TABLE_NAME, '-') ||
       ';dup='   || NVL(IS_DUPLICATE, '-') ||
       ';cols='  || NVL(SUBSTR(COLUMNS, 1, 160), '-') ||
       ';mb='    || NVL(TO_CHAR(ROUND(BYTES / 1048576, 1)), '-')
  FROM ADM_INDEXES
 WHERE OWNER NOT IN ('SYS')
   AND (STATUS NOT IN ('VALID', 'USABLE') OR IS_DUPLICATE = 'Y')
 ORDER BY STATUS, OWNER, TABLE_NAME, INDEX_NAME;
SQL
    ;;

H1) cat <<'SQL'
-- H1 最近 10 次备份记录（7 天内无成功全量，或最近一次不成功 → 严重）
SELECT 'H1|' || NVL(TYPE, '-') || '|STATUS|' || NVL(STATUS, '-') || '|' ||
       'tag='   || NVL(TAG, '-') ||
       ';level='|| NVL(INCREMENTAL_LEVEL, '-') ||
       ';start='|| NVL(TO_CHAR(START_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';done=' || NVL(TO_CHAR(COMPLETION_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';dir='  || NVL(DIR, '-')
  FROM SYS_BACKUP_SETS
 ORDER BY COMPLETION_TIME DESC
 LIMIT 10;
SQL
    ;;

H2) cat <<'SQL'
-- H2 正在执行的备份 / 恢复进度
SELECT 'H2|' || NVL(TYPE, '-') || '|PROGRESS|' || NVL(TO_CHAR(PROGRESS), '-') || '|' ||
       'stage=' || NVL(STAGE, '-') ||
       ';status='|| NVL(STATUS, '-') ||
       ';err_no='|| NVL(ERR_NO, '-') ||
       ';err_msg=' || REPLACE(REPLACE(SUBSTR(NVL(ERR_MSG, '-'), 1, 120), '|', '/'), CHR(10), ' ')
  FROM DV_BACKUP_PROCESSES;
SQL
    ;;

H4) cat <<'SQL'
-- H4 归档缺口（有记录说明备机缺归档）
SELECT 'H4|GLOBAL|GAP_CNT|' || TO_CHAR(COUNT(*)) || '|DV_ARCHIVE_GAPS'
  FROM DV_ARCHIVE_GAPS;
SQL
    ;;

I1) cat <<'SQL'
-- I1 游标泄漏：单个会话打开的游标特别多
SELECT 'I1|' || SESSION_ID || '|OPEN_CURSOR|' || TO_CHAR(COUNT(*)) || '|' ||
       'user=' || NVL(USER_NAME, '-')
  FROM DV_OPEN_CURSORS
 GROUP BY SESSION_ID, USER_NAME
HAVING COUNT(*) > 200
 ORDER BY COUNT(*) DESC
 LIMIT 20;
SQL
    ;;

I2) cat <<'SQL'
-- I2 统计信息过期：变化量 >10%，或超过 30 天没 ANALYZE
--    ADM_TAB_MODIFICATIONS 有 15 分钟以上延迟，STATS_LEVEL=BASIC 时无数据
SELECT 'I2|' || T.OWNER || '.' || T.TABLE_NAME || '|CHANGED_ROWS|' ||
       NVL(TO_CHAR(NVL(M.INSERTS, 0) + NVL(M.UPDATES, 0) + NVL(M.DELETES, 0)), '-') || '|' ||
       'rows=' || NVL(TO_CHAR(T.NUM_ROWS), '-') ||
       ';last_analyzed=' || NVL(TO_CHAR(T.LAST_ANALYZED, 'YYYY-MM-DD HH24:MI:SS'), '从未ANALYZE')
  FROM ADM_TABLES T
  LEFT JOIN ADM_TAB_MODIFICATIONS M
         ON M.TABLE_OWNER = T.OWNER
        AND M.TABLE_NAME  = T.TABLE_NAME
        AND M.PARTITION_NAME IS NULL
 WHERE T.OWNER NOT IN ('SYS', 'PUBLIC')
   AND (T.LAST_ANALYZED IS NULL
        OR T.LAST_ANALYZED < SYSDATE - 30
        OR (NVL(M.INSERTS, 0) + NVL(M.UPDATES, 0) + NVL(M.DELETES, 0)) > GREATEST(NVL(T.NUM_ROWS, 1), 1) * 0.1)
 ORDER BY 2 DESC
 LIMIT 50;
SQL
    ;;

I3) cat <<'SQL'
-- I3 账号状态：锁定 / 过期 / 15 天内将过期（密码一过期，所有服务会同时连不上）
SELECT 'I3|' || NVL(USERNAME, '-') || '|ACCOUNT_STATUS|' || NVL(ACCOUNT_STATUS, '-') || '|' ||
       'lock_date='   || NVL(TO_CHAR(LOCK_DATE, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';expiry_date='|| NVL(TO_CHAR(EXPIRY_DATE, 'YYYY-MM-DD HH24:MI:SS'), '-')
  FROM ADM_USERS
 WHERE ACCOUNT_STATUS <> 'OPEN'
    OR EXPIRY_DATE < SYSDATE + 15;
SQL
    ;;

I4) cat <<'SQL'
-- I4 悬挂的两阶段事务
SELECT 'I4|GLOBAL|PENDING_CNT|' || TO_CHAR(COUNT(*)) || '|ADM_2PC_PENDING'
  FROM ADM_2PC_PENDING;
SQL
    ;;

I5) cat <<'SQL'
-- I5 数据库 JOB 有失败或 BROKEN
SELECT 'I5|' || JOB || '|FAILURES|' || NVL(TO_CHAR(FAILURES), '0') || '|' ||
       'schema=' || NVL(SCHEMA_USER, '-') ||
       ';broken='|| NVL(BROKEN, '-') ||
       ';last='  || NVL(TO_CHAR(LAST_DATE, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';next='  || NVL(TO_CHAR(NEXT_DATE, 'YYYY-MM-DD HH24:MI:SS'), '-') ||
       ';what='  || REPLACE(REPLACE(SUBSTR(NVL(WHAT, '-'), 1, 100), '|', '/'), CHR(10), ' ')
  FROM ADM_JOBS
 WHERE BROKEN = 'Y' OR FAILURES > 0;
SQL
    ;;

J1) cat <<'SQL'
-- J1 最近 48 个 WSR 快照
SELECT 'J1|' || SNAP_ID || '|SNAPSHOT|' || NVL(TO_CHAR(SNAP_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') || '|' ||
       'sessions=' || NVL(TO_CHAR(SESSIONS), '-')
  FROM WSR_SNAPSHOT
 ORDER BY SNAP_ID DESC
 LIMIT 48;
SQL
    ;;

J4) cat <<'SQL'
-- J4 最近一天的实例指标趋势（会话数、活跃数、锁数、表空间剩余、undo）
SELECT 'J4|' || NVL(TO_CHAR(SNAP_TIME, 'YYYY-MM-DD HH24:MI:SS'), '-') || '|SESSIONS|' ||
       NVL(TO_CHAR(SESSION_NUM), '-') || '|' ||
       'active=' || NVL(TO_CHAR(ACTIVE_SESS_NUM), '-') ||
       ';locks=' || NVL(TO_CHAR(LOCK_NUM), '-') ||
       ';trans=' || NVL(TO_CHAR(TRANSACTION_NUM), '-') ||
       ';ts_free=' || NVL(TO_CHAR(TS_USER_FREE), '-') ||
       ';undo_pages=' || NVL(TO_CHAR(UNDO_PAGES), '-')
  FROM WSR_INSTANCE_SNAP
 WHERE SNAP_TIME >= SYSDATE - 1
 ORDER BY SNAP_TIME;
SQL
    ;;

K1) cat <<'SQL'
-- K1 Flowable 历史流程按月分布：已结束 / 未结束（决定能清多少）
SELECT 'K1|' || TO_CHAR(START_TIME_, 'YYYY-MM') || '|ENDED|' ||
       TO_CHAR(SUM(CASE WHEN END_TIME_ IS NOT NULL THEN 1 ELSE 0 END)) || '|' ||
       'running=' || TO_CHAR(SUM(CASE WHEN END_TIME_ IS NULL THEN 1 ELSE 0 END))
  FROM IBS_FLOWABLE.ACT_HI_PROCINST
 GROUP BY TO_CHAR(START_TIME_, 'YYYY-MM')
 ORDER BY TO_CHAR(START_TIME_, 'YYYY-MM');
SQL
    ;;

K2) cat <<'SQL'
-- K2 一直没结束的流程，按流程定义和开始月份（判断是不是卡单）
SELECT 'K2|' || NVL(D.KEY_, '-') || '|RUNNING|' || TO_CHAR(COUNT(*)) || '|' ||
       'mon=' || TO_CHAR(E.START_TIME_, 'YYYY-MM')
  FROM IBS_FLOWABLE.ACT_RU_EXECUTION E
  JOIN IBS_FLOWABLE.ACT_RE_PROCDEF  D ON D.ID_ = E.PROC_DEF_ID_
 WHERE E.PARENT_ID_ IS NULL
 GROUP BY D.KEY_, TO_CHAR(E.START_TIME_, 'YYYY-MM')
 ORDER BY COUNT(*) DESC
 LIMIT 50;
SQL
    ;;

K3) cat <<'SQL'
-- K3 没结束的流程停在哪个节点
SELECT 'K3|' || NVL(D.KEY_, '-') || '|STUCK|' || TO_CHAR(COUNT(*)) || '|' ||
       'act=' || NVL(A.ACT_NAME_, A.ACT_ID_) ||
       ';type=' || NVL(A.ACT_TYPE, '-') ||
       ';oldest=' || NVL(TO_CHAR(MIN(A.START_TIME_), 'YYYY-MM-DD HH24:MI:SS'), '-')
  FROM IBS_FLOWABLE.ACT_RU_ACTINST A
  JOIN IBS_FLOWABLE.ACT_RE_PROCDEF D ON D.ID_ = A.PROC_DEF_ID_
 WHERE A.END_TIME_ IS NULL
 GROUP BY D.KEY_, A.ACT_ID_, A.ACT_NAME_, A.ACT_TYPE
 ORDER BY COUNT(*) DESC
 LIMIT 30;
SQL
    ;;

K4) cat <<'SQL'
-- K4 ACT_GE_BYTEARRAY 都存了什么（var-xxx / hist.var-xxx / 异常堆栈）
SELECT 'K4|' || NVL(NAME_, '(null)') || '|CNT|' || TO_CHAR(COUNT(*)) || '|ACT_GE_BYTEARRAY'
  FROM IBS_FLOWABLE.ACT_GE_BYTEARRAY
 WHERE DEPLOYMENT_ID_ IS NULL
 GROUP BY NAME_
 ORDER BY COUNT(*) DESC
 LIMIT 30;
SQL
    ;;

K5) cat <<'SQL'
-- K5 大变量平均多大（⚠ 取 BLOB 长度的函数以 GaussDB 100 为准，失败则本项 UNKNOWN）
SELECT 'K5|' || NVL(NAME_, '(null)') || '|AVG_KB|' ||
       TO_CHAR(ROUND(AVG(DBMS_LOB.GETLENGTH(BYTES_)) / 1024, 1)) || '|' ||
       'cnt='  || TO_CHAR(COUNT(*)) ||
       ';total_gb=' || TO_CHAR(ROUND(SUM(DBMS_LOB.GETLENGTH(BYTES_)) / 1073741824, 2))
  FROM IBS_FLOWABLE.ACT_GE_BYTEARRAY
 WHERE DEPLOYMENT_ID_ IS NULL
   AND NAME_ IN ('var-batchFileLineDataList', 'hist.var-batchFileLineDataList',
                 'var-memberContextMap', 'hist.var-memberContextMap')
 GROUP BY NAME_;
SQL
    ;;

K6) cat <<'SQL'
-- K6 死信任务（失败的异步任务，自动重试被关为 0，每条带一个异常堆栈）
SELECT 'K6|' || NVL(ELEMENT_ID_, '-') || '|DEADLETTER|' || TO_CHAR(COUNT(*)) || '|' ||
       'oldest=' || NVL(TO_CHAR(MIN(CREATE_TIME_), 'YYYY-MM-DD HH24:MI:SS'), '-')
  FROM IBS_FLOWABLE.ACT_RU_DEADLETTER_JOB
 GROUP BY ELEMENT_ID_
 ORDER BY COUNT(*) DESC
 LIMIT 30;
SQL
    ;;

K7) cat <<'SQL'
-- K7 孤儿 bytearray：没有任何表引用（表很大，务必低峰期跑）
SELECT 'K7|GLOBAL|ORPHAN_CNT|' || TO_CHAR(COUNT(*)) || '|ACT_GE_BYTEARRAY 无引用'
  FROM IBS_FLOWABLE.ACT_GE_BYTEARRAY B
 WHERE B.DEPLOYMENT_ID_ IS NULL
   AND NOT EXISTS (SELECT 1 FROM IBS_FLOWABLE.ACT_RU_VARIABLE       X WHERE X.BYTEARRAY_ID_ = B.ID_)
   AND NOT EXISTS (SELECT 1 FROM IBS_FLOWABLE.ACT_HI_VARINST        X WHERE X.BYTEARRAY_ID_ = B.ID_)
   AND NOT EXISTS (SELECT 1 FROM IBS_FLOWABLE.ACT_HI_DETAIL         X WHERE X.BYTEARRAY_ID_ = B.ID_)
   AND NOT EXISTS (SELECT 1 FROM IBS_FLOWABLE.ACT_RU_JOB            X WHERE B.ID_ IN (X.EXCEPTION_STACK_ID_, X.CUSTOM_VALUES_ID_))
   AND NOT EXISTS (SELECT 1 FROM IBS_FLOWABLE.ACT_RU_TIMER_JOB      X WHERE B.ID_ IN (X.EXCEPTION_STACK_ID_, X.CUSTOM_VALUES_ID_))
   AND NOT EXISTS (SELECT 1 FROM IBS_FLOWABLE.ACT_RU_SUSPENDED_JOB  X WHERE B.ID_ IN (X.EXCEPTION_STACK_ID_, X.CUSTOM_VALUES_ID_))
   AND NOT EXISTS (SELECT 1 FROM IBS_FLOWABLE.ACT_RU_DEADLETTER_JOB X WHERE B.ID_ IN (X.EXCEPTION_STACK_ID_, X.CUSTOM_VALUES_ID_))
   AND NOT EXISTS (SELECT 1 FROM IBS_FLOWABLE.ACT_RU_HISTORY_JOB    X WHERE B.ID_ IN (X.EXCEPTION_STACK_ID_, X.CUSTOM_VALUES_ID_, X.ADV_HANDLER_CFG_ID_))
   AND NOT EXISTS (SELECT 1 FROM IBS_FLOWABLE.ACT_RE_MODEL          X WHERE B.ID_ IN (X.EDITOR_SOURCE_VALUE_ID_, X.EDITOR_SOURCE_EXTRA_VALUE_ID_));
SQL
    ;;

    *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# 4. 远端执行：上传 SQL → 逐条 zsql → 回传标记流
# ---------------------------------------------------------------------------
WORK="$(mktemp -d "/tmp/gscheck.XXXXXX")" || die "无法创建临时目录"
trap 'rm -rf "$WORK"' EXIT INT TERM

# 生成 SQL 文件（所有库共用同一套，只上传一次到各库）
SQL_CNT=0
for c in $CHECKS; do
    # L1 走主机命令（df -hP），没有 SQL，单独生成 HOST.sh（见下）
    [ "$c" = "L1" ] && continue
    if ! SQLTXT="$(gen_sql "$c" 2>/dev/null)" || [ -z "$SQLTXT" ]; then
        warn "检查项 ${c} 未定义 SQL，已跳过"
        continue
    fi
    # 规范化：去注释、去空行，并把每条语句压成「单行 + 分号」。
    #   zsql 是 SQL*Plus 兼容模式：行式执行时多行语句会报错，语句式执行时单行同样正确，
    #   所以单行是两边都安全的唯一写法（本机经验：折行/多行都会让结果静默变形）。
    { printf '%s\n' "$SQL_PREAMBLE"
      printf '%s\n' "$SQLTXT" | awk '
          /^[[:space:]]*(--|$)/ { next }
          {
              l = $0
              gsub(/[[:space:]]+/, " ", l)
              sub(/^ /, "", l); sub(/ $/, "", l)
              buf = (buf == "" ? l : buf " " l)
              if (l ~ /;[[:space:]]*$/) { print buf; buf = "" }
          }
          END { if (buf != "") print buf }'
    } > "${WORK}/${c}.sql"
    SQL_CNT=$((SQL_CNT + 1))
done
unset SQLTXT
[ "$SQL_CNT" -gt 0 ] || die "没有任何可执行的检查项"

# L1 主机文件系统：远端执行 df -hP，输出与 SQL 项同一套「L1|对象|指标|值|明细」协议
#   · 用 -P（POSIX）而不是裸 df -h：设备名长时 df -h 会折成两行，解析必错位
#   · 只取 /dev/* 真实块设备，tmpfs/devtmpfs/shm 这类伪文件系统不参与判定（否则天天满屏 1%）
case " ${CHECKS} " in
*" L1 "*)
cat > "${WORK}/HOST.sh" <<'HOST'
LC_ALL=C df -hP 2>/dev/null | LC_ALL=C awk '
    NR == 1 { next }
    $1 ~ /^\/dev\// && NF >= 6 {
        mnt = $6
        for (i = 7; i <= NF; i++) mnt = mnt " " $i
        p = $5; gsub(/%/, "", p)
        n++
        printf "L1|%s|USE_PCT|%s|dev=%s;size=%s;used=%s;avail=%s\n", mnt, p, $1, $2, $3, $4
        if (n == 1 || p + 0 > mx) { mx = p + 0; md = $1; mm = mnt; ms = $2; mu = $3; ma = $4 }
    }
    END {
        if (n > 0)
            printf "L1|%s|MAX_USE_PCT|%d|dev=%s;size=%s;used=%s;avail=%s;fs=%d\n", mm, mx, md, ms, mu, ma, n
        else
            print "L1|GLOBAL|MAX_USE_PCT|-|df 未返回任何 /dev/* 文件系统"
    }
'
HOST
    ;;
esac

# 远端执行器（本地写好，用 ssh "VAR=.. bash -s" 传进去，避免层层嵌套引号）
cat > "${WORK}/runner.sh" <<'RUNNER'
set -u
cd "$RDIR" || exit 9
trap 'cd /tmp; rm -rf "$RDIR" 2>/dev/null' EXIT
# 主机侧检查（L1 df -hP）：与 SQL 项同一套标记协议，失败也只是少几行，不影响后面的 SQL
if [ -f "HOST.sh" ]; then
    echo "@@BEGIN:L1@@"
    bash HOST.sh 2>&1 | sed 's/\r$//'
    echo "@@END:L1@@"
fi
for f in *.sql; do
    [ -f "$f" ] || continue
    id="${f%.sql}"
    echo "@@BEGIN:${id}@@"
    if [ -n "${TO:-}" ]; then
        ${TO} "${QT}" ${ZSQL} ${CONN} < "$f" 2>&1 | sed 's/\r$//'
    else
        ${ZSQL} ${CONN} < "$f" 2>&1 | sed 's/\r$//'
    fi
    echo "@@END:${id}@@"
done
RUNNER

# 给一整个库跑完全部检查项，输出标记流到 stdout
run_one_db() {
    local alias="$1" ip="$2" rdir rc

    if ! ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" true >/dev/null 2>&1; then
        err "    [${alias}] ssh 不通：${SSH_USER}@${ip}"
        printf 'FATAL|%s|ssh不通|%s\n' "${alias}" "ssh 互信不通，请先 ssh-copy-id"
        return 1
    fi

    # zsql 路径（优先绝对路径；否则从登录 shell 的 PATH 里找）
    local rzsql
    case "$ZSQL_BIN" in
        /*) rzsql="$ZSQL_BIN" ;;
        *)  rzsql="$(ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
                      "bash -lc 'command -v ${ZSQL_BIN} 2>/dev/null'" 2>/dev/null \
                      | tr -d '\r' | grep -E '^/' | head -1)" ;;
    esac
    if [ -z "$rzsql" ]; then
        err "    [${alias}] 目标机找不到 ${ZSQL_BIN}"
        printf 'FATAL|%s|找不到zsql|%s\n' "${alias}" "目标机找不到 ${ZSQL_BIN}，可用 ZSQL_BIN=/opt/gaussdb/app/bin/zsql 指定"
        return 1
    fi

    # 连接串探测：能跑通 DV_SESSIONS 即算成功
    local conn="" cand out
    local IFS_SAVE="$IFS"
    IFS='|' read -r -a _CANDS <<< "$CONN_CANDIDATES"
    IFS="$IFS_SAVE"
    for cand in "${_CANDS[@]}"; do
        out="$(printf '%s\n' "SELECT 'PROBE|' || TO_CHAR(COUNT(*)) FROM DV_SESSIONS;" \
                | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" "${rzsql} ${cand}" 2>&1 | tr -d '\r')"
        if printf '%s\n' "$out" | grep -q 'PROBE|'; then conn="$cand"; break; fi
        if printf '%s\n' "$out" | grep -qiE 'GS-00332|uds connection|Connection refused|errno: *111'; then
            err "    [${alias}] 实例连不上（UDS 本地 socket 被拒绝）"
            printf 'FATAL|%s|实例未服务|%s\n' "${alias}" "实例未服务（errno 111），请确认进程与 socket"
            return 1
        fi
    done
    unset _CANDS
    # 远端通过环境变量传 CONN，词拆分后引号字符会变成字面量，这里先剥掉
    local conn_send="${conn//\'/}"
    if [ -z "$conn" ]; then
        err "    [${alias}] zsql 登录失败（SYSDBA 两种写法均不通）"
        printf 'FATAL|%s|登录失败|%s\n' "${alias}" "zsql / as SYSDBA 登录失败：$(printf '%s' "$out" | head -1)"
        return 1
    fi

    # 上传 SQL 包
    rdir="/tmp/gscheck_${alias}_$$"
    if ! tar cf - -C "$WORK" . 2>/dev/null \
        | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
          "rm -rf '${rdir}'; mkdir -p '${rdir}' && tar xf - -C '${rdir}'" 2>/dev/null; then
        err "    [${alias}] SQL 包上传失败"
        printf 'FATAL|%s|上传失败|%s\n' "${alias}" "SQL 包上传失败：${rdir}"
        return 1
    fi

    # 远端是否有 timeout 命令（有则限制单条检查耗时）
    local to=""
    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" 'command -v timeout >/dev/null 2>&1' 2>/dev/null \
        && to="timeout"

    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
        "RDIR='${rdir}' ZSQL='${rzsql}' CONN=\"${conn_send}\" QT='${QUERY_TIMEOUT}' TO='${to}' bash -s" \
        < "${WORK}/runner.sh" 2>&1 | tr -d '\r'
    rc=$?

    # 正常路径远端已自清；异常时补一刀
    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" "rm -rf '${rdir}'" >/dev/null 2>&1 || true
    return $rc
}

# ---------------------------------------------------------------------------
# 5. 解析：标记流 → 长表明细
# ---------------------------------------------------------------------------
# 输出列：ALIAS  CHECK  SCOPE  METRIC  VALUE  DETAIL
parse_stream() {
    local alias="$1" file="$2" out="$3"
    awk -v alias="$alias" -v rawdir="$RAW_DIR" -v out="$out" '
        function flush_block(   i, first) {
            if (cur == "") return
            if (ndata == 0) {
                if (errline != "") {
                    printf "%s\t%s\t-\tCOLLECT\tFAIL\t%s\n", alias, cur, errline >> out
                } else {
                    # 没报错但没有行：多数检查项属于「没有异常对象」，属正常（如 D1 没有超 30s 的 SQL）
                    printf "%s\t%s\t-\tNONE\t无记录\t本次查询未返回数据行\n", alias, cur >> out
                }
            }
            if (ndata == 0 || keepraw) {
                f = rawdir "/" alias "_" cur ".txt"
                for (i = 1; i <= nbuf; i++) print buf[i] > f
                close(f)
            }
            cur = ""; ndata = 0; errline = ""; nbuf = 0; keepraw = 0
        }
        BEGIN { FS = "\t"; cur = ""; ndata = 0; nbuf = 0; errline = ""; keepraw = 0 }
        /^@@BEGIN:/ {
            flush_block()
            id = $0
            sub(/^@@BEGIN:/, "", id); sub(/@@$/, "", id)
            cur = id
            next
        }
        /^@@END:/ { flush_block(); next }
        {
            if (cur == "") next
            nbuf++
            if (nbuf <= 400) buf[nbuf] = $0
            # 行首必须是「本检查项|」，防止上一项的尾巴被错算
            if (index($0, cur "|") == 1) {
                line = $0
                gsub(/\|/, "\t", line)
                print alias "\t" line >> out
                ndata++
                next
            }
            if (errline == "" && $0 ~ /GS-[0-9][0-9][0-9][0-9][0-9]|ORA-[0-9][0-9][0-9][0-9][0-9]|ERROR|错误|does not exist|not exist/) {
                errline = substr($0, 1, 200)
            }
        }
        END { flush_block() }
    ' "$file"
}

# ---------------------------------------------------------------------------
# 6. 判定：原始值 → LEVEL + 建议
# ---------------------------------------------------------------------------
judge() {
    local in_tsv="$1" out_tsv="$2"
    awk -F'\t' -v OFS='\t' -v chk_list="$CHECKS" -v df_warn="$DF_WARN_PCT" -v df_crit="$DF_CRIT_PCT" '
        BEGIN {
            nk = split(chk_list, ka, " "); for (i = 1; i <= nk; i++) KNOWN[ka[i]] = 1
            # F1 里「用满就会报错」的容量型资源（其余都是缓存池，填满属设计行为）
            nc = split("SESSIONS WORK_THREADS STMT SQL_CURSOR KERNEL_CURSOR REMOTE_CURSOR " \
                       "TRANSACTION_POOL LOCK_POOL LOB_POOL ADVISORY_LOCK_ITEMS " \
                       "ADVISORY_LOCK_MAPS BUDDY_POOL PRIVATE_MEMORY_AREA PART_POOL " \
                       "BRU_BUFFER JSON_DYN_BUF OBJ_AUDIT_BUF", ca, " ")
            for (i = 1; i <= nc; i++) CAP_MEM[ca[i]] = 1
        }
        # 数值比较辅助：取不到数字时返回 -1
        function num(s) { return (s ~ /^-?[0-9]+(\.[0-9]+)?$/) ? s + 0 : -1 }
        # 从 "k1=v1;k2=v2" 明细串里取值（H3 / F1 / F4 都要跨字段联合判定）
        function kv(s, key,   n, a, i) {
            n = split(s, a, ";")
            for (i = 1; i <= n; i++) if (index(a[i], key "=") == 1) return substr(a[i], length(key) + 2)
            return ""
        }
        # G6 修复动作：按 OBJECT_TYPE 给对应 COMPILE 语句
        #   语法逐条核对开发者指南（VIEW 5.14.18 / PROCEDURE 5.15.5 / PACKAGE / TYPE 5.20.5 /
        #   TRIGGER 5.21.5 / SYNONYM / FUNCTION），不要套 Oracle 写法
        #   ⚠️ 这段文本会直接进 HTML，禁止出现 < > 等会被当标签的字符
        function fixcmd(ot, nm,   t) {
            t = toupper(ot)
            if (t == "VIEW")      return "修复：ALTER VIEW " nm " COMPILE;（改他人视图需 ALTER ANY TABLE）"
            if (t == "SYNONYM")   return "修复：ALTER SYNONYM " nm " COMPILE;"
            if (t == "PROCEDURE") return "修复：ALTER PROCEDURE " nm " COMPILE;（改他人过程需 ALTER ANY PROCEDURE）"
            if (t == "FUNCTION")  return "修复：ALTER FUNCTION " nm " COMPILE;"
            if (t == "PACKAGE" || t == "PACKAGE SPEC" || t == "PACKAGE BODY")
                                  return "修复：ALTER PACKAGE " nm " COMPILE;"
            if (t == "TRIGGER")   return "修复：ALTER TRIGGER " nm " COMPILE;"
            if (t == "TYPE" || t == "TYPE SPEC" || t == "TYPE BODY")
                                  return "修复：ALTER TYPE " nm " COMPILE;"
            return "修复：重跑该对象的创建脚本（比 COMPILE 更能暴露依赖/权限问题）"
        }
        # 分钟转人读（redo 一轮跑了多久 / 切组间隔）
        function hmin(m) {
            if (m == "" || m < 0) return "-"
            if (m < 90)    return sprintf("%d 分钟", m)
            if (m < 2880)  return sprintf("%.1f 小时", m / 60)
            return sprintf("%.1f 天", m / 1440)
        }
        # 毫秒转人读时间：主备回放延迟实测单位是 ms，31912482751 直接摆出来没人看得懂
        function hms(x) {
            if (x < 0)      return "不适用"
            if (x < 1000)   return sprintf("%d ms", x)
            if (x < 60000)  return sprintf("%.1f 秒", x / 1000)
            if (x < 3600000)return sprintf("%.1f 分钟", x / 60000)
            if (x < 86400000) return sprintf("%.1f 小时", x / 3600000)
            return sprintf("%.1f 天", x / 86400000)
        }
        # 带单位的容量串转 GB（MAX_ARCH_FILES_SIZE 实测为 "42G"）：解析不了返回 -1，宁可不判也不乱判
        function to_gb(s,   u, n) {
            gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s)
            if (s == "" || s == "-") return -1
            u = toupper(substr(s, length(s), 1))
            n = s
            if (u == "K" || u == "M" || u == "G" || u == "T") n = substr(s, 1, length(s) - 1)
            if (n !~ /^[0-9]+(\.[0-9]+)?$/) return -1
            n = n + 0
            if (u == "T") return n * 1024
            if (u == "G") return n
            if (u == "M") return n / 1024
            if (u == "K") return n / 1048576
            return -1
        }
        function emit(a, c, s, m, v, d, l, g) {
            print a, c, s, m, v, d, l, g
        }
        { rows[NR] = $0; n = NR }

        END {
            # 第一遍：抽 C1 的连接数，算使用率；顺带记每库是否有 FATAL
            for (i = 1; i <= n; i++) {
                if (length(rows[i]) == 0) continue          # 库间空行
                split(rows[i], f, "\t")
                a = f[1]; c = f[2]; s = f[3]; m = f[4]; v = f[5]; d = f[6]
                if (c == "C1" && m == "TOTAL_SESS") tot[a] = num(v)
                if (c == "C1" && m == "MAX_SESS")   mx[a]  = num(v)
                if (c == "C1" && m == "ACTIVE_SESS") act[a] = num(v)
                if (c == "D2" && m == "WAIT_S") hassec[a "|" s] = 1   # 该 SID 已有带秒数的明细
                if (c == "FATAL") fatal[a] = d
                # G3 参数行在汇总行之后才出现，必须先在首遍收集，第二遍才能算占比
                if (c == "G3" && m == "PARAM") {
                    if (s == "MAX_ARCH_FILES_SIZE") { archmax[a] = to_gb(v); archmax_s[a] = v }
                }
                if (c == "G4" && m == "CUR_PCT") hascur[a] = 1
                if (c == "G4" && m == "REDO_MB") redo_seen[a] = 1
                # G4 判「快写满又切不出去」要联合归档占比，先把归档总量收上来
                if (c == "G3" && m == "ARCH_GB") archgb[a] = num(v)
                # 归档组切换节奏：gap = 本组 NEXT_TIME - 上组 NEXT_TIME（分钟）
                if (c == "G3" && m == "SIZE_MB") {
                    n3r[a]++
                    g = num(kv(d, "gap_min"))
                    if (g > 0) {
                        ng[a]++; gsum[a] += g; garr[a, ng[a]] = g
                        if (ng[a] == 1 || g < gmin[a]) gmin[a] = g
                        if (g > gmax[a]) gmax[a] = g
                    }
                    ff = num(kv(d, "fill_min"))
                    if (ff > 0 && (ffill[a] == "" || ff < ffill[a] + 0)) {
                        ffill[a] = ff; fseq[a] = s; fsz[a] = num(v); fts[a] = kv(d, "next_ts")
                    }
                }
            }

            for (i = 1; i <= n; i++) {
                if (length(rows[i]) == 0) continue          # 库间空行
                split(rows[i], f, "\t")
                a = f[1]; c = f[2]; s = f[3]; m = f[4]; v = f[5]; d = f[6]
                # 只认本脚本的检查项（采集失败行 metric=COLLECT 例外），防止串味
                if (!(c in KNOWN) && m != "COLLECT") continue
                lvl = "INFO"; sug = ""
                k = c "." m

                # D2 兜底行与明细行会同时命中同一个 SID：有明细就丢掉兜底，避免重复告警
                if (c == "D2" && m == "WAIT" && ((a "|" s) in hassec)) continue

                # L1 逐挂载点明细只进报告「主机文件系统」一节，不占 TSV
                #   （5 库 × 20 个挂载点 = 100 行，会把分实例明细和「N 项指标」全撑变形）
                if (c == "L1" && m != "MAX_USE_PCT") continue

                # ---- 采集失败（连接/登录/该项报错）：值列统一显示「未取到数据」 ----
                if (m == "COLLECT") {
                    lvl = "UNKNOWN"; sug = "该项未取到数据：" d
                }
                # ---- 无记录（没有异常对象，属正常） ----
                else if (m == "NONE") {
                    lvl = "INFO"; sug = "本次无记录，无需处理"
                }
                # ---- A1 参数 ----
                else if (k == "A1.LONGSQL_TIMEOUT") {
                    x = num(v)
                    if (x > 3) { lvl = "WARN"; sug = "慢SQL超过该秒数才进DV_LONG_SQL，慢SQL会漏采，建议调至1~3" }
                    else lvl = "OK"
                }
                else if (k == "A1.STATS_LEVEL") {
                    if (toupper(v) != "TYPICAL") { lvl = "WARN"; sug = "BASIC 会关闭 DML 变化量统计，统计信息无法自动判断过期，建议 TYPICAL" }
                    else lvl = "OK"
                }
                else if (k == "A1.LOCK_WAIT_TIMEOUT") {
                    x = num(v)
                    if (x >= 0 && x < 10000) { lvl = "WARN"; sug = "锁等待超时偏短，易出现应用侧报错，建议 >=30000(ms)" }
                    else lvl = "OK"
                }
                # ---- B1 实例状态 ----
                else if (k == "B1.STATUS") {
                    if (toupper(v) != "OPEN") { lvl = "CRIT"; sug = "实例非 OPEN，立即排查实例进程与告警日志" } else lvl = "OK"
                }
                else if (k == "B1.OPEN_STATUS") {
                    if (toupper(v) != "READ WRITE") { lvl = "CRIT"; sug = "实例非读写态（只读/挂载），业务写入会失败" } else lvl = "OK"
                }
                else if (k == "B1.LOG_MODE") {
                    if (toupper(v) != "ARCHIVELOG") { lvl = "WARN"; sug = "非归档模式，无法做在线备份与主备同步" } else lvl = "OK"
                }
                # ---- B2 ----
                else if (k == "B2.STATUS") { lvl = "OK" }
                # ---- C1 连接使用率 ----
                else if (k == "C1.TOTAL_SESS") { lvl = "OK" }
                else if (k == "C1.ACTIVE_SESS") { lvl = "OK" }
                else if (k == "C1.MAX_SESS") { lvl = "OK" }
                # ---- D1 长 SQL ----
                else if (k == "D1.ELAPSED_S") {
                    x = num(v)
                    if (x >= 120)      { lvl = "CRIT"; sug = "已执行超 2 分钟，确认是否缺索引/统计信息过期/被锁" }
                    else if (x >= 60)  { lvl = "WARN"; sug = "已执行超 60 秒，建议抓执行计划核对估算行数" }
                    else               { lvl = "INFO"; sug = "超 30 秒但未达告警线，持续观察" }
                }
                # ---- D2 锁等待 ----
                else if (k == "D2.WAIT_S") {
                    x = num(v)
                    if (x >= 120)     { lvl = "CRIT"; sug = "阻塞超 2 分钟，先查阻塞者事务是否未提交，勿直接 kill" }
                    else if (x >= 30) { lvl = "WARN"; sug = "等待超 30 秒，确认阻塞会话的应用事务边界" }
                    else              { lvl = "INFO"; sug = "存在锁等待但时间短，观察是否持续" }
                }
                else if (k == "D2.WAIT") { lvl = "WARN"; sug = "存在锁等待（秒数不可得），按 event 与 blocker 排查" }
                # ---- F1 内存 ----
                # 只判「容量型」组件：sessions / work_threads / stmt / cursor / 各类 pool。
                # data_buf、shared_buf、sql_pool、cr_pool、log_buf、index_buffer 等是**缓存池**，
                # 按设计就会填到 100%（实测 data_buf/index_buffer/log_buf 均为 100%），
                # 拿 85% 去判它们只会每天刷一堆假告警 —— 缓存效率看 F3 缓冲命中率，不看水位。
                else if (k == "F1.USED_PERCENTAGE") {
                    x = num(v)
                    if (x < 0) {
                        lvl = "UNKNOWN"; sug = "使用率取不到数值（USED_PERCENTAGE 格式可能变了：" kv(d, "raw") "）"
                    } else if (!(toupper(s) in CAP_MEM)) {
                        continue          # 缓存型池：不判档，也不进 TSV
                    } else if (x >= 95) {
                        lvl = "CRIT"; sug = "容量型资源使用率 " sprintf("%.2f", x) "% >=95%，接近耗尽会直接报错，立即扩容或清理"
                    } else if (x >= 85) {
                        lvl = "WARN"; sug = "容量型资源使用率 " sprintf("%.2f", x) "% >=85%，关注增长趋势"
                    } else {
                        lvl = "OK"
                    }
                }
                # ---- F2 缓冲区 ----
                else if (k == "F2.DIRTY_PCT") {
                    x = num(v)
                    if (x >= 50) { lvl = "WARN"; sug = "脏页占比偏高，检查检查点频率与大事务批量写入" } else lvl = "OK"
                }
                # ---- F3 系统统计 ----
                else if (k == "F3.BUFFER_HIT_PCT") {
                    x = num(v)
                    if (x >= 0 && x < 95) { lvl = "WARN"; sug = "累计缓冲命中率 <95%，检查 buffer 大小与全表扫描" } else lvl = "OK"
                }
                # ---- F4 库缓存 ----
                else if (k == "F4.HIT_PCT") {
                    x = num(v)
                    g = num(kv(d, "gets"))
                    if (x < 0) {
                        lvl = "UNKNOWN"; sug = "命中率取不到数值"
                    } else if (g >= 0 && g < 1000) {
                        # GETS 只有个位数时命中率没有统计意义（实测 smc 有一行 gets=1、hits=0 → 0%）
                        lvl = "INFO"; sug = "样本过小（gets=" g "），命中率不具统计意义，不参与判定"
                    } else if (x < 90) {
                        lvl = "WARN"; sug = "软解析命中率 " sprintf("%.2f", x) "% (<90%)，SQL 可能未用绑定变量或共享池偏小"
                    } else {
                        lvl = "OK"
                    }
                }
                # ---- F5 等待事件 ----
                else if (k == "F5.WAITED_S") { lvl = "INFO" }
                # ---- H3 主备（一行一 THREAD#，状态与延迟联合判定） ----
                else if (k == "H3.HA_STATE") {
                    st      = toupper(v)
                    lag     = num(kv(d, "replay_ms"))
                    peerlsn = num(kv(d, "peer_lsn"))
                    spoint  = kv(d, "send_point")
                    stopped = (toupper(kv(d, "has_stopped")) == "TRUE")
                    dead    = (st == "DISCONNECTED" || st == "NOT RUNNING")
                    # 状态说「正常」但 LSN 停摆 / 发送点归零 → 仍是断连（plt 踩过）
                    ghost   = (!dead && (peerlsn <= 0 || spoint ~ /^0-0\/0/))

                    if (stopped) {
                        lvl = "CRIT"; m = "HA_STATE"; v = st
                        sug = "回放线程已停止（REPLAY_HAS_STOPPED=TRUE），备机数据不再追平，立即检查备机进程与日志"
                    } else if (dead) {
                        lvl = "CRIT"; m = "HA_STATE"; v = st
                        if (st == "DISCONNECTED")
                            sug = "备机连接已断开（PEER_LSN=0），确认备机实例与网络；断开期间主库 redo 不会被应用"
                        else
                            sug = "备机进程未运行（NOT RUNNING），核对备机实例状态与 ha 配置"
                    } else if (ghost) {
                        lvl = "CRIT"; m = "HA_STATE"; v = st
                        sug = "状态显示 " st " 但 PEER_LSN=0 / 发送点归零，实际未在同步，按断连处理"
                    } else if (st != "CONNECTED" && st != "SHIFTING") {
                        # 未识别的新状态值：不默认判严重，留一条警告让人复核
                        lvl = "WARN"; m = "HA_STATE"; v = st
                        sug = "未识别的备机状态值（本次实测合法值为 CONNECTED/SHIFTING/DISCONNECTED/NOT RUNNING），请核对视图定义"
                    } else if (lag >= 300000) {
                        lvl = "CRIT"; m = "REPLAY_LAG"; v = lag
                        sug = "回放延迟 " hms(lag) "（>=5 分钟），备机追不上主库，核对网络带宽与备机负载"
                    } else if (lag >= 60000) {
                        lvl = "WARN"; m = "REPLAY_LAG"; v = lag
                        sug = "回放延迟 " hms(lag) "（>=1 分钟），持续观察是否扩大"
                    } else {
                        lvl = "OK"; m = "REPLAY_LAG"; v = (lag >= 0 ? lag : 0)
                        sug = ""
                    }
                }
                # ---- G3 归档日志 ----
                else if (k == "G3.ARCH_GB") {
                    lvl = "OK"
                    x = num(v)
                    if (x >= 0 && (a in archmax) && archmax[a] > 0) {
                        pct = x * 100 / archmax[a]
                        # 阈值不能贴着清理线：本库设计就是 70%~85% 自动清理，贴着 85 会天天告警
                        pl = "OK"; ps = "归档容量在设计区间内"
                        if (pct >= 96)      { pl = "CRIT"; ps = "归档占比 >=96%，归档盘将满 → redo 无法切换、实例会挂起，立即清理或调大 MAX_ARCH_FILES_SIZE" }
                        else if (pct >= 92) { pl = "WARN"; ps = "归档占比 >=92%，已超出自动清理线，确认清理是否跟不上归档产生速度" }
                        else if (pct >= 85) { pl = "INFO"; ps = "归档占比在自动清理区间（引擎按 ARCH_CLEAN_LOWER/UPPER_LIMIT 自行回收），属正常" }
                        pend_metric = "ARCH_USED_PCT"
                        pend_val    = sprintf("%.1f", pct)
                        pend_det    = "arch_gb=" v ";max_arch=" archmax_s[a]
                        pend_lvl    = pl
                        pend_sug    = ps
                    }
                }
                else if (k == "G3.LAST_AGE_MIN") {
                    x = num(v)
                    # 低频库（本库约 1.5 个归档/天）隔几天才归档一次很正常，这里只抓「归档彻底停了」
                    if (x >= 129600)     { lvl = "CRIT"; sug = "超过 90 天没有新归档，归档进程或 ARCHIVE_DEST_1 目标基本可判定失效" }
                    else if (x >= 43200) { lvl = "WARN"; sug = "超过 30 天没有新归档，核对归档进程与归档目标是否可用" }
                    else                 { lvl = "OK" }
                }
                else if (k == "G3.PARAM")   { lvl = "INFO" }
                else if (k == "G3.SIZE_MB") { lvl = "INFO" }
                # ---- G4 redo 日志 ----
                else if (k == "G4.REDO_MB") { lvl = "OK" }
                else if (k == "G4.CUR_PCT") {
                    x = num(v)
                    if (x >= 95) { lvl = "INFO"; sug = "当前 redo 即将写满切换（正常循环）；若长期停在此值不动，查归档是否被阻塞" }
                    else         { lvl = "OK" }
                }
                else if (k == "G4.CUR_WINDOW") {
                    # 起止时间来自归档串接（DV_LOG_FILES 无时间列）：速率与 ETA 只作趋势参考，不报警
                    age  = num(kv(d, "age_min"))
                    wr   = num(kv(d, "written_mb"))
                    sz   = num(kv(d, "size_mb"))
                    rem  = num(kv(d, "remain_mb"))
                    rate = num(kv(d, "rate_mb_h"))
                    rem_pct = (sz > 0 && rem >= 0) ? rem * 100 / sz : -1
                    ap = ((a in archmax) && archmax[a] > 0 && (a in archgb) && archgb[a] >= 0) \
                         ? archgb[a] * 100 / archmax[a] : -1
                    if (age <= 0 || wr <= 0) {
                        lvl = "INFO"; m = "CUR_WINDOW"; v = "-"
                        sug = "取不到本轮起点（归档里没有 NEXT_TIME），起止时间/速率不可推算"
                    } else {
                        lvl = "INFO"; m = "CUR_WINDOW"; v = sprintf("%.1f", rate)
                        sug = "本轮 " kv(d, "start_ts") " 起已跑 " hmin(age) "，已写 " wr " / " sz \
                              " MB（" sprintf("%.1f", wr * 100 / sz) "%），" sprintf("%.1f", rate) \
                              " MB/h；剩余 " rem " MB，预计 " kv(d, "eta_ts") " 前后写满切组（正常循环）"
                        # 唯一算真故障的组合：马上写满，而归档又清不出去
                        if (rem_pct >= 0 && rem_pct < 5 && ap >= 92) {
                            lvl = "WARN"
                            sug = "redo 仅剩 " sprintf("%.1f", rem_pct) "%（" rem " MB），而归档占比已达 " \
                                  sprintf("%.1f", ap) "%（>=92%），归档清理跟不上 → 切组会被卡住、实例将挂起；" \
                                  "立即清理归档或调大 MAX_ARCH_FILES_SIZE"
                        }
                    }
                }
                else if (k == "G4.USED_PCT") {
                    # 单个文件的填充比例只在 CURRENT 组有意义：INACTIVE 组重用后只剩 512 字节日志头
                    lvl = "OK"
                    if (index(d, "status=CURRENT") == 1) { lvl = "INFO"; sug = "当前写入组（循环使用，高占比属正常）" }
                }
                # ---- G6 失效对象与索引 ----
                # 三态一次采回，判定端拆成三个指标：本行出 INVALID_CNT，
                # UNKNOWN_CNT / USABLE_CNT 在下方 emit 之后补发（见 g6_pend）
                else if (k == "G6.OBJ_STAT") {
                    inv = num(kv(d, "invalid")); unk = num(kv(d, "unknown")); use = num(kv(d, "usable"))
                    if (inv < 0) inv = 0
                    if (unk < 0) unk = 0
                    if (use < 0) use = 0
                    g6_inv = inv; g6_unk = unk; g6_use = use; g6_tot = num(v); g6_pend = 1
                    m = "OBJ_INVALID_CNT"; v = inv
                    if (inv > 0) {
                        lvl = "CRIT"
                        sug = "存在 " inv " 个 INVALID 对象（告警 Invalid objects exist in the database 即指此处）。逐条修复命令见下方明细的建议列；改完重跑本项确认归零"
                    } else {
                        lvl = "OK"
                        sug = "无 INVALID 对象"
                    }
                }
                else if (k == "G6.BAD_INDEX_CNT") {
                    bx = num(v); dup = num(kv(d, "dup"))
                    if (bx > 0) {
                        lvl = "WARN"
                        sug = "有 " bx " 个索引失效（STATUS 非 VALID/USABLE），优化器不会使用，相关查询会退化为全表扫；逐条重建命令见下方明细的建议列"
                    } else if (dup > 0) {
                        # 重复索引只是「可清理」，不是故障：出 INFO 不告警，避免天天黄把真失效淹掉
                        lvl = "INFO"
                        sug = "无失效索引；另有 " dup " 个重复索引（IS_DUPLICATE=Y），属可清理项，不影响可用性"
                    } else {
                        lvl = "OK"; sug = "索引全部可用，无重复索引"
                    }
                }
                else if (k == "G6.BAD_OBJECT") {
                    # v = OBJECT_TYPE, s = OWNER.OBJECT_NAME
                    stt = toupper(kv(d, "status"))
                    if (stt == "INVALID") {
                        lvl = "CRIT"; sug = "对象失效（INVALID）。" fixcmd(v, s)
                    } else {
                        lvl = "WARN"; sug = "编译状态未知（UNKNOWN）；文档把 unknown 与 invalid 并列待重编译。" fixcmd(v, s)
                    }
                }
                else if (k == "G6.BAD_INDEX") {
                    if (toupper(v) == "VALID" || toupper(v) == "USABLE") {
                        # 重复索引：不告警（与汇总行口径一致），仅留明细待查
                        lvl = "INFO"
                        sug = "重复索引（IS_DUPLICATE=Y）而非失效，可评估下线：DROP INDEX " s ";"
                    } else {
                        lvl = "WARN"
                        sug = "索引失效（" v "），优化器不会使用。重建：ALTER INDEX " s " REBUILD ONLINE;"
                    }
                }
                # ---- L1 主机文件系统（逐挂载点明细只进报告专节，这里只判本机最紧的那一个） ----
                else if (k == "L1.MAX_USE_PCT") {
                    x = num(v)
                    if (x < 0)                 { lvl = "UNKNOWN"; sug = "df 未取到数据：" d }
                    else if (x >= df_crit)     { lvl = "CRIT"; sug = "磁盘使用率 >= " df_crit "%，立即清理或扩容；写满会导致实例 hang、redo 无法切换、归档写不进去" }
                    else if (x >= df_warn)     { lvl = "WARN"; sug = "磁盘使用率 >= " df_warn "%，提前扩容或清理该挂载点" }
                    else                       { lvl = "OK" }
                }
                # 采集失败行：指标名与数值换成可读文本
                if (m == "COLLECT") { m = "采集"; v = "未取到数据" }

                # C1 使用率：本地合成一行插在原行之后
                emit(a, c, s, m, v, d, lvl, sug)
                # G6 三态：INVALID_CNT 已随主行输出，这里补发 UNKNOWN_CNT / USABLE_CNT
                if (g6_pend) {
                    if (g6_unk > 0) {
                        emit(a, "G6", "GLOBAL", "OBJ_UNKNOWN_CNT", g6_unk, "invalid=" g6_inv ";usable=" g6_use ";total=" g6_tot, "WARN", "存在 " g6_unk " 个 UNKNOWN 对象；文档把 unknown 与 invalid 并列待重编译，需一并消化，否则相关告警不会消失")
                    } else {
                        emit(a, "G6", "GLOBAL", "OBJ_UNKNOWN_CNT", g6_unk, "invalid=" g6_inv ";usable=" g6_use ";total=" g6_tot, "OK", "无 UNKNOWN 对象")
                    }
                    emit(a, "G6", "GLOBAL", "OBJ_USABLE_CNT", g6_use, "invalid=" g6_inv ";unknown=" g6_unk ";total=" g6_tot, "OK", "可正常使用的对象数")
                    g6_pend = 0
                }
                # G3 归档占比：要等 MAX_ARCH_FILES_SIZE 解析完才能算，放在本行之后输出，读起来才是「先容量后占比」
                if (pend_metric != "") {
                    emit(a, "G3", "GLOBAL", pend_metric, pend_val, pend_det, pend_lvl, pend_sug)
                    pend_metric = ""
                }
                if (k == "C1.MAX_SESS") {
                    if (a in mx && mx[a] > 0 && (a in tot) && tot[a] >= 0) {
                        pct = tot[a] * 100 / mx[a]
                        pl = "OK"; ps = "连接数充足"
                        if (pct >= 90)      { pl = "CRIT"; ps = "连接使用率 >=90%，连接池即将耗尽，核对应用连接泄漏" }
                        else if (pct >= 80) { pl = "WARN"; ps = "连接使用率 >=80%，提前评估扩容 SESSIONS" }
                        emit(a, "C1", "GLOBAL", "USED_PCT", sprintf("%.1f", pct), \
                             "total=" tot[a] ";active=" (a in act ? act[a] : "-") ";max=" mx[a], pl, ps)
                    }
                }
            }
            # 采到了 redo 文件却没有 CURRENT 组 = 异常（正常应恰有一个正在写入的组）
            for (aa in redo_seen) {
                if (!(aa in hascur))
                    emit(aa, "G4", "GLOBAL", "NO_CURRENT", "无", "有 redo 文件但无 CURRENT 组", "WARN", \
                         "没有正在写入的 redo 组，核对实例状态与 redo 组成员")
            }
            # 归档组切换节奏（近 n 组）：单看一个使用率看不出「redo 正在被疯狂刷」
            for (aa in n3r) {
                m = ng[aa]
                if (m < 1) continue
                ag = gsum[aa] / m
                # 排序后取中位，再按 10 分钟分桶取众数当「常规节奏」
                # 实测 12 组里 7 组是 1440 分钟、5 组集中在 11-14~11-17 加速，
                # 中位数被拉到 12 小时，看不出「常态每天一组」，所以常规节奏必须看众数
                for (i = 1; i <= m; i++) srt[i] = garr[aa, i]
                for (i = 2; i <= m; i++) {
                    v0 = srt[i]; j = i - 1
                    while (j >= 1 && srt[j] > v0) { srt[j + 1] = srt[j]; j-- }
                    srt[j + 1] = v0
                }
                med = (m % 2) ? srt[int((m + 1) / 2)] : (srt[m / 2] + srt[m / 2 + 1]) / 2
                split("", bc)
                for (i = 1; i <= m; i++) { b = int((srt[i] + 5) / 10) * 10; bc[b]++ }
                bestc = 0; bestb = 0
                for (b in bc) if (bc[b] > bestc || (bc[b] == bestc && b + 0 > bestb)) { bestc = bc[b]; bestb = b + 0 }
                mode = bestb
                shortn = 0
                for (i = 1; i <= m; i++) if (mode > 0 && srt[i] < mode / 2) shortn++

                lv = (mode > 0 && mode < 30) ? "WARN" : "INFO"
                sg = "常规每 " hmin(mode) "切一组（近 " (m + 1) " 组，中位 " hmin(med) "）"
                if (shortn > 0) sg = sg "；其中 " shortn " 组明显加快"
                if (ffill[aa] != "" && (ffill[aa] + 0 < 5 || (mode > 0 && ffill[aa] + 0 < mode / 2))) {
                    sg = sg "，最快一组仅 " ffill[aa] " 分钟就写满（序列 " fseq[aa] \
                         (fts[aa] != "" && fts[aa] != "-" ? "，" fts[aa] : "") "）"
                    if (fsz[aa] > 0) sg = sg "，瞬时约 " sprintf("%.0f", fsz[aa] / (ffill[aa] * 60)) " MB/s"
                }
                if (mode > 0 && mode < 30)
                    sg = sg "。redo 被持续性刷爆，立即核对大事务/批量导入，并评估加大 redo 组或加组"
                else if (mode > 0 && mode < 120)
                    sg = sg "。比常态偏快，核对批量作业是否集中在同一时段"
                emit(aa, "G4", "GLOBAL", "SWITCH_RHYTHM", sprintf("%d", m + 1), \
                     "mode_gap_min=" sprintf("%.1f", mode) ";med_gap_min=" sprintf("%.1f", med) \
                     ";avg_gap_min=" sprintf("%.1f", ag) ";min_gap_min=" sprintf("%.0f", gmin[aa]) \
                     ";max_gap_min=" sprintf("%.0f", gmax[aa]) ";short_n=" shortn \
                     ";fast_fill_min=" ffill[aa] ";fast_fill_ts=" fts[aa] \
                     ";fast_fill_seq=" fseq[aa] \
                     ";fast_fill_mbs=" ((ffill[aa] != "" && ffill[aa] + 0 > 0 && fsz[aa] > 0) \
                                        ? sprintf("%.0f", fsz[aa] / (ffill[aa] * 60)) : "-") \
                     ";n_gap=" m, lv, sg)
            }
        }
    ' "$in_tsv" > "$out_tsv"
}

# ---------------------------------------------------------------------------
# 7. 主流程
# ---------------------------------------------------------------------------
hr
info "GaussDB 巡检开始"
info "  实例    : ${#ALIAS_ARR[@]} 个（$(IFS=,; echo "${ALIAS_ARR[*]}")）"
info "  检查项  : ${CHK_CNT} 个（$( [ "$DEEP" = "1" ] && echo "轻量 + deep" || echo "仅轻量" )）"
info "  连接方式: ssh ${SSH_USER} + zsql SYSDBA"
info "  产物目录: ${STATUS_DIR}"
[ "$DRY_RUN" = "1" ] && warn "DRY-RUN：只打印命令，不连库"
hr

ALL_TSV="${STATUS_DIR}/db_status_all.tsv"
: > "$ALL_TSV"
FATAL_TSV="${WORK}/fatal.tsv"
: > "$FATAL_TSV"
DB_FAIL=0
IDX=0

for i in "${!ALIAS_ARR[@]}"; do
    A="${ALIAS_ARR[$i]}"; IP="${IP_ARR[$i]}"
    IDX=$((IDX + 1))
    RAW="${WORK}/${A}.raw"
    INFO_TSV="${WORK}/${A}.info.tsv"
    : > "$INFO_TSV"

    T0=$(date +%s)
    info ">>> [${A}] ${IP} 开始采集（${CHK_CNT} 项）"

    if [ "$DRY_RUN" = "1" ]; then
        info "    DRY-RUN: ssh ${SSH_USER}@${IP} \"RDIR=/tmp/gscheck_${A} ZSQL=${ZSQL_BIN} CONN='/ as SYSDBA' bash -s\" < runner.sh"
        DB_FAIL=$((DB_FAIL + 1))
        printf 'FATAL|%s|DRY-RUN|未实际采集\n' "$A" >> "$FATAL_TSV"
        for c in $CHECKS; do printf '%s\t%s\t-\tCOLLECT\tSKIP\tDRY-RUN\n' "$A" "$c" >> "$INFO_TSV"; done
        continue
    fi

    if run_one_db "$A" "$IP" > "$RAW" 2>&1; then
        RC_DB=0
    else
        RC_DB=$?
    fi
    T1=$(date +%s); COST=$((T1 - T0))

    # FATAL 行单列出来（ssh/zsql/登录/上传失败）
    grep -E '^FATAL\|' "$RAW" 2>/dev/null | while IFS='|' read -r _ fa fk fd; do
        printf '%s\t%s\t%s\n' "$fa" "$fk" "$fd" >> "$FATAL_TSV"
    done

    parse_stream "$A" "$RAW" "$INFO_TSV"

    # 主机文件系统明细（L1 的逐挂载点行）：报告「主机文件系统」一节专用，不进 TSV
    HF="${STATUS_DIR}/host_fs_${A}.tsv"
    if ! grep -E '^L1\|.*\|USE_PCT\|' "$RAW" 2>/dev/null | sed 's/^L1|//' > "$HF"; then
        : > "$HF"
    fi

    ROWS=$(awk 'END {print NR + 0}' "$INFO_TSV" 2>/dev/null)
    if [ "${ROWS:-0}" -eq 0 ]; then
        DB_FAIL=$((DB_FAIL + 1))
        cp -f "$RAW" "${RAW_DIR}/${A}_run.txt" 2>/dev/null || true
        err "    [${A}] 采集失败：无任何返回行（rc=${RC_DB}，原始输出 ${RAW_DIR}/${A}_run.txt）"
    else
        ok "    [${A}] 采集完成：${ROWS} 条指标，耗时 ${COST}s"
    fi
    cat "$INFO_TSV" >> "$ALL_TSV"
    echo "" >> "$ALL_TSV"
done

hr

# 判定 + 单库明细
FINAL_TSV="${WORK}/final.tsv"
: > "$FINAL_TSV"

# 把 FATAL 记录并进全集，让「采集失败」也能在报告里体现
if [ -s "$FATAL_TSV" ]; then
    while IFS=$'\t' read -r fa fk fd; do
        printf '%s\t%s\t-\tCOLLECT\t-\t%s\n' "$fa" "$fk" "$fd" >> "$ALL_TSV"
    done < "$FATAL_TSV"
fi

judge "$ALL_TSV" "$FINAL_TSV"

# 拆成单库文件 + 汇总
for A in "${ALIAS_ARR[@]}"; do
    awk -F'\t' -v a="$A" '$1 == a' "$FINAL_TSV" > "${STATUS_DIR}/db_status_${A}.tsv"
done
cp -f "$FINAL_TSV" "${STATUS_DIR}/db_status_all.tsv" 2>/dev/null || true

CNT_TOTAL=$(wc -l < "$FINAL_TSV" 2>/dev/null | tr -d ' ')
CNT_CRIT=$(awk  -F'\t' '$7 == "CRIT"'    "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
CNT_WARN=$(awk  -F'\t' '$7 == "WARN"'    "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
CNT_UNK=$(awk   -F'\t' '$7 == "UNKNOWN"' "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
CNT_OK=$(awk    -F'\t' '$7 == "OK"'      "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')

# 有 CRIT/WARN/采集失败 的实例数
INST_BAD=$(awk -F'\t' '($7 == "CRIT" || $7 == "WARN" || $7 == "UNKNOWN") {bad[$1] = 1} END {print length(bad) + 0}' "$FINAL_TSV")

# 某个实例「所有检查项都 UNKNOWN」= 这个库实际没采到（连接/登录/权限被逐项吞掉），也算采集失败
DB_DEAD=0
for A in "${ALIAS_ARR[@]}"; do
    UNK_A=$(awk -F'\t' -v a="$A" '$1 == a && $7 == "UNKNOWN"' "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
    [ "${UNK_A:-0}" -ge "$CHK_CNT" ] && { DB_DEAD=$((DB_DEAD + 1)); err "    [${A}] ${UNK_A} 项全部未采到数据，按采集失败处理"; }
done

STATUS_RC=0
[ "${CNT_WARN:-0}" -gt 0 ] && STATUS_RC=1
[ "${CNT_CRIT:-0}" -gt 0 ] && STATUS_RC=2
[ "$((DB_FAIL + DB_DEAD))" -gt 0 ] && STATUS_RC=3
# 判完一行都不剩（检查项对不上 / 全部被过滤）也算采集失败，避免报「全部正常 0 项」
if [ "${CNT_TOTAL:-0}" -eq 0 ] && [ "$DRY_RUN" = "0" ]; then
    err "    最终没有任何指标行，按采集失败处理"
    STATUS_RC=3
fi

# ---------------------------------------------------------------------------
# 8. 输出：summary.txt / 邮件片段 / 人读报告
# ---------------------------------------------------------------------------
cat > "${STATUS_DIR}/summary.txt" <<EOF
DDATE=${DDATE}
DEEP=${DEEP}
INSTANCES=${#ALIAS_ARR[@]}
INSTANCES_BAD=${INST_BAD}
INSTANCES_FAIL=$((DB_FAIL + DB_DEAD))
CHECKS=${CHK_CNT}
ROWS=${CNT_TOTAL:-0}
OK=${CNT_OK:-0}
WARN=${CNT_WARN:-0}
CRIT=${CNT_CRIT:-0}
UNKNOWN=${CNT_UNK:-0}
STATUS_RC=${STATUS_RC}
EOF

# --- 邮件片段：只列告警；无告警时一行绿字 ---
EMAIL_FRAG="${STATUS_DIR}/db_status_email.html"
{
    printf '<div style="margin-top:14px;padding-top:12px;border-top:1px solid #eceef1;">\n'
    printf '<div style="font-size:13px;font-weight:bold;color:#12395c;margin-bottom:8px;">数据库巡检摘要</div>\n'
    if [ "${CNT_CRIT:-0}" -eq 0 ] && [ "${CNT_WARN:-0}" -eq 0 ] && [ "${CNT_UNK:-0}" -eq 0 ]; then
        printf '<div style="background:#eef8f1;color:#1a7f37;padding:9px 12px;border-radius:4px;">'
        printf '全部 %s 个实例巡检正常（%s 类检查 / %s 项指标，无告警）' "${#ALIAS_ARR[@]}" "${CHK_CNT}" "${CNT_TOTAL:-0}"
        printf '</div>\n'
    else
        printf '<div style="background:#fdf6ec;color:#8a5a00;padding:9px 12px;border-radius:4px;margin-bottom:8px;">'
        printf '%s 个实例中 %s 个存在告警：严重 %s 项 / 警告 %s 项 / 采集失败 %s 项' \
            "${#ALIAS_ARR[@]}" "${INST_BAD}" "${CNT_CRIT:-0}" "${CNT_WARN:-0}" "${CNT_UNK:-0}"
        printf '</div>\n'
        printf '<table role="presentation" width="100%%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;table-layout:fixed;">\n'
        printf '<tr style="background:#f0f3f7;">'
        printf '<th align="left" style="width:8%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">实例</th>'
        printf '<th align="left" style="width:10%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">检查项</th>'
        printf '<th align="left" style="width:20%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">对象</th>'
        printf '<th align="left" style="width:18%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;white-space:nowrap;">实测值</th>'
        printf '<th align="center" style="width:8%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">结论</th>'
        printf '<th align="left" style="width:36%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">建议</th>'
        printf '</tr>\n'
        awk -F'\t' -v chk_list="$CHECKS" '
            function mlab(m) {
                if (m == "ELAPSED_S") return "执行时长"
                if (m == "WAIT_S") return "等待"
                if (m == "USED_PCT" || m == "USED_PERCENTAGE") return "使用率"
                if (m == "DIRTY_PCT") return "脏页占比"
                if (m == "HIT_PCT" || m == "BUFFER_HIT_PCT") return "命中率"
                if (m == "WAITED_S") return "累计等待"
                if (m == "REPLAY_LAG") return "回放延迟"
                if (m == "HA_STATE") return "主备状态"
                if (m == "ARCH_USED_PCT") return "归档占比"
                if (m == "LAST_AGE_MIN") return "距上次归档"
                if (m == "REDO_MB") return "redo容量"
                if (m == "ARCH_GB") return "归档容量"
                if (m == "SIZE_MB") return "大小"
                if (m == "CUR_PCT") return "当前redo使用率"
                if (m == "MAX_USE_PCT") return "磁盘使用率"
                if (m == "PARAM") return "配置值"
                if (m == "NO_CURRENT") return "redo写入组"
                if (m == "CUR_WINDOW") return "redo写入速率"
                if (m == "SWITCH_RHYTHM") return "切组间隔"
                if (m == "OBJ_INVALID_CNT") return "失效对象数"
                if (m == "OBJ_UNKNOWN_CNT") return "未知状态对象"
                if (m == "OBJ_USABLE_CNT") return "可用对象数"
                if (m == "BAD_INDEX_CNT") return "失效索引数"
                if (m == "BAD_OBJECT") return "对象类型"
                if (m == "BAD_INDEX") return "索引状态"
                return m
            }
            function munit(m) {
                if (m == "ELAPSED_S" || m == "WAIT_S" || m == "WAITED_S") return "s"
                if (m == "USED_PCT" || m == "USED_PERCENTAGE" || m == "DIRTY_PCT" || m == "HIT_PCT" || m == "BUFFER_HIT_PCT" || m == "ARCH_USED_PCT" || m == "CUR_PCT" || m == "MAX_USE_PCT") return "%"
                if (m == "HA_STATE") return ""
                if (m == "LAST_AGE_MIN") return "min"
                if (m == "REDO_MB" || m == "SIZE_MB") return "MB"
                if (m == "CUR_WINDOW") return "MB/h"
                if (m == "SWITCH_RHYTHM") return "min"
                if (m == "ARCH_GB") return "GB"
                if (m == "OBJ_INVALID_CNT" || m == "OBJ_UNKNOWN_CNT" || m == "OBJ_USABLE_CNT" || m == "BAD_INDEX_CNT") return "个"
                if (m == "BAD_OBJECT" || m == "BAD_INDEX") return ""
                return ""
            }
            function hms(x) {
                if (x < 0)       return "不适用"
                if (x < 1000)    return sprintf("%d ms", x)
                if (x < 60000)   return sprintf("%.1f 秒", x / 1000)
                if (x < 3600000) return sprintf("%.1f 分钟", x / 60000)
                if (x < 86400000) return sprintf("%.1f 小时", x / 3600000)
                return sprintf("%.1f 天", x / 86400000)
            }
            function mv(m, v) {
                if (m == "采集") return "未取到数据"
                if (m == "REPLAY_LAG") return "回放延迟 " hms(v)
                lab = mlab(m); un = munit(m)
                return (lab == "" ? v un : lab " " v un)
            }
            BEGIN {
                n = split(chk_list, arr, " ")
                for (i = 1; i <= n; i++) name[arr[i]] = ""
            }
            $7 == "CRIT" || $7 == "WARN" || $7 == "UNKNOWN" {
                if ($7 == "CRIT")      { col = "#c62828"; txt = "严重"; bg = "#fdf6f6" }
                else if ($7 == "WARN") { col = "#b26a00"; txt = "警告"; bg = "#fffdf7" }
                else                   { col = "#8a8a8a"; txt = "未采集"; bg = "#fbfbfb" }
                obj = $3; if (obj == "-") obj = $2
                printf "<tr style=\"background:%s\"><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;font-weight:bold;color:#222\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#444\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#444\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#222;white-space:nowrap\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;text-align:center;color:%s;font-weight:bold\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#555\">%s</td></tr>\n", bg, $1, $2, obj, mv($4, $5), col, txt, $8
            }
        ' "$FINAL_TSV"
        printf '</table>\n'
        printf '<div style="font-size:11.5px;color:#888;margin-top:6px;">完整明细见同目录 <code>db_status_%s.html</code>，机读明细见 <code>db_status_all.tsv</code>。</div>\n' "$DDATE"
    fi
    printf '</div>\n'
} > "$EMAIL_FRAG"

# --- 人读报告 ---
HTML="${STATUS_DIR}/db_status_${DDATE}.html"
CHK_DESC="$(for c in $CHECKS; do printf '%s %s、' "$c" "$(chk_name "$c")"; done | sed 's/、$//')"

{
cat <<EOF
<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="UTF-8">
<title>GaussDB 巡检报告 ${DDATE}</title></head>
<body style="margin:0;padding:0;background:#f4f5f7;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f5f7;padding:24px 0;">
<tr><td align="center">
<table role="presentation" width="960" cellpadding="0" cellspacing="0" style="background:#ffffff;border:1px solid #e3e5e8;border-radius:6px;font-family:'Microsoft YaHei',Arial,sans-serif;font-size:13px;color:#333;">
  <tr><td style="background:#12395c;padding:18px 24px;border-radius:6px 6px 0 0;">
    <div style="color:#ffffff;font-size:18px;font-weight:bold;">A7 ZAIN CRM &nbsp;|&nbsp; GaussDB 巡检报告</div>
    <div style="color:#bcd0e4;font-size:12px;margin-top:6px;">实例状态 · 连接 · 锁与长SQL · 资源 · redo/归档 · 主机磁盘 · 表空间 · 主备 &nbsp;·&nbsp; ${DDATE}</div>
  </td></tr>
EOF

# 顶部结论条
if [ "$STATUS_RC" = "0" ]; then
    BAN_BG="#eef8f1"; BAN_TX="#1a7f37"
    BAN="全部 ${#ALIAS_ARR[@]} 个实例巡检正常（${CHK_CNT} 类检查 / ${CNT_TOTAL:-0} 项指标，无告警）"
else
    BAN_BG="#fdf6ec"; BAN_TX="#8a5a00"
    BAN="严重 ${CNT_CRIT:-0} 项 / 警告 ${CNT_WARN:-0} 项 / 未采集 ${CNT_UNK:-0} 项（涉及 ${INST_BAD} 个实例）"
fi
cat <<EOF
  <tr><td style="padding:18px 24px 6px 24px;">
    <div style="background:${BAN_BG};color:${BAN_TX};padding:10px 14px;border-radius:4px;font-weight:bold;">${BAN}</div>
  </td></tr>
  <tr><td style="padding:10px 24px 0 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="font-size:12px;color:#555;">
      <tr>
        <td style="padding:3px 0;">巡检时间：<b style="color:#222">$(date '+%Y-%m-%d %H:%M:%S')</b></td>
        <td style="padding:3px 0;">检查项：<b style="color:#222">${CHK_DESC}</b></td>
      </tr>
      <tr>
        <td style="padding:3px 0;">采集方式：<b style="color:#222">ssh ${SSH_USER} + zsql SYSDBA（逐库逐项，单项失败不影响其他项）</b></td>
        <td style="padding:3px 0;">告警阈值：<b style="color:#222">内存（容量型资源）85% 警告、95% 严重；锁/长SQL 60s 警告、120s 严重；归档占比 92% 警告、96% 严重（≤85% 为引擎自动清理区间）；主机磁盘 80% 警告、90% 严重；主备断连/回放停 直接严重，回放延迟 1 分钟警告、5 分钟严重</b></td>
      </tr>
    </table>
  </td></tr>
EOF

# 告警汇总
cat <<'EOF'
  <tr><td style="padding:16px 24px 0 24px;">
    <div style="font-size:14px;font-weight:bold;color:#12395c;border-left:3px solid #12395c;padding-left:8px;margin-bottom:8px;">一、告警汇总</div>
EOF
if [ "$((CNT_CRIT + CNT_WARN + CNT_UNK))" -eq 0 ]; then
    echo '    <div style="padding:10px 12px;background:#eef8f1;color:#1a7f37;border-radius:4px;">无告警项。</div>'
else
    echo '    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;">'
    echo '      <tr style="background:#f0f3f7;">'
    echo '        <th align="left" style="padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">实例</th>'
    echo '        <th align="left" style="padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">检查项</th>'
    echo '        <th align="left" style="padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">对象</th>'
    echo '        <th align="left" style="padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">指标</th>'
    echo '        <th align="left" style="padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">实测值</th>'
    echo '        <th align="center" style="padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">结论</th>'
    echo '        <th align="left" style="padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">建议动作</th>'
    echo '      </tr>'
    awk -F'\t' '
        function mlab(m) {
            if (m == "ELAPSED_S") return "执行时长"
            if (m == "WAIT_S") return "等待"
            if (m == "USED_PCT" || m == "USED_PERCENTAGE") return "使用率"
            if (m == "DIRTY_PCT") return "脏页占比"
            if (m == "HIT_PCT" || m == "BUFFER_HIT_PCT") return "命中率"
            if (m == "WAITED_S") return "累计等待"
            if (m == "REPLAY_LAG") return "回放延迟"
            if (m == "HA_STATE") return "主备状态"
            if (m == "ARCH_USED_PCT") return "归档占比"
            if (m == "LAST_AGE_MIN") return "距上次归档"
            if (m == "REDO_MB") return "redo容量"
            if (m == "ARCH_GB") return "归档容量"
            if (m == "SIZE_MB") return "大小"
            if (m == "CUR_PCT") return "当前redo使用率"
            if (m == "MAX_USE_PCT") return "磁盘使用率"
            if (m == "PARAM") return "配置值"
            if (m == "NO_CURRENT") return "redo写入组"
            if (m == "CUR_WINDOW") return "redo写入速率"
            if (m == "SWITCH_RHYTHM") return "切组间隔"
            if (m == "OBJ_INVALID_CNT") return "失效对象数"
            if (m == "OBJ_UNKNOWN_CNT") return "未知状态对象"
            if (m == "OBJ_USABLE_CNT") return "可用对象数"
            if (m == "BAD_INDEX_CNT") return "失效索引数"
            if (m == "BAD_OBJECT") return "对象类型"
            if (m == "BAD_INDEX") return "索引状态"
            return m
        }
        function munit(m) {
            if (m == "ELAPSED_S" || m == "WAIT_S" || m == "WAITED_S") return "s"
            if (m == "USED_PCT" || m == "USED_PERCENTAGE" || m == "DIRTY_PCT" || m == "HIT_PCT" || m == "BUFFER_HIT_PCT" || m == "ARCH_USED_PCT" || m == "CUR_PCT" || m == "MAX_USE_PCT") return "%"
            if (m == "HA_STATE") return ""
            if (m == "LAST_AGE_MIN") return "min"
            if (m == "REDO_MB" || m == "SIZE_MB") return "MB"
            if (m == "CUR_WINDOW") return "MB/h"
            if (m == "SWITCH_RHYTHM") return "min"
            if (m == "ARCH_GB") return "GB"
            if (m == "OBJ_INVALID_CNT" || m == "OBJ_UNKNOWN_CNT" || m == "OBJ_USABLE_CNT" || m == "BAD_INDEX_CNT") return "个"
            if (m == "BAD_OBJECT" || m == "BAD_INDEX") return ""
            return ""
        }
        function hms(x) {
            if (x < 0)       return "不适用"
            if (x < 1000)    return sprintf("%d ms", x)
            if (x < 60000)   return sprintf("%.1f 秒", x / 1000)
            if (x < 3600000) return sprintf("%.1f 分钟", x / 60000)
            if (x < 86400000) return sprintf("%.1f 小时", x / 3600000)
            return sprintf("%.1f 天", x / 86400000)
        }
        function mv(m, v) {
            if (m == "采集") return "未取到数据"
            if (m == "REPLAY_LAG") return "回放延迟 " hms(v)
            lab = mlab(m); un = munit(m)
            return (lab == "" ? v un : lab " " v un)
        }
        $7 == "CRIT" || $7 == "WARN" || $7 == "UNKNOWN" {
            if ($7 == "CRIT")      { col = "#c62828"; txt = "严重"; bg = "#fdf6f6" }
            else if ($7 == "WARN") { col = "#b26a00"; txt = "警告"; bg = "#fffdf7" }
            else                   { col = "#8a8a8a"; txt = "未采集"; bg = "#fbfbfb" }
            printf "      <tr style=\"background:%s\"><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;font-weight:bold;color:#222\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#444\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#444;word-break:break-all\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#444\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#222\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;text-align:center;color:%s;font-weight:bold\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#555\">%s</td></tr>\n", bg, $1, $2, $3, mlab($4), mv($4, $5), col, txt, $8
        }
    ' "$FINAL_TSV"
    echo '    </table>'
fi
echo '  </td></tr>'

# redo 与归档（G3/G4 明细单独成节；分实例明细里只留摘要与告警行，避免几十行路径把表撑长）
echo '  <tr><td style="padding:18px 24px 0 24px;">'
echo '    <div style="font-size:14px;font-weight:bold;color:#12395c;border-left:3px solid #12395c;padding-left:8px;margin-bottom:8px;">二、redo 日志与归档</div>'
REDO_ANY=0
for A in "${ALIAS_ARR[@]}"; do
    F="${STATUS_DIR}/db_status_${A}.tsv"
    N_G4=$(awk -F'\t' '$2=="G4" && $4=="USED_PCT"' "$F" 2>/dev/null | wc -l | tr -d ' ')
    N_G3=$(awk -F'\t' '$2=="G3" && $4=="SIZE_MB"' "$F" 2>/dev/null | wc -l | tr -d ' ')
    if [ "${N_G4:-0}" -eq 0 ] && [ "${N_G3:-0}" -eq 0 ]; then
        echo "    <div style=\"margin:14px 0 6px 0;font-size:13px;font-weight:bold;color:#222;\">${A} <span style=\"color:#8a8a8a;font-weight:normal;font-size:12px;\">（未采到 redo / 归档数据，见 raw/${A}_G3.txt、raw/${A}_G4.txt）</span></div>"
        continue
    fi
    REDO_ANY=1
    echo "    <div style=\"margin:16px 0 6px 0;font-size:13px;font-weight:bold;color:#222;\">${A}</div>"
    awk -F'\t' '
        function gv(d, k,   n, arr, i) {
            n = split(d, arr, ";")
            for (i = 1; i <= n; i++) if (index(arr[i], k "=") == 1) return substr(arr[i], length(k) + 2)
            return ""
        }
        function gbsz(s,   u, n) {
            gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s)
            if (s == "" || s == "-") return -1
            u = toupper(substr(s, length(s), 1)); n = s
            if (u == "K" || u == "M" || u == "G" || u == "T") n = substr(s, 1, length(s) - 1)
            if (n !~ /^[0-9]+(\.[0-9]+)?$/) return -1
            n = n + 0
            if (u == "T") return n * 1024
            if (u == "G") return n
            if (u == "M") return n / 1024
            if (u == "K") return n / 1048576
            return -1
        }
        function dirname(p,   i, last) {
            last = 0
            for (i = 1; i <= length(p); i++) if (substr(p, i, 1) == "/") last = i
            return (last > 1) ? substr(p, 1, last - 1) : p
        }
        function base(p,   i, last) {
            last = 0
            for (i = 1; i <= length(p); i++) if (substr(p, i, 1) == "/") last = i
            return (last > 0 && last < length(p)) ? substr(p, last + 1) : p
        }
        function pcol(p) {
            if (p == "" || p < 0) return "#6b7280"
            if (p + 0 >= 96) return "#c62828"
            if (p + 0 >= 92) return "#b26a00"
            return "#1a7f37"
        }
        function hmin(m) {
            if (m == "" || m + 0 < 0) return "-"
            if (m + 0 < 90)   return sprintf("%d 分钟", m)
            if (m + 0 < 2880) return sprintf("%.1f 小时", m / 60)
            return sprintf("%.1f 天", m / 1440)
        }
        function age_txt(m) {
            if (m == "" || m < 0) return ""
            if (m >= 2880) return sprintf("约 %.1f 天前", m / 1440)
            if (m >= 120)  return sprintf("约 %.1f 小时前", m / 60)
            return m " 分钟前"
        }
        function row(l, v) {
            printf "      <tr><td style=\"padding:6px 9px;border-bottom:1px solid #f0f1f3;color:#5a6472;white-space:nowrap;\">%s</td><td style=\"padding:6px 9px;border-bottom:1px solid #f0f1f3;color:#222;word-break:break-all;\">%s</td></tr>\n", l, v
        }
        $2 == "B1" && $4 == "LOG_MODE" { mode = $5 }
        $2 == "G4" && $4 == "REDO_MB"  { redo_mb = $5; redo_n = gv($6, "files") }
        $2 == "G4" && $4 == "CUR_PCT"  {
            cur_pct = $5; cur_file = gv($6, "file"); cur_id = gv($6, "id"); cur_asn = gv($6, "asn")
        }
        $2 == "G4" && $4 == "CUR_WINDOW" {
            cw_rate0 = $5; cw_age = gv($6, "age_min"); cw_start = gv($6, "start_ts"); cw_wr = gv($6, "written_mb")
            cw_sz = gv($6, "size_mb"); cw_rem = gv($6, "remain_mb")
            cw_rate = gv($6, "rate_mb_h"); cw_eta = gv($6, "eta_ts")
        }
        $2 == "G4" && $4 == "SWITCH_RHYTHM" {
            rh_n = $5; rh_mode = gv($6, "mode_gap_min"); rh_med = gv($6, "med_gap_min")
            rh_avg = gv($6, "avg_gap_min"); rh_short = gv($6, "short_n")
            rh_fill = gv($6, "fast_fill_min"); rh_fseq = gv($6, "fast_fill_seq")
            rh_fts = gv($6, "fast_fill_ts"); rh_mbs = gv($6, "fast_fill_mbs")
        }
        $2 == "G4" && $4 == "USED_PCT" {
            n4++
            r_id[n4] = $3; r_pct[n4] = $5; r_stat[n4] = gv($6, "status")
            r_sz[n4] = gv($6, "size_mb"); r_free[n4] = gv($6, "free_mb"); r_file[n4] = gv($6, "file")
            if (n4 == 1) redo_dir = dirname(gv($6, "file"))
        }
        $2 == "G3" && $4 == "ARCH_GB" {
            arch_gb = $5; arch_n = gv($6, "cnt"); a_last = gv($6, "last_done")
            a_min = gv($6, "min_seq"); a_max = gv($6, "max_seq")
        }
        $2 == "G3" && $4 == "LAST_AGE_MIN" { a_age = $5 }
        $2 == "G3" && $4 == "PARAM" {
            if ($3 == "MAX_ARCH_FILES_SIZE")    arch_max  = $5
            if ($3 == "ARCHIVE_DEST_1")         { arch_dest = $5; sub(/^LOCATION=/, "", arch_dest) }
            if ($3 == "ARCH_CLEAN_UPPER_LIMIT") arch_up   = $5
        }
        $2 == "G3" && $4 == "SIZE_MB" {
            n3++
            a_seq[n3] = $3; a_sz[n3] = $5; a_name[n3] = gv($6, "name")
            a_first[n3] = gv($6, "first"); a_done[n3] = gv($6, "done")
            a_gap[n3] = gv($6, "gap_min"); a_next[n3] = gv($6, "next_ts")
        }
        END {
            ap   = gbsz(arch_max)
            apct = (ap > 0 && arch_gb != "" && arch_gb != "-") ? arch_gb * 100 / ap : -1
            printf "    <table role=\"presentation\" width=\"100%%\" cellpadding=\"0\" cellspacing=\"0\" style=\"border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;\">\n"
            printf "      <tr style=\"background:#f7f8fa;\"><th align=\"left\" style=\"padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;width:110px;\">项目</th><th align=\"left\" style=\"padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;\">实测</th></tr>\n"
            if (mode != "")
                row("日志模式", (toupper(mode) == "ARCHIVELOG") ? (mode "（已开启归档）") : (mode " <span style=\"color:#c62828;font-weight:bold;\">未开启归档，无法在线备份与主备同步</span>"))
            if (redo_dir != "")
                row("redo 目录", redo_dir)
            if (redo_mb != "")
                row("redo 容量", redo_n " 个文件 · " redo_mb " MB（" sprintf("%.2f", redo_mb / 1024) " GB）" \
                    ((redo_n + 0 > 0 && redo_n + 0 != n4) \
                     ? "　<span style=\"color:#c62828;font-weight:bold;\">⚠ 与下方明细不符：汇总 " redo_n " 个、明细 " n4 " 行</span>" : ""))
            if (cur_file != "")
                row("当前写入组", base(cur_file) "（ID " cur_id "，ASN " cur_asn "）已用 <b style=\"color:" pcol(cur_pct) "\">" cur_pct "%</b>")
            else if (n4 > 0)
                row("当前写入组", "<span style=\"color:#c62828;font-weight:bold;\">无 CURRENT 组（异常）</span>")
            if (cw_start != "" && cw_start != "-")
                row("本轮起始", cw_start "（已运行 <b>" hmin(cw_age) "</b>）")
            if (cw_rate != "" && cw_rate != "-" && cw_rate + 0 > 0)
                row("写入速率", "<b>" cw_rate "</b> MB/小时（已写 " cw_wr " / " cw_sz " MB）")
            if (cw_eta != "" && cw_eta != "-" && cw_rem != "")
                row("预计切换", "剩余 <b>" cw_rem " MB</b>，按本轮平均速率约 <b style=\"color:#12395c;\">" cw_eta \
                    "</b> 写满切组　<span style=\"color:#9aa3ad;\">redo 写满是正常循环，此值仅作趋势参考</span>")
            if (rh_mode != "" && rh_mode != "-") {
                _r = "近 <b>" rh_n "</b> 组常规每 <b>" hmin(rh_mode) "切一次</b>（中位 " hmin(rh_med) "，平均 " hmin(rh_avg) "）"
                if (rh_short != "" && rh_short + 0 > 0)
                    _r = _r "；其中 <b>" rh_short "</b> 组明显加快"
                if (rh_fill != "" && rh_fill != "-" && (rh_fill + 0 < 5 || (rh_mode != "" && rh_mode + 0 > 0 && rh_fill + 0 < rh_mode / 2)))
                    _r = _r "，最快一组仅 <b style=\"color:#b26a00;\">" rh_fill " 分钟</b>就写满（序列 " rh_fseq \
                         (rh_fts != "" && rh_fts != "-" ? "，" rh_fts : "") "）" \
                         ((rh_mbs != "" && rh_mbs != "-") ? "，瞬时约 " rh_mbs " MB/s" : "")
                row("切组节奏", _r)
            }
            if (arch_dest != "")
                row("归档目录", arch_dest)
            if (arch_gb != "")
                row("归档占用", arch_n " 个文件 · " arch_gb " GB / 上限 " (arch_max == "" ? "-" : arch_max) \
                    (apct >= 0 ? "（<b style=\"color:" pcol(apct) "\">" sprintf("%.1f", apct) "%</b>" (arch_up == "" ? "" : "，清理线 " arch_up "%") "）" : "") \
                    ((arch_n + 0 > 0 && arch_n + 0 != n3) \
                     ? "　<span style=\"color:#c62828;font-weight:bold;\">⚠ 与下方明细不符：汇总 " arch_n " 个、明细 " n3 " 行</span>" : ""))
            if (a_last != "")
                row("最近归档", a_last (a_age == "" ? "" : "（" age_txt(a_age) "）") (a_min == "" ? "" : "，序列 " a_min " ~ " a_max))
            printf "    </table>\n"

            if (n4 > 0) {
                printf "    <div style=\"margin:10px 0 4px 0;font-size:12px;color:#5a6472;\">在线 redo 日志 <b style=\"color:#222\">%d</b> 个（使用率 =（BYTES−FREE_SIZE）/BYTES，仅 CURRENT 组有实际意义）</div>\n", n4
                printf "    <table role=\"presentation\" width=\"100%%\" cellpadding=\"0\" cellspacing=\"0\" style=\"border-collapse:collapse;border:1px solid #eee;font-size:11.5px;\">\n"
                printf "      <tr style=\"background:#fafbfc;\"><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:44px;\">ID</th><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:78px;\">状态</th><th align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:72px;\">大小(MB)</th><th align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:66px;\">已用</th><th align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:72px;\">剩余(MB)</th><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;\">文件路径</th></tr>\n"
                for (i = 1; i <= n4; i++) {
                    scol = (toupper(r_stat[i]) == "CURRENT") ? "#1a7f37" : "#6b7280"
                    printf "      <tr><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#12395c;font-family:Consolas,monospace;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:%s;font-weight:bold;\">%s</td><td align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#333;\">%s</td><td align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:%s;\">%s%%</td><td align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;word-break:break-all;font-family:Consolas,monospace;font-size:11px;\">%s</td></tr>\n", r_id[i], scol, r_stat[i], r_sz[i], pcol(r_pct[i]), r_pct[i], r_free[i], r_file[i]
                }
                printf "    </table>\n"
            }

            if (n3 > 0) {
                printf "    <div style=\"margin:12px 0 4px 0;font-size:12px;color:#5a6472;\">归档日志 <b style=\"color:#222\">%d</b> 个（全部列出，按序列号倒序）</div>\n", n3
                printf "    <table role=\"presentation\" width=\"100%%\" cellpadding=\"0\" cellspacing=\"0\" style=\"border-collapse:collapse;border:1px solid #eee;font-size:11.5px;\">\n"
                printf "      <tr style=\"background:#fafbfc;\"><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:54px;\">序列</th><th align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:72px;\">大小(MB)</th><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:130px;\">起始时间</th><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:130px;\">完成时间</th><th align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:64px;\">距上组</th><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;\">文件路径</th></tr>\n"
                for (i = 1; i <= n3; i++) {
                    _g = ((a_gap[i] == "" || a_gap[i] == "-") ? "-" \
                          : (a_gap[i] + 0 >= 120 ? sprintf("%.1fh", a_gap[i] / 60) : sprintf("%.0fmin", a_gap[i])))
                    _gc = (a_gap[i] != "" && a_gap[i] != "-" && a_gap[i] + 0 < 60) ? "#b26a00" : "#6b7280"
                    printf "      <tr><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#12395c;font-family:Consolas,monospace;\">%s</td><td align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#333;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;\">%s</td><td align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:%s;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;word-break:break-all;font-family:Consolas,monospace;font-size:11px;\">%s</td></tr>\n", a_seq[i], a_sz[i], a_first[i], a_done[i], _gc, _g, a_name[i]
                }
                printf "    </table>\n"
            }
        }
    ' "$F"
done
[ "$REDO_ANY" = "0" ] && echo '    <div style="padding:10px 12px;background:#fbfbfb;color:#8a8a8a;border-radius:4px;">本次未采集到 redo / 归档数据（G3/G4 未执行或视图不可用）。</div>'
echo '  </td></tr>'

# 失效对象与索引（G6：ADM_OBJECTS 三态 + ADM_INDEXES 可用性）
#   摘要表恒显示（健康时也要看到「可用 N 个」），明细表只在有非 VALID 对象时出现
echo '  <tr><td style="padding:18px 24px 0 24px;">'
echo '    <div style="font-size:14px;font-weight:bold;color:#12395c;border-left:3px solid #12395c;padding-left:8px;margin-bottom:8px;">三、失效对象与索引（ADM_OBJECTS / ADM_INDEXES）</div>'
_g6v() { awk -F'\t' -v m="$2" '$2=="G6" && $4==m {print $5; exit}' "$1" 2>/dev/null; }
_g6any=0
for A in "${ALIAS_ARR[@]}"; do
    _F="${STATUS_DIR}/db_status_${A}.tsv"
    if [ -s "$_F" ] && [ -n "$(_g6v "$_F" OBJ_INVALID_CNT)" ]; then _g6any=1; break; fi
done
if [ "$_g6any" = "0" ]; then
    echo '    <div style="padding:10px 12px;background:#fbfbfb;color:#8a8a8a;border-radius:4px;">本次未采集到对象有效性数据（G6 未执行，或本版本无 ADM_OBJECTS）。</div>'
else
    echo '    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #eee;font-size:12px;">'
    echo '      <tr style="background:#fafbfc;"><th align="left" style="padding:7px 9px;border-bottom:1px solid #e8eaee;color:#6b7280;">实例</th><th align="right" style="padding:7px 9px;border-bottom:1px solid #e8eaee;color:#6b7280;width:76px;">失效 INVALID</th><th align="right" style="padding:7px 9px;border-bottom:1px solid #e8eaee;color:#6b7280;width:82px;">未知 UNKNOWN</th><th align="right" style="padding:7px 9px;border-bottom:1px solid #e8eaee;color:#6b7280;width:64px;">可用</th><th align="right" style="padding:7px 9px;border-bottom:1px solid #e8eaee;color:#6b7280;width:76px;">失效索引</th><th align="left" style="padding:7px 9px;border-bottom:1px solid #e8eaee;color:#6b7280;">结论</th></tr>'
    for A in "${ALIAS_ARR[@]}"; do
        _F="${STATUS_DIR}/db_status_${A}.tsv"
        [ -s "$_F" ] || continue
        _inv=$(_g6v "$_F" OBJ_INVALID_CNT); _unk=$(_g6v "$_F" OBJ_UNKNOWN_CNT)
        _use=$(_g6v "$_F" OBJ_USABLE_CNT);  _bidx=$(_g6v "$_F" BAD_INDEX_CNT)
        if [ -z "$_inv" ]; then
            printf '      <tr><td style="padding:6px 9px;border-bottom:1px solid #f0f1f3;color:#222;font-weight:bold;">%s</td><td colspan="5" style="padding:6px 9px;border-bottom:1px solid #f0f1f3;color:#8a8a8a;">未采集</td></tr>\n' "$A"
            continue
        fi
        _ci="#1a7f37"; [ "$_inv" -gt 0 ] 2>/dev/null && _ci="#c62828"
        _cu="#1a7f37"; [ "$_unk" -gt 0 ] 2>/dev/null && _cu="#b26a00"
        _cb="#1a7f37"; [ "$_bidx" -gt 0 ] 2>/dev/null && _cb="#b26a00"
        if [ "$_inv" -gt 0 ] 2>/dev/null; then
            _cc="存在 $_inv 个 INVALID 对象，按下表逐个修复"
        elif [ "$_unk" -gt 0 ] 2>/dev/null; then
            _cc="无 INVALID；有 $_unk 个 UNKNOWN 待重编译"
        elif [ "$_bidx" -gt 0 ] 2>/dev/null; then
            _cc="对象正常；有 $_bidx 个索引失效待重建"
        else
            _cc="对象与索引全部可用"
        fi
        printf '      <tr><td style="padding:6px 9px;border-bottom:1px solid #f0f1f3;color:#222;font-weight:bold;">%s</td><td align="right" style="padding:6px 9px;border-bottom:1px solid #f0f1f3;color:%s;font-weight:bold;">%s</td><td align="right" style="padding:6px 9px;border-bottom:1px solid #f0f1f3;color:%s;">%s</td><td align="right" style="padding:6px 9px;border-bottom:1px solid #f0f1f3;color:#333;">%s</td><td align="right" style="padding:6px 9px;border-bottom:1px solid #f0f1f3;color:%s;">%s</td><td style="padding:6px 9px;border-bottom:1px solid #f0f1f3;color:#555;">%s</td></tr>\n' \
            "$A" "$_ci" "$_inv" "$_cu" "$_unk" "$_use" "$_cb" "$_bidx" "$_cc"
    done
    echo '    </table>'

    _g6n=0
    for A in "${ALIAS_ARR[@]}"; do
        _F="${STATUS_DIR}/db_status_${A}.tsv"
        [ -s "$_F" ] || continue
        _g6n=$((_g6n + $(awk -F'\t' '$2=="G6" && ($4=="BAD_OBJECT" || $4=="BAD_INDEX")' "$_F" 2>/dev/null | wc -l)))
    done
    if [ "$_g6n" -gt 0 ]; then
        echo '    <div style="margin:14px 0 6px 0;font-size:12px;color:#5a6472;">非 VALID 对象 / 索引明细（<b style="color:#222">'"$_g6n"'</b> 条，修复动作按对象类型生成，语法取自开发者指南）</div>'
        echo '    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #eee;font-size:11.5px;">'
        echo '      <tr style="background:#fafbfc;"><th align="left" style="padding:6px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:52px;">实例</th><th align="left" style="padding:6px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;">对象</th><th align="left" style="padding:6px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:96px;">类型</th><th align="left" style="padding:6px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:74px;">状态</th><th align="left" style="padding:6px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;">修复动作</th></tr>'
        for A in "${ALIAS_ARR[@]}"; do
            _F="${STATUS_DIR}/db_status_${A}.tsv"
            [ -s "$_F" ] || continue
            awk -F'\t' -v a="$A" '
                function gv(d, k,   n, arr, i) {
                    n = split(d, arr, ";")
                    for (i = 1; i <= n; i++) if (index(arr[i], k "=") == 1) return substr(arr[i], length(k) + 2)
                    return ""
                }
                $2 == "G6" && ($4 == "BAD_OBJECT" || $4 == "BAD_INDEX") {
                    st = ($4 == "BAD_OBJECT") ? gv($6, "status") : $5
                    col = (toupper(st) == "INVALID") ? "#c62828" : "#b26a00"
                    printf "      <tr><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;font-weight:bold;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#12395c;font-family:Consolas,monospace;word-break:break-all;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:%s;font-weight:bold;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;font-family:Consolas,monospace;word-break:break-all;\">%s</td></tr>\n", a, $3, $5, col, st, $8
                }
            ' "$_F"
        done
        echo '    </table>'
    fi
fi
echo '  </td></tr>'

# 主机文件系统（L1：目标机 df -hP）
echo '  <tr><td style="padding:18px 24px 0 24px;">'
echo '    <div style="font-size:14px;font-weight:bold;color:#12395c;border-left:3px solid #12395c;padding-left:8px;margin-bottom:8px;">四、主机文件系统（df -hP）</div>'
HF_ANY=0
for _i in "${!ALIAS_ARR[@]}"; do
    A="${ALIAS_ARR[$_i]}"; IP="${IP_ARR[$_i]}"
    HF="${STATUS_DIR}/host_fs_${A}.tsv"
    [ -s "$HF" ] || continue
    HF_ANY=1
    F="${STATUS_DIR}/db_status_${A}.tsv"
    # redo / 归档所在目录：给挂载点打标，一眼看出哪块盘是 redo、哪块是归档
    R_DIR=$(awk -F'\t' '$2=="G4" && $4=="CUR_PCT"{n=split($6,a,";"); for(i=1;i<=n;i++) if(a[i] ~ /^file=/){sub(/^file=/,"",a[i]); print a[i]; exit}}' "$F" 2>/dev/null)
    A_DIR=$(awk -F'\t' '$2=="G3" && $3=="ARCHIVE_DEST_1"{v=$5; sub(/^LOCATION=/,"",v); print v; exit}' "$F" 2>/dev/null)
    echo "    <div style=\"margin:12px 0 5px 0;font-size:13px;font-weight:bold;color:#222;\">${A} <span style=\"color:#888;font-weight:normal;font-size:12px;\">${IP}</span></div>"
    awk -F'|' -v rd="$R_DIR" -v ad="$A_DIR" -v wp="$DF_WARN_PCT" -v cp="$DF_CRIT_PCT" '
        function kv(s, key,   n, a, i) {
            n = split(s, a, ";")
            for (i = 1; i <= n; i++) if (index(a[i], key "=") == 1) return substr(a[i], length(key) + 2)
            return ""
        }
        function col(p) {
            if (p + 0 >= cp + 0) return "#c62828"
            if (p + 0 >= wp + 0) return "#b26a00"
            return "#1a7f37"
        }
        {
            n++
            mnt[n] = $1; pct[n] = $3
            dev[n] = kv($4, "dev"); sz[n] = kv($4, "size"); us[n] = kv($4, "used"); av[n] = kv($4, "avail")
        }
        END {
            if (n == 0) { print "    <div style=\"color:#8a8a8a;font-size:12px;\">未采集到挂载点。</div>"; exit }
            # 最长前缀匹配：/opt/gaussdb/data/redo 挂在 /opt/gaussdb/data/redo，不能被 / 或 /opt 抢走
            ri = 0; rl = 0; ai = 0; al = 0; mx = -1; mi = 1
            for (i = 1; i <= n; i++) {
                if (pct[i] + 0 > mx) { mx = pct[i] + 0; mi = i }
                if (mnt[i] == "/") continue
                if (rd != "" && index(rd, mnt[i]) == 1 && length(mnt[i]) > rl) { rl = length(mnt[i]); ri = i }
                if (ad != "" && index(ad, mnt[i]) == 1 && length(mnt[i]) > al) { al = length(mnt[i]); ai = i }
            }
            for (i = 1; i <= n; i++) ord[i] = i
            for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (pct[ord[j]] + 0 > pct[ord[i]] + 0) { t = ord[i]; ord[i] = ord[j]; ord[j] = t }
            printf "    <div style=\"margin:0 0 5px 0;font-size:12px;color:#5a6472;\">共 <b style=\"color:#222\">%d</b> 个挂载点，最高 <b style=\"color:%s\">%s%%</b>（%s）</div>\n", n, col(mx), mx, mnt[mi]
            print "    <table role=\"presentation\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\" style=\"border-collapse:collapse;border:1px solid #eee;font-size:11.5px;\">"
            print "      <tr style=\"background:#fafbfc;\"><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;\">挂载点</th><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;\">设备</th><th align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:62px;\">容量</th><th align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:56px;\">已用</th><th align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:56px;\">可用</th><th align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:54px;\">使用率</th><th align=\"left\" style=\"padding:5px 8px;border-bottom:1px solid #e8eaee;color:#6b7280;width:76px;\">用途</th></tr>"
            for (k = 1; k <= n; k++) {
                i = ord[k]
                note = (i == ri ? "redo" : "")
                if (i == ai) note = (note == "" ? "归档" : "redo+归档")
                printf "      <tr><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#333;word-break:break-all;font-family:Consolas,monospace;font-size:11px;\">%s</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#666;word-break:break-all;font-family:Consolas,monospace;font-size:10.5px;\">%s</td><td align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;\">%s</td><td align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;\">%s</td><td align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#555;\">%s</td><td align=\"right\" style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:%s;font-weight:bold;\">%s%%</td><td style=\"padding:5px 8px;border-bottom:1px solid #f3f4f6;color:#8a5a00;font-size:10.5px;\">%s</td></tr>\n", mnt[i], dev[i], sz[i], us[i], av[i], col(pct[i]), pct[i], note
            }
            print "    </table>"
        }
    ' "$HF"
done
[ "$HF_ANY" = "0" ] && echo '    <div style="padding:10px 12px;background:#fbfbfb;color:#8a8a8a;border-radius:4px;">本次未采集到主机文件系统数据（L1 未执行或 df 不可用）。</div>'
echo '  </td></tr>'

# 分实例明细
echo '  <tr><td style="padding:18px 24px 0 24px;">'
echo '    <div style="font-size:14px;font-weight:bold;color:#12395c;border-left:3px solid #12395c;padding-left:8px;margin-bottom:8px;">五、分实例明细</div>'
for A in "${ALIAS_ARR[@]}"; do
    F="${STATUS_DIR}/db_status_${A}.tsv"
    ROWS_A=$(wc -l < "$F" 2>/dev/null | tr -d ' ')
    BAD_A=$(awk -F'\t' '($7=="CRIT"||$7=="WARN"||$7=="UNKNOWN")' "$F" 2>/dev/null | wc -l | tr -d ' ')
    if [ "${BAD_A:-0}" -eq 0 ]; then
        HEAD_COL="#1a7f37"; HEAD_TXT="正常"
    else
        HEAD_COL="#b26a00"; HEAD_TXT="告警 ${BAD_A} 项"
    fi
    echo "    <div style=\"margin:14px 0 6px 0;font-size:13px;font-weight:bold;color:#222;\">${A} <span style=\"color:#888;font-weight:normal;font-size:12px;\">（${ROWS_A:-0} 项指标）</span> <span style=\"color:${HEAD_COL};font-weight:bold;font-size:12px;\">${HEAD_TXT}</span></div>"
    echo '    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;">'
    echo '      <tr style="background:#f7f8fa;">'
    echo '        <th align="left" style="padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;width:70px;">项</th>'
    echo '        <th align="left" style="padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">对象</th>'
    echo '        <th align="left" style="padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">指标</th>'
    echo '        <th align="left" style="padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">数值 / 明细</th>'
    echo '        <th align="center" style="padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;width:60px;">结论</th>'
    echo '      </tr>'
    awk -F'\t' '
        # G3/G4 的逐文件明细已在第二节展开，这里只留摘要与告警行
        $2 == "G3" && ($4 == "PARAM" || $4 == "SIZE_MB") { next }
        $2 == "G4" && $4 == "USED_PCT" { next }
        {
            if ($7 == "CRIT")       { col = "#c62828"; txt = "严重" }
            else if ($7 == "WARN")  { col = "#b26a00"; txt = "警告" }
            else if ($7 == "UNKNOWN"){ col = "#8a8a8a"; txt = "未采集" }
            else if ($7 == "OK")    { col = "#1a7f37"; txt = "正常" }
            else                    { col = "#6b7280"; txt = "-" }
            det = $6; if (det == "") det = "-"
            printf "      <tr><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#12395c;font-family:Consolas,monospace\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#333;word-break:break-all\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#555\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#222;word-break:break-all\">%s <span style=\"color:#999;font-size:11px\">%s</span></td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:center;color:%s;font-weight:bold\">%s</td></tr>\n", $2, $3, $4, $5, det, col, txt
        }
    ' "$F"
    echo '    </table>'
done
echo '  </td></tr>'

# 说明与脚注
cat <<EOF
  <tr><td style="padding:18px 24px 4px 24px;font-size:12px;color:#666;line-height:1.9;">
    <div style="font-size:14px;font-weight:bold;color:#12395c;border-left:3px solid #12395c;padding-left:8px;margin-bottom:8px;">五、口径说明</div>
    <div>· 巡检 SQL 全部为只读 SELECT，以 <code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">zsql / as SYSDBA</code> 执行；单条失败只记「未采集」，不影响其他检查项。</div>
    <div>· F3 系统统计、F5 等待事件为<b>自实例启动以来的累计值</b>，绝对值参考意义有限，趋势请看 WSR 报告。</div>
    <div>· 表空间容量不在本报告内，见 check_GaussDB_tablespace.sh 的巡检报告（含单位判定与剩余空间）。</div>
    <div>· B2 记录了 STARTUP_TIME，但本版不做跨次重启比对（按需求不引入状态文件）。</div>
    <div>· <b>G4 redo 使用率</b> =（<code>BYTES − FREE_SIZE</code>）/ <code>BYTES</code>：GaussDB 100 没有 <code>DV_LOG</code> 视图、<code>DV_LOG_FILES</code> 也不提供 USED 列，这是唯一可靠口径（实测 <code>FREE_SIZE = BYTES − WRITE_POS</code>，两列互相印证）。INACTIVE 组被重用后会重置为 512 字节，占比接近 0 属正常。</div>
    <div>· <b>redo 起止时间</b>：<code>DV_LOG_FILES</code> 没有任何时间列（只有 BYTES/WRITE_POS/FREE_SIZE/ASN 等），所以「本轮起始」取<b>上一个归档组的 <code>NEXT_TIME</code></b>（该组写满切走的时刻 = 本组开始记录的时刻）；「预计切换」= 起始 + 剩余容量 ÷ 本轮平均速率。归档明细里的<b>「距上组」</b>列 = 本组 <code>NEXT_TIME</code> − 上组 <code>NEXT_TIME</code>，正常应稳定在一个大间隔上（本库约 1440 分钟 / 每天一组），该列突然掉到几十分钟即说明 redo 被业务刷爆。</div>
    <div>· <b>唯一会因 redo 报 WARN 的组合</b>：剩余 &lt; 5% <b>且</b>归档占比 ≥ 92%（马上写满又清不出去，切组会被卡住、实例将挂起）。速率与 ETA 本身只出 INFO，因为 redo 写满切组是<b>正常循环</b>，不是故障。</div>
    <div>· <b>G3 归档占比</b> = 归档总字节 / 参数 <code>MAX_ARCH_FILES_SIZE</code>。引擎按 <code>ARCH_CLEAN_LOWER_LIMIT / UPPER_LIMIT</code>（本库 70 / 85）自行回收，所以占比贴近 85% 是<b>正常工作区间</b>，只有 ≥92% 才报「清理跟不上」。<code>LAST_AGE_MIN</code>（距上次归档）阈值放到 30 天才告警——本库约 1.5 个归档/天，隔几天才归档一次属正常，这条只用于抓「归档彻底停摆」。</div>
    <div>· <b>L1 主机文件系统</b> = 在目标机执行 <code>df -hP</code>（POSIX 格式；裸 <code>df -h</code> 遇到长设备名会折成两行，解析必然错位）。只统计 <code>/dev/*</code> 真实块设备，<code>tmpfs / devtmpfs / shm / overlay</code> 等伪文件系统不计入判定。告警只看<b>本机使用率最高的那个挂载点</b>，全部挂载点明细在本节上方的表里。</div>
    <div>· redo / 归档目录所在盘的余量请看本节「用途」列标了 <code>redo</code> / <code>归档</code> 的那两行——这两个目录通常是独立 LV，撑满的后果比数据盘更严重（redo 无法切换、归档写不进去，实例会 hang）。</div>
    <div>· <b>H3 主备判档口径（2026-11-21 实测确认）</b>：<code>STATUS</code> 合法值为 <code>CONNECTED / SHIFTING / DISCONNECTED / NOT RUNNING</code>；其中 <b>SHIFTING 是异步复制的正常稳态</b>（实测 FLUSH_LAG=0、REPLAY_LAG 个位数 ms、PEER_LSN 紧跟 LOCAL_LSN），不再判严重。<code>REPLAY_LAG / FLUSH_LAG</code> 为 <code>BINARY_BIGINT</code>，<b>单位毫秒</b>，报告里已换算成人读时间；<code>FLUSH_LAG=-1</code> 表示不适用。<code>PEER_LSN=0</code> 或发送点为 <code>0-0/0</code> 视为断连硬证据（兜住「状态还显示 SHIFTING 但实际没同步」）。</div>
    <div>· <b>F1 内存只判容量型资源</b>（sessions / work_threads / stmt / cursor / 各类 pool）；data_buf、shared_buf、sql_pool、cr_pool、log_buf、index_buffer 等<b>缓存池按设计会填到 100%</b>，不判档也不进明细——缓存效率看 F3 缓冲命中率。<code>USED_PERCENTAGE</code> 是带 <code>%</code> 的 VARCHAR，已在 SQL 里剥掉百分号再判定。</div>
    <div>· <b>F4 命中率按 NAMESPACE 聚合</b>：<code>DV_LIBRARY_CACHE</code> 同一 namespace 可能有多行（实测 smc 的 DML 有一行 gets=1），逐行取会把 99.99% 盖成 0%；<code>GETS&lt;1000</code> 的样本判「不参与判定」。</div>
    <div>· <b>G6 失效对象与索引</b>：<code>ADM_OBJECTS.STATUS</code> 是<b>三态</b>（<code>INVALID / VALID / UNKNOWN</code>），比 Oracle 多一个 UNKNOWN。只查 <code>STATUS='INVALID'</code> 会漏掉 UNKNOWN，而官方（开发者指南 5.17.14 <code>DBE_UTIL.COMPILE_SCHEMA</code> 的 <code>all=false</code>）正是把 unknown 与 invalid 并列成「待重编译」，所以告警迟迟消不掉往往就是 UNKNOWN 在作祟。<code>USABLE_CNT</code> 取的是 <code>STATUS='VALID'</code> 的对象数。索引失效口径与引擎自带监控（OMM 的 SQL_ID 2184847286）一致，用 <code>STATUS NOT IN ('VALID','USABLE')</code>，比死写 <code>='INVALID'</code> 稳。重复索引（<code>IS_DUPLICATE='Y'</code>）只出 INFO、不告警——它是可清理项而非故障，天天黄会把真失效淹掉。修复动作由本报告按 <code>OBJECT_TYPE</code> 自动生成，语法逐条核对开发者指南（VIEW 5.14.18 / PROCEDURE 5.15.5 / PACKAGE / TYPE 5.20.5 / TRIGGER 5.21.5），<b>改他人对象</b>分别需要 <code>ALTER ANY TABLE / PROCEDURE / TYPE</code> 权限。</div>
    <div>· 待现场核对的字段：D4 <code>STATUS</code> 结束态、F5 <code>TIME_WAITED_MIRCO</code> 拼写、D2 <code>DV_SESSION_WAITS.SECONDS_IN_WAIT</code>、H4 <code>DV_ARCHIVE_GAPS</code> 视图是否存在。</div>
    <div>· 重查询（段排行、统计信息、Flowable K 系列）不在日报里跑，手工执行：<code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">./check_GaussDB_status.sh --deep</code>。</div>
  </td></tr>
  <tr><td style="padding:14px 24px 22px 24px;">
    <div style="border-top:1px solid #eceef1;padding-top:12px;font-size:11.5px;color:#9aa0a6;">
      本报告由 check_GaussDB_status.sh 自动生成 &nbsp;|&nbsp; Inspur &nbsp;|&nbsp; A7 ZAIN CRM Delivery Team &nbsp;|&nbsp; 产物 ${STATUS_DIR}
    </div>
  </td></tr>
</table>
</td></tr>
</table>
</body></html>
EOF
} > "$HTML"

# ---------------------------------------------------------------------------
# 9. 收尾
# ---------------------------------------------------------------------------
T_ALL1=$(date +%s)
hr
ok "巡检完成，用时 $((T_ALL1 - T_ALL0)) 秒"
info "  严重 ${CNT_CRIT:-0} / 警告 ${CNT_WARN:-0} / 未采集 ${CNT_UNK:-0} / 正常 ${CNT_OK:-0}（共 ${CNT_TOTAL:-0} 项指标）"
info "  报告 ${HTML}"
info "  明细 ${STATUS_DIR}/db_status_all.tsv"
[ "$((DB_FAIL + DB_DEAD))" -gt 0 ] && warn "  采集失败实例：$((DB_FAIL + DB_DEAD)) 个（详见 raw/）"
hr

exit "$STATUS_RC"

#!/bin/bash
# =============================================================================
#  check_GaussDB_tablespace.sh — GaussDB 100 表空间巡检（跨机 ssh + zsql）
#
#  执行环境 : 10.11.139.85，用户 bservice（与 generateWSRReport.sh 同一台）
#  依赖     : bash 4+ / ssh 免密到各库 omm 用户 / 目标机 zsql
#             可选 config.env（共享配置；缺失用内置默认值）
#
#  用法
#    ./check_GaussDB_tablespace.sh                # 5 个实例跑常驻检查，产物落 ${TASKDIR}/db_tablespace_status
#    ./check_GaussDB_tablespace.sh --deep         # 追加大户排行 / schema 汇总 / GAP 对账（扫 ADM_SEGMENTS，慢）
#    ./check_GaussDB_tablespace.sh --only com,his # 只跑指定库
#    ./check_GaussDB_tablespace.sh --out /tmp/ts  # 指定产物目录
#    ./check_GaussDB_tablespace.sh --unit page    # 强制单位（auto|byte|page），默认 auto
#    ./check_GaussDB_tablespace.sh --list         # 列出检查项（不连库）
#    ./check_GaussDB_tablespace.sh -n             # 试运行：只打印将要执行的远端命令
#    ./check_GaussDB_tablespace.sh -h             # 帮助
#
#  常驻检查（4 条 SQL，亚秒~数秒）
#    TS1  表空间总览：名称/类型/状态/数据文件数/总大小/已用/剩余/使用率
#    DF1  数据文件清单：表空间 + 序号 + 路径 + 大小 + 自动扩展/上限/状态
#    TSM  表空间 ID → 名称映射（DV_DATA_FILES 只给 TABLESPACE_ID，靠它对上名字）
#    TS0  单位自检：ADM_SEGMENTS 段字节总量，用于判定 TOTAL_SIZE 是「字节」还是「页」
#
#  ★ redo / 归档不在这里采（原 RG1/RG2 已移除）：
#    redo 日志、归档日志统一由 check_GaussDB_status.sh 的 G3/G4 采集，阈值与口径只维护一处。
#    本脚本只负责表空间与数据文件，避免同一个指标两套阈值、邮件里出现两行 redo。
#
#  数据文件两层视图：
#    ① 按表空间汇总（每个表空间的文件数 / 合计大小 / 文件路径清单）
#    ② 逐文件明细（表空间 / 序号 / 大小 / 自动扩展 / 上限 / 状态 / 路径）
#
#  --deep 追加（都基于 ADM_SEGMENTS 全库扫描，只手工用）
#    TS3  按 schema 汇总占用        TS4  Top30 大户（表/索引）
#    TS5  单表「数据 + 索引」合计   TS6  对账：表空间已用 vs 段实际占用（GAP 查碎片）
#    DF3  数据文件路径归属（是否都落在同一挂载点）
#    DF4  数据文件上限余量（已到上限且未开自动扩展 = 下一笔写入就报错）
#
#  ★ 单位坑（本脚本的核心）
#    ADM_TABLESPACES.TOTAL_SIZE 单位未在文档中定义，不同实例可能是「字节」或「页」，
#    差 8192 倍。判错不会有任何报错，只会把使用率算成 0.01% 或 819200%，肉眼未必看得出。
#    判定方法：拿「所有表空间 USED_SIZE 之和」比「ADM_SEGMENTS 字节总量」——
#      比值≈1     → 单位是字节
#      比值≈1/8192 → 单位是页（乘 PAGE_SIZE）
#    判定结论会写进报告的「口径说明」，并可 TS_UNIT=byte|page 强制覆盖。
#
#  ★ DV_DATA_FILES 的列名在各版本上不完全一致（尤其「序号」列），DF1 会依次尝试
#    TABLESPACE_NAME / FILE_ID / FILE_NO / ID 四种写法，本地只采纳第一个真正返回数据的那组；
#    TSM 同理尝试 ADM_TABLESPACES(TABLESPACE_ID) → DV_TABLESPACES(ID) → ADM_TABLESPACES(ID)。
#    映射不到名字时按 TS#<id> 展示，不丢数据。
#
#  连接方式 : ssh omm@<IP> + 目标机本机 zsql 以 SYSDBA 登录（与 export_wsr.sh 一致）
#
#  产物（--out 目录下）
#    db_tablespace_status_<库>.tsv      单库明细（长表，机读）
#    db_tablespace_status_all.tsv       5 库合并明细
#    db_tablespace_status_email.html    邮件正文用的表空间片段（只含告警，内联样式）
#    db_tablespace_status_<日期>.html   人读报告（告警汇总 + 分实例明细 + 口径说明）
#    summary.txt                        计数（CRIT/WARN/ROWS/STATUS_RC），供上层解析
#    raw/<库>_<检查项>.txt              采集失败或该检查项报错时的原始输出
#    run.log                            执行日志
#
#  退出码 : 0 正常（无告警） | 1 存在 WARN | 2 存在 CRIT | 3 至少一个库采集失败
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
QUERY_TIMEOUT="${QUERY_TIMEOUT:-60}"
CONN_CANDIDATES="${CONN_CANDIDATES:-/ as SYSDBA|'/ as SYSDBA'}"

# 阈值：三档（黄/橙/红）—— 全局唯一口径，判定 / 邮件 / 报告三处必须一字不差
#   使用率 ≥80%                                    → 关注（黄 NOTICE）
#   使用率 ≥85%  或  容量 ≤1024 MB 且 使用率 ≥80%    → 告警（橙 WARN）
#   使用率 ≥95%                                    → 严重（红 CRIT）
#   其余                                            → 正常（OK）
# ★「小容量」看的是表空间**总容量**（total），不是剩余空间：
#   几百 MB 的表空间即使只剩 80 MB，百分比也可能只有 70%，只看剩余会漏；
#   反过来 1 GB 的空表空间（used=0、剩 1024 MB）按剩余判又会天天误报。
#   TS_SMALL_CAP_MB 设 0 可关闭该规则；旧变量 TS_WARN_FREE_MB 仍兼容（仅作别名）。
TS_NOTICE_PCT="${TS_NOTICE_PCT:-80}"
TS_WARN_PCT="${TS_WARN_PCT:-85}"
TS_CRIT_PCT="${TS_CRIT_PCT:-95}"
TS_SMALL_CAP_MB="${TS_SMALL_CAP_MB:-${TS_WARN_FREE_MB:-1024}}"
# 告警档的完整文字描述：三条输出（控制台 / 邮件 / 报告）都引用这一个变量，
# 保证「阈值口径」在任何地方都是同一句话；TS_SMALL_CAP_MB=0 时自动省略小容量子句
if [ "${TS_SMALL_CAP_MB:-0}" -gt 0 ] 2>/dev/null; then
    WARN_DESC="≥${TS_WARN_PCT}% 或 容量≤${TS_SMALL_CAP_MB} MB 且 ≥${TS_NOTICE_PCT}%"
    SMALL_ON=1
else
    WARN_DESC="≥${TS_WARN_PCT}%"
    SMALL_ON=0
fi
# 单位：auto | byte | page
TS_UNIT="${TS_UNIT:-auto}"

DDATE="${DDATE:-$(date +%Y%m%d)}"
### 产物目录：空 = 参数解析完按「日报任务目录」算（见第 2 节）
### 以前默认落 ${PWD}/db_tablespace_status_<时间>，手工在脚本目录下跑会把产物堆在脚本旁边
SCRIPT_PATH="${SCRIPT_PATH:-/home/bservice/email}"
OUT_DIR="${OUT_DIR:-}"
DEEP=0
DRY_RUN=0
ONLY=""
CHECK_LIGHT="TS1 DF1 TSM TS0"
CHECK_DEEP="TS3 TS4 TS5 TS6 DF3 DF4"

# 默认巡检目标：别名|IP（5 个实例，与 check_GaussDB_status.sh 同一套）
# ★ 2026-12-13 起默认改指【b 节点】（当前主库所在节点；原为 a 节点）：
#     csa .115 (csa-b) / com .112 (com-b) / his .124 (his-b) / smc .121 (smc-b)
#     plt .118 本就是 plt-b，未变
#   要临时回到 a 节点：--db "csa|10.11.139.114" 逐个别名覆盖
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

usage() { sed -n '3,/^# ====/p' "$0" | sed '$d' | sed 's/^#//; s/^ //' ; }

chk_name() {
    case "$1" in
        TS1) echo "表空间总览" ;;
        DF1) echo "数据文件清单" ;;
        TSM) echo "表空间ID映射" ;;
        TS0) echo "单位自检" ;;
        TS3) echo "schema占用汇总" ;;
        TS4) echo "Top30大户" ;;
        TS5) echo "表与索引合计" ;;
        TS6) echo "已用与段占用对账" ;;
        DF3) echo "数据文件路径归属" ;;
        DF4) echo "数据文件上限余量" ;;
        *)   echo "未知检查项" ;;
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
        --unit)
            [ $# -ge 2 ] || die "--unit 需要 auto|byte|page"
            case "$2" in auto|byte|page) TS_UNIT="$2" ;; *) die "--unit 只能是 auto|byte|page：'$2'" ;; esac
            shift 2 ;;
        -d|--date)
            [ $# -ge 2 ] || die "$1 需要日期参数（yyyyMMdd）"
            DDATE="$2"; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        --list)
            echo "常驻检查（随日报执行）："
            for c in $CHECK_LIGHT; do printf '  %-4s %s\n' "$c" "$(chk_name "$c")"; done
            echo ""
            echo "--deep 追加（手工排障，扫 ADM_SEGMENTS）："
            for c in $CHECK_DEEP; do printf '  %-4s %s\n' "$c" "$(chk_name "$c")"; done
            exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

[ -z "$TARGETS" ] && TARGETS="${GS_DB_TARGETS:-$DEFAULT_TARGETS}"

CHECKS="$CHECK_LIGHT"
[ "$DEEP" = "1" ] && CHECKS="$CHECKS $CHECK_DEEP"
read -r -a CK_ARR <<< "$CHECKS"
CHK_CNT="${#CK_ARR[@]}"

if [ -n "$ONLY" ]; then
    KEEP=""
    for t in $TARGETS; do
        a="${t%%|*}"
        case ",${ONLY}," in *",${a},"*) KEEP="${KEEP}${KEEP:+;}${t}" ;; esac
    done
    [ -n "$KEEP" ] || die "--only 指定的库不在目标列表里：${ONLY}"
    TARGETS="$KEEP"
    unset KEEP
fi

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
# 默认产物目录：${TASKDIR}/db_tablespace_status（TASKDIR 与 generateWSRReport.sh 同一套命名规则）
if [ -z "$OUT_DIR" ]; then
    TASKNAME="${TASKNAME:-A7_Zain_CRM_WSR_Report_${DDATE}00}"
    TASKDIR="${TASKDIR:-${SCRIPT_PATH}/${TASKNAME}}"
    OUT_DIR="${TASKDIR}/db_tablespace_status"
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
# 3. 检查项对应的 SQL
#    ⚠ 每个文件头部必须先发 SET：zsql 是 SQL*Plus 兼容模式，默认 LINESIZE=80
#      会把长行折断，解析端只认行首「检查项|」，折行后数据会静默丢掉。
#    ⚠ 每条语句在生成时压成「单行 + 分号」：行式/语句式执行都成立。
#    行格式：检查项|对象|指标|数值|说明
# ---------------------------------------------------------------------------
SQL_PREAMBLE='SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 32767
SET FEEDBACK OFF
SET TRIMSPOOL ON'

gen_sql() {
    case "$1" in

TS1) cat <<'SQL'
-- TS1 表空间总览：只取原始计数，MB/使用率/告警级别全部在本地算（单位未定，SQL 里不能先除）
SELECT 'TS1|' || NVL(TABLESPACE_NAME, '-') || '|RAW|' || NVL(TO_CHAR(TOTAL_SIZE), '-') || '|' ||
       'page_size=' || NVL(TO_CHAR(PAGE_SIZE), '-') ||
       ';used='    || NVL(TO_CHAR(USED_SIZE), '-') ||
       ';files='   || NVL(TO_CHAR(DATAFILE_COUNT), '-') ||
       ';status='  || NVL(STATUS, '-') ||
       ';contents='|| NVL(CONTENTS, '-')
  FROM ADM_TABLESPACES
 ORDER BY TABLESPACE_NAME;
SQL
    ;;


DF1) cat <<'SQL'
-- DF1 数据文件清单：表空间 + 序号 + 路径 + 大小，用于和表空间总量做关联与对账
-- ⚠ DV_DATA_FILES 的列名在不同版本上不完全一致（尤其序号列），这里按「从最可能到最保守」
--    依次尝试 4 种写法；本地只采纳「第一个真正返回数据」的那一组，其余自动丢弃，不会重复。
--    ATT1: 视图自带 TABLESPACE_NAME（最理想，不需要映射）
SELECT 'DF1|' || NVL(TABLESPACE_NAME, 'TS#' || NVL(TO_CHAR(TABLESPACE_ID), '-')) || '|ATT1|' || NVL(TO_CHAR(BYTES), '0') || '|seq=' || NVL(TO_CHAR(FILE_ID), '-') || ';file=' || REPLACE(NVL(FILE_NAME, '-'), '|', '/') || ';auto=' || NVL(AUTO_EXTEND, '-') || ';max=' || NVL(TO_CHAR(MAX_SIZE), '0') || ';status=' || NVL(STATUS, '-') FROM DV_DATA_FILES ORDER BY TABLESPACE_ID, FILE_ID;
-- ATT2: 只有 TABLESPACE_ID（名称靠 TSM 映射）
SELECT 'DF1|' || 'TS#' || NVL(TO_CHAR(TABLESPACE_ID), '-') || '|ATT2|' || NVL(TO_CHAR(BYTES), '0') || '|seq=' || NVL(TO_CHAR(FILE_ID), '-') || ';file=' || REPLACE(NVL(FILE_NAME, '-'), '|', '/') || ';auto=' || NVL(AUTO_EXTEND, '-') || ';max=' || NVL(TO_CHAR(MAX_SIZE), '0') || ';status=' || NVL(STATUS, '-') FROM DV_DATA_FILES ORDER BY TABLESPACE_ID, FILE_ID;
-- ATT3: 序号列叫 FILE_NO
SELECT 'DF1|' || 'TS#' || NVL(TO_CHAR(TABLESPACE_ID), '-') || '|ATT3|' || NVL(TO_CHAR(BYTES), '0') || '|seq=' || NVL(TO_CHAR(FILE_NO), '-') || ';file=' || REPLACE(NVL(FILE_NAME, '-'), '|', '/') || ';auto=' || NVL(AUTO_EXTEND, '-') || ';max=' || NVL(TO_CHAR(MAX_SIZE), '0') || ';status=' || NVL(STATUS, '-') FROM DV_DATA_FILES ORDER BY TABLESPACE_ID, FILE_NO;
-- ATT4: 序号列叫 ID
SELECT 'DF1|' || 'TS#' || NVL(TO_CHAR(TABLESPACE_ID), '-') || '|ATT4|' || NVL(TO_CHAR(BYTES), '0') || '|seq=' || NVL(TO_CHAR(ID), '-') || ';file=' || REPLACE(NVL(FILE_NAME, '-'), '|', '/') || ';auto=' || NVL(AUTO_EXTEND, '-') || ';max=' || NVL(TO_CHAR(MAX_SIZE), '0') || ';status=' || NVL(STATUS, '-') FROM DV_DATA_FILES ORDER BY TABLESPACE_ID, ID;
SQL
    ;;

TSM) cat <<'SQL'
-- TSM 表空间 ID → 名称映射：DV_DATA_FILES 只给 TABLESPACE_ID，用这张表翻译成名字
-- 三种写法依次尝试，本地取第一个有数据的；全都失败时数据文件按 TS#<id> 展示，不丢数据
SELECT 'TSM|' || NVL(TO_CHAR(TABLESPACE_ID), '-') || '|ATT1|' || NVL(TABLESPACE_NAME, '-') || '|ADM_TABLESPACES' FROM ADM_TABLESPACES;
SELECT 'TSM|' || NVL(TO_CHAR(ID), '-') || '|ATT2|' || NVL(NAME, '-') || '|DV_TABLESPACES' FROM DV_TABLESPACES;
SELECT 'TSM|' || NVL(TO_CHAR(ID), '-') || '|ATT3|' || NVL(NAME, '-') || '|ADM_TABLESPACES' FROM ADM_TABLESPACES;
SQL
    ;;

DF3) cat <<'SQL'
-- DF3 数据文件路径归属（deep）：按目录前缀分组，确认文件是否都落在同一挂载点
SELECT 'DF3|' || NVL(SUBSTR(FILE_NAME, 1, GREATEST(INSTR(FILE_NAME, '/', -1) - 1, 1)), '-') || '|FILES|' || TO_CHAR(COUNT(*)) || '|' || 'gb=' || NVL(TO_CHAR(ROUND(SUM(BYTES) / 1073741824, 2)), '-') FROM DV_DATA_FILES GROUP BY SUBSTR(FILE_NAME, 1, GREATEST(INSTR(FILE_NAME, '/', -1) - 1, 1)) ORDER BY COUNT(*) DESC LIMIT 20;
SQL
    ;;

DF4) cat <<'SQL'
-- DF4 数据文件上限余量（deep）：已到单文件上限且没开自动扩展的文件，下一笔写入就会报错
SELECT 'DF4|' || NVL(FILE_NAME, '-') || '|USED_PCT|' || NVL(TO_CHAR(ROUND(BYTES * 100 / GREATEST(MAX_SIZE, 1), 1)), '-') || '|' || 'bytes_gb=' || NVL(TO_CHAR(ROUND(BYTES / 1073741824, 2)), '-') || ';max_gb=' || NVL(TO_CHAR(ROUND(MAX_SIZE / 1073741824, 2)), '-') || ';auto=' || NVL(AUTO_EXTEND, '-') FROM DV_DATA_FILES WHERE MAX_SIZE > 0 AND AUTO_EXTEND IN ('N', 'NO') AND BYTES * 100 / MAX_SIZE >= 90 ORDER BY BYTES DESC LIMIT 30;
SQL
    ;;

TS0) cat <<'SQL'
-- TS0 单位自检：段字节总量。与「表空间已用之和」比一下就知道 TOTAL_SIZE 是字节还是页
--    ADM_SEGMENTS.BYTES 是字节、PAGES 是页数，BYTES_PER_PAGE 应约等于 8192
SELECT 'TS0|GLOBAL|SEG_BYTES|' || NVL(TO_CHAR(SUM(BYTES)), '-') || '|' ||
       'pages=' || NVL(TO_CHAR(SUM(PAGES)), '-') ||
       ';segs='  || NVL(TO_CHAR(COUNT(*)), '-') ||
       ';bytes_per_page=' || NVL(TO_CHAR(ROUND(SUM(BYTES) / NULLIF(SUM(PAGES), 0))), '-')
  FROM ADM_SEGMENTS;
SQL
    ;;

TS3) cat <<'SQL'
-- TS3 按 schema 汇总占用（扫 ADM_SEGMENTS，慢）
SELECT 'TS3|' || NVL(OWNER, '-') || '|SIZE_MB|' || NVL(TO_CHAR(ROUND(SUM(BYTES) / 1048576, 1)), '-') || '|' ||
       'segs=' || NVL(TO_CHAR(COUNT(*)), '-')
  FROM ADM_SEGMENTS
 GROUP BY OWNER
 ORDER BY SUM(BYTES) DESC
 LIMIT 30;
SQL
    ;;

TS4) cat <<'SQL'
-- TS4 Top30 大户（表/索引分开看，定位谁把表空间吃掉了）
SELECT 'TS4|' || NVL(OWNER, '-') || '.' || NVL(TABLE_NAME, '-') || '|SIZE_MB|' ||
       NVL(TO_CHAR(ROUND(SUM(BYTES) / 1048576, 1)), '-') || '|' ||
       'type=' || NVL(SEGMENT_TYPE, '-') ||
       ';ts='  || NVL(TABLESPACE_NAME, '-')
  FROM ADM_SEGMENTS
 WHERE SEGMENT_TYPE IN ('TABLE', 'INDEX')
 GROUP BY OWNER, TABLE_NAME, SEGMENT_TYPE, TABLESPACE_NAME
 ORDER BY SUM(BYTES) DESC
 LIMIT 30;
SQL
    ;;

TS5) cat <<'SQL'
-- TS5 单表「数据 + 索引」合计：INDEX_MB/TABLE_MB > 0.5 说明索引可能建多了
SELECT 'TS5|' || NVL(OWNER, '-') || '.' || NVL(TABLE_NAME, '-') || '|IDX_RATIO|' ||
       NVL(TO_CHAR(ROUND(SUM(CASE WHEN SEGMENT_TYPE = 'INDEX' THEN BYTES ELSE 0 END) /
                          GREATEST(SUM(CASE WHEN SEGMENT_TYPE = 'TABLE' THEN BYTES ELSE 0 END), 1), 2)), '-') || '|' ||
       'table_mb=' || NVL(TO_CHAR(ROUND(SUM(CASE WHEN SEGMENT_TYPE = 'TABLE' THEN BYTES ELSE 0 END) / 1048576, 1)), '-') ||
       ';index_mb=' || NVL(TO_CHAR(ROUND(SUM(CASE WHEN SEGMENT_TYPE = 'INDEX' THEN BYTES ELSE 0 END) / 1048576, 1)), '-')
  FROM ADM_SEGMENTS
 WHERE SEGMENT_TYPE IN ('TABLE', 'INDEX')
 GROUP BY OWNER, TABLE_NAME
 ORDER BY SUM(BYTES) DESC
 LIMIT 30;
SQL
    ;;

TS6) cat <<'SQL'
-- TS6 对账：表空间已用 vs 段实际占用（差额 = 碎片/未回收，占 20% 以上建议 SHRINK SPACE）
--    同样只出原始值，单位换算在本地做（和 TS1 用同一套判定）
SELECT 'TS6|' || NVL(T.TABLESPACE_NAME, '-') || '|RAW|' || NVL(TO_CHAR(T.USED_SIZE), '-') || '|' ||
       NVL(TO_CHAR(S.SEG_BYTES), '0')
  FROM ADM_TABLESPACES T
  LEFT JOIN (SELECT TABLESPACE_NAME, SUM(BYTES) AS SEG_BYTES
               FROM ADM_SEGMENTS
              GROUP BY TABLESPACE_NAME) S
    ON S.TABLESPACE_NAME = T.TABLESPACE_NAME
 ORDER BY T.TABLESPACE_NAME;
SQL
    ;;

    *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# 4. 远端执行：上传 SQL → 逐条 zsql → 回传标记流（与 check_GaussDB_status.sh 同一套）
# ---------------------------------------------------------------------------
WORK="$(mktemp -d "/tmp/gsts.XXXXXX")" || die "无法创建临时目录"
trap 'rm -rf "$WORK"' EXIT INT TERM

SQL_CNT=0
for c in $CHECKS; do
    if ! SQLTXT="$(gen_sql "$c" 2>/dev/null)" || [ -z "$SQLTXT" ]; then
        warn "检查项 ${c} 未定义 SQL，已跳过"
        continue
    fi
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

cat > "${WORK}/runner.sh" <<'RUNNER'
set -u
cd "$RDIR" || exit 9
trap 'cd /tmp; rm -rf "$RDIR" 2>/dev/null' EXIT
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

run_one_db() {
    local alias="$1" ip="$2" rdir

    if ! ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" true >/dev/null 2>&1; then
        err "    [${alias}] ssh 不通：${SSH_USER}@${ip}"
        printf 'FATAL|%s|ssh不通|%s\n' "${alias}" "ssh 互信不通，请先 ssh-copy-id"
        return 1
    fi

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

    local conn="" cand out
    local IFS_SAVE="$IFS"
    local -a _CANDS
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
    local conn_send="${conn//\'/}"
    if [ -z "$conn" ]; then
        err "    [${alias}] zsql 登录失败（SYSDBA 两种写法均不通）"
        printf 'FATAL|%s|登录失败|%s\n' "${alias}" "zsql / as SYSDBA 登录失败：$(printf '%s' "$out" | head -1)"
        return 1
    fi

    rdir="/tmp/gsts_${alias}_$$"
    if ! tar cf - -C "$WORK" . 2>/dev/null \
        | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
          "rm -rf '${rdir}'; mkdir -p '${rdir}' && tar xf - -C '${rdir}'" 2>/dev/null; then
        err "    [${alias}] SQL 包上传失败"
        printf 'FATAL|%s|上传失败|%s\n' "${alias}" "SQL 包上传失败：${rdir}"
        return 1
    fi

    local to=""
    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" 'command -v timeout >/dev/null 2>&1' 2>/dev/null \
        && to="timeout"

    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
        "RDIR='${rdir}' ZSQL='${rzsql}' CONN=\"${conn_send}\" QT='${QUERY_TIMEOUT}' TO='${to}' bash -s" \
        < "${WORK}/runner.sh" 2>&1 | tr -d '\r'

    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" "rm -rf '${rdir}'" >/dev/null 2>&1 || true
    return 0
}

# ---------------------------------------------------------------------------
# 5. 解析：标记流 → 长表明细（与 check_GaussDB_status.sh 一致）
# ---------------------------------------------------------------------------
parse_stream() {
    local alias="$1" file="$2" out="$3"
    awk -v alias="$alias" -v rawdir="$RAW_DIR" -v out="$out" '
        function flush_block(   i) {
            if (cur == "") return
            if (ndata == 0) {
                if (errline != "") {
                    printf "%s\t%s\t-\tCOLLECT\tFAIL\t%s\n", alias, cur, errline >> out
                } else {
                    printf "%s\t%s\t-\tNONE\t无记录\t本次查询未返回数据行\n", alias, cur >> out
                }
            }
            if (ndata == 0) {
                f = rawdir "/" alias "_" cur ".txt"
                for (i = 1; i <= nbuf; i++) print buf[i] > f
                close(f)
            }
            cur = ""; ndata = 0; errline = ""; nbuf = 0
        }
        BEGIN { cur = ""; ndata = 0; nbuf = 0; errline = "" }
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
# 6. 判定：原始值 → 单位换算 → 使用率/级别/建议
#    —— 单位判定与 MB 换算都在这里做，SQL 只负责取原始数字
# ---------------------------------------------------------------------------
judge() {
    local in_tsv="$1" out_tsv="$2"
    awk -F'\t' -v OFS='\t' \
        -v notice_pct="$TS_NOTICE_PCT" -v warn_pct="$TS_WARN_PCT" -v crit_pct="$TS_CRIT_PCT" \
        -v small_cap="$TS_SMALL_CAP_MB" -v unit_force="$TS_UNIT" -v chk_list="$CHECKS" '
        BEGIN {
            nk = split(chk_list, ka, " "); for (i = 1; i <= nk; i++) KNOWN[ka[i]] = 1
        }
        function num(s) { return (s ~ /^-?[0-9]+(\.[0-9]+)?$/) ? s + 0 : -1 }
        function kv(detail, key,   n, a, i, v) {
            n = split(detail, a, ";")
            for (i = 1; i <= n; i++) if (index(a[i], key "=") == 1) {
                v = substr(a[i], length(key) + 2)
                sub(/ MB$/, "", v)
                return v
            }
            return ""
        }
        function mb(v, factor) { return v * factor / 1048576 }
        function emit(a, c, s, m, v, d, l, g) { print a, c, s, m, v, d, l, g }
        { rows[NR] = $0; n = NR }

        END {
            # ===== 第 1 遍：汇总原始值，并确定 DF1 / TSM 采用第几组尝试 =====
            for (i = 1; i <= n; i++) {
                if (length(rows[i]) == 0) continue
                split(rows[i], f, "\t")
                a = f[1]; c = f[2]; s = f[3]; m = f[4]; v = f[5]; d = f[6]
                if (c == "TS0" && m == "SEG_BYTES") { seg[a] = num(v) }
                else if (c == "TS1" && m == "RAW") {
                    sumused[a] += num(kv(d, "used"))
                    psmap[a "|" s] = kv(d, "page_size")
                    tmap[a "|" s]  = num(v)
                    tstype[a "|" s] = kv(d, "contents")
                }
                else if (c == "DF1" && m ~ /^ATT[0-9]+$/) { if (dfa[a] == "" || m < dfa[a]) dfa[a] = m }
                else if (c == "TSM" && m ~ /^ATT[0-9]+$/) { if (tsa[a] == "" || m < tsa[a]) tsa[a] = m }
            }

            # ===== 第 2 遍：TSM → 表空间 ID:名称 映射 =====
            for (i = 1; i <= n; i++) {
                split(rows[i], f, "\t")
                if (f[2] == "TSM" && f[4] == tsa[f[1]] && f[5] != "") tsmap[f[1] "|" f[3]] = f[5]
            }

            # ===== 第 3 遍：数据文件（只取第一个真正有数据的尝试，避免多组重复） =====
            nfd = 0
            for (i = 1; i <= n; i++) {
                split(rows[i], f, "\t")
                a = f[1]; c = f[2]; s = f[3]; m = f[4]; v = f[5]; d = f[6]
                if (c != "DF1" || m != dfa[a]) continue
                key = s
                if (index(key, "TS#") == 1) {
                    id = substr(key, 4)
                    if ((a "|" id) in tsmap) key = tsmap[a "|" id]
                }
                byt = num(v); if (byt < 0) byt = 0
                dfsum[a "|" key] += byt
                dfcnt[a "|" key]++
                nfd++
                df_a[nfd] = a;      df_ts[nfd] = key;   df_seq[nfd] = kv(d, "seq")
                df_byt[nfd] = byt;  df_file[nfd] = kv(d, "file")
                df_auto[nfd] = kv(d, "auto"); df_max[nfd] = num(kv(d, "max")); df_st[nfd] = kv(d, "status")
            }

            # ===== 单位判定：Σ已用 ÷ Σ段字节（≈1 字节 / ≈1/8192 页） =====
            for (a in sumused) {
                u[a] = "byte"; basis[a] = "无段数据，按字节处理（未校验）"
                if (unit_force == "page")      { u[a] = "page"; basis[a] = "命令行 --unit page 强制" }
                else if (unit_force == "byte") { u[a] = "byte"; basis[a] = "命令行 --unit byte 强制" }
                else if ((a in seg) && seg[a] > 0 && sumused[a] > 0) {
                    r = sumused[a] / seg[a]
                    if (r < 0.05) { u[a] = "page"; basis[a] = sprintf("已用/段字节=%.5f ≈1/8192", r) }
                    else          { u[a] = "byte"; basis[a] = sprintf("已用/段字节=%.5f ≈1", r) }
                }
            }

            # ===== 单位二次交叉校验：Σ数据文件字节 vs Σ(表空间总量 × 单位因子) =====
            for (k in dfsum) { split(k, p, "|"); dfall[p[1]] += dfsum[k] }
            for (a in dfall) {
                totb = 0
                for (k in tmap) {
                    split(k, p, "|")
                    if (p[1] != a) continue
                    fac = (u[a] == "page") ? (num(psmap[k]) > 0 ? num(psmap[k]) : 8192) : 1
                    totb += tmap[k] * fac
                }
                if (totb <= 0) continue
                rr = dfall[a] / totb
                # 只用来抓「单位判错」（量级差 8192 倍），因此用宽区间：
                # 文件清单可能不含 temp/undo 或受权限限制而不完整，收紧会误报
                if (rr >= 0.5 && rr <= 2.0) {
                    uchk[a] = sprintf("一致（文件合计/表空间总量=%.3f），单位 %s 得到数据文件二次印证", rr, u[a])
                } else {
                    uchk[a] = sprintf("不一致（文件合计/表空间总量=%.3f），单位可能判错，建议核对或 --unit 反向重试", rr)
                    ualt[a] = 1
                }
            }

            # ===== 第 4 遍：逐行判级别 =====
            for (i = 1; i <= n; i++) {
                if (length(rows[i]) == 0) continue
                split(rows[i], f, "\t")
                a = f[1]; c = f[2]; s = f[3]; m = f[4]; v = f[5]; d = f[6]
                # 只认本脚本的检查项（采集失败行 metric=COLLECT 例外）
                if (!(c in KNOWN) && m != "COLLECT") continue
                lvl = "INFO"; sug = ""

                if (m == "COLLECT") { m = "采集"; v = "未取到数据"; lvl = "UNKNOWN"; sug = "该项未取到数据：" d }

                else if (c == "TS1" && m == "RAW") {
                    ps = kv(d, "page_size"); uu = kv(d, "used"); fs = kv(d, "files")
                    st = kv(d, "status"); ct = kv(d, "contents")
                    factor = (u[a] == "page") ? num(ps) : 1
                    if (factor <= 0) factor = 1
                    total_mb = mb(num(v), factor)
                    used_mb  = mb(num(uu), factor)
                    free_mb  = total_mb - used_mb
                    pct = (total_mb > 0) ? used_mb * 100 / total_mb : 0
                    # ★ 先按报告显示精度（2 位小数）取整，再判档：
                    #   否则 79.9999% 会显示成「80.00%」却仍判正常，出现「显示即矛盾」的观感
                    pct = sprintf("%.2f", pct) + 0
                    # 容量同理按 0.1 MB 取整，避免 1024.04 MB 显示成 1024.0 却判「非小容量」
                    cap_r = sprintf("%.1f", total_mb) + 0
                    is_small = (small_cap > 0 && cap_r <= small_cap + 0)

                    # 判定链从「严重」到「正常」单向下降，只此一处出级别：
                    #   ① pct ≥ 95%                    → 严重(红)
                    #   ② pct ≥ 85%                    → 告警(橙)
                    #   ③ 容量 ≤1024 MB 且 pct ≥ 80%   → 告警(橙)（小表空间看百分比会失真，按容量兜底）
                    #   ④ pct ≥ 80%                    → 关注(黄)
                    #   ⑤ 其余                          → 正常
                    if (pct >= crit_pct) {
                        lvl = "CRIT"
                        sug = "使用率 " sprintf("%.2f", pct) "%，已达严重线 " crit_pct "%，立即扩容或清理历史数据"
                    } else if (pct >= warn_pct) {
                        lvl = "WARN"
                        sug = "使用率 " sprintf("%.2f", pct) "%，已达告警线 " warn_pct "%，安排扩容或数据清理"
                        if (is_small) sug = sug "（容量仅 " sprintf("%.0f MB", total_mb) "，余量有限）"
                    } else if (is_small && pct >= notice_pct) {
                        lvl = "WARN"
                        sug = "容量仅 " sprintf("%.0f MB", total_mb) "（小表空间 ≤ " int(small_cap) " MB 且 ≥ " notice_pct "%，见底快），使用率已达 " sprintf("%.2f", pct) "%，尽快扩容"
                    } else if (pct >= notice_pct) {
                        lvl = "NOTICE"
                        sug = "使用率 " sprintf("%.2f", pct) "%，进入关注区间，留意增长趋势"
                    } else {
                        lvl = "OK"; sug = ""
                    }
                    m = "USED_PCT"; v = sprintf("%.2f", pct)
                    d = sprintf("total=%s MB;used=%s MB;free=%s MB;files=%s;type=%s;status=%s", \
                                sprintf("%.1f", total_mb), sprintf("%.1f", used_mb), sprintf("%.1f", free_mb), fs, ct, st)
                    if (!(a in tight) || pct > tight[a] || (pct == tight[a] && free_mb < tightfree[a])) {
                        tight[a] = pct; tightname[a] = s; tightfree[a] = free_mb
                    }
                    tscount[a]++
                }
                else if (c == "TS3" && m == "SIZE_MB") { lvl = "INFO" }
                else if (c == "TS4" && m == "SIZE_MB") { lvl = "INFO" }
                else if (c == "DF3" && m == "FILES")   { lvl = "INFO" }
                else if (c == "DF4" && m == "USED_PCT") {
                    x = num(v)
                    if (x >= 98) { lvl = "CRIT"; sug = "数据文件已达上限且未开自动扩展，下一次写入会报错" }
                    else         { lvl = "WARN"; sug = "数据文件接近上限且未开自动扩展，尽快扩容" }
                }
                else if (c == "TS5" && m == "IDX_RATIO") {
                    x = num(v)
                    if (x >= 0.5) { lvl = "WARN"; sug = "索引占用/数据占用 >= 0.5，检查是否建多了索引" } else lvl = "OK"
                }
                else if (c == "TS6" && m == "RAW") {
                    ps = psmap[a "|" s]
                    factor = (u[a] == "page") ? (num(ps) > 0 ? num(ps) : 8192) : 1
                    used_mb = mb(num(v), factor)
                    seg_mb  = mb(num(d), 1)
                    gap_mb  = used_mb - seg_mb
                    gap_pct = (used_mb > 0) ? gap_mb * 100 / used_mb : 0
                    if (used_mb > 0 && gap_pct > 20) { lvl = "WARN"; sug = "已用比段占用多 20% 以上，有碎片，建议 SHRINK SPACE + 重建索引" }
                    else lvl = "OK"
                    m = "GAP_MB"; v = sprintf("%.1f", gap_mb)
                    d = sprintf("used=%s MB;seg=%s MB;gap=%.1f%%", sprintf("%.1f", used_mb), sprintf("%.1f", seg_mb), gap_pct)
                }
                # 数据文件原始行不直接输出（下面统一按「第 3 遍」的结果出）
                else if (c == "DF1" || c == "TSM") { continue }

                emit(a, c, s, m, v, d, lvl, sug)
            }

            # ===== 数据文件明细：一行一个文件，已关联到表空间名 =====
            for (j = 1; j <= nfd; j++) {
                size_mb = df_byt[j] / 1048576
                lvl = "INFO"; sug = ""
                # temp/undo 一般是预分配的定长文件，到上限属设计如此，不参与「接近上限」告警
                if (df_max[j] > 0 && df_auto[j] ~ /^N/ && toupper(tstype[df_a[j] "|" df_ts[j]]) !~ /TEMP|UNDO/) {
                    r = df_byt[j] * 100 / df_max[j]
                    if (r >= 98)      { lvl = "CRIT"; sug = "已达单文件上限且未开自动扩展，扩容后才能继续写入" }
                    else if (r >= 90) { lvl = "WARN"; sug = "接近单文件上限且未开自动扩展，建议扩容" }
                }
                printf "%s\tDF1\t%s\tSIZE_MB\t%.1f\tpath=%s;seq=%s;auto=%s;max_gb=%s;status=%s%s\t%s\t%s\n", \
                       df_a[j], df_ts[j], size_mb, df_file[j], df_seq[j], df_auto[j], \
                       (df_max[j] > 0 ? sprintf("%.2f", df_max[j] / 1073741824) : "-"), df_st[j], \
                       (dfcnt[df_a[j] "|" df_ts[j]] > 1 ? ";note=该表空间共 " dfcnt[df_a[j] "|" df_ts[j]] " 个文件" : ""), \
                       lvl, sug
            }

            # ===== 数据文件按表空间汇总（一行一个表空间：文件数 + 合计大小 + 路径清单）=====
            for (j = 1; j <= nfd; j++) {
                k2 = df_a[j] "|" df_ts[j]
                dfpaths[k2] = (dfpaths[k2] == "" ? df_file[j] : dfpaths[k2] ", " df_file[j])
            }
            for (k in dfsum) {
                split(k, p, "|")
                printf "%s\tDF2\t%s\tTOTAL_MB\t%.1f\tfiles=%d;paths=%s\tINFO\t按表空间汇总\n", \
                       p[1], p[2], dfsum[k] / 1048576, dfcnt[k], dfpaths[k]
            }

            # ===== 每库「最紧的表空间」摘要行（供邮件绿字与报告用） =====
            for (a in tscount) {
                printf "%s\tTS9\t%s\tTIGHTEST_PCT\t%.2f\ttablespaces=%d;free=%.1f MB\tINFO\t本次最紧的表空间\n", \
                       a, tightname[a], tight[a], tscount[a], tightfree[a]
            }
            # ===== 单位判定结论 + 数据文件交叉校验 =====
            for (a in u) {
                printf "%s\tTS0\tGLOBAL\tUNIT\t%s\t%s;seg_bytes=%s;sum_used=%s\tINFO\t单位判定依据\n", \
                       a, u[a], basis[a], (a in seg ? seg[a] : "-"), (a in sumused ? sumused[a] : "-")
            }
            for (a in uchk) {
                printf "%s\tDF9\tGLOBAL\tUNIT_CHECK\t%s\t%s\t%s\t数据文件与表空间总量的二次校验\n", \
                       a, (a in ualt ? "不一致" : "一致"), uchk[a], (a in ualt ? "WARN" : "INFO")
            }
        }
    ' "$in_tsv" > "$out_tsv"
}

# ---------------------------------------------------------------------------
# 7. 主流程
# ---------------------------------------------------------------------------
hr
info "GaussDB 表空间巡检开始"
info "  实例    : ${#ALIAS_ARR[@]} 个（$(IFS=,; echo "${ALIAS_ARR[*]}")）"
info "  检查项  : ${CHK_CNT} 个（$( [ "$DEEP" = "1" ] && echo "常驻 + deep" || echo "仅常驻" )）"
info "  阈值    : ≥${TS_NOTICE_PCT}% 关注(黄) / ${WARN_DESC} 告警(橙) / ≥${TS_CRIT_PCT}% 严重(红)"
info "  单位    : ${TS_UNIT}（auto=用段字节总量反推）"
info "  产物目录: ${STATUS_DIR}"
[ "$DRY_RUN" = "1" ] && warn "DRY-RUN：只打印命令，不连库"
hr

ALL_TSV="${STATUS_DIR}/db_tablespace_status_all.tsv"
: > "$ALL_TSV"
FATAL_TSV="${WORK}/fatal.tsv"
: > "$FATAL_TSV"
DB_FAIL=0

for i in "${!ALIAS_ARR[@]}"; do
    A="${ALIAS_ARR[$i]}"; IP="${IP_ARR[$i]}"
    RAW="${WORK}/${A}.raw"
    INFO_TSV="${WORK}/${A}.info.tsv"
    : > "$INFO_TSV"

    T0=$(date +%s)
    info ">>> [${A}] ${IP} 开始采集（${CHK_CNT} 项）"

    if [ "$DRY_RUN" = "1" ]; then
        info "    DRY-RUN: ssh ${SSH_USER}@${IP} \"RDIR=/tmp/gsts_${A} ZSQL=${ZSQL_BIN} CONN='/ as SYSDBA' bash -s\" < runner.sh"
        DB_FAIL=$((DB_FAIL + 1))
        printf 'FATAL|%s|DRY-RUN|未实际采集\n' "$A" >> "$FATAL_TSV"
        for c in $CHECKS; do printf '%s\t%s\t-\tCOLLECT\tSKIP\tDRY-RUN\n' "$A" "$c" >> "$INFO_TSV"; done
        cat "$INFO_TSV" >> "$ALL_TSV"; echo "" >> "$ALL_TSV"
        continue
    fi

    run_one_db "$A" "$IP" > "$RAW" 2>&1
    RC_DB=$?
    T1=$(date +%s); COST=$((T1 - T0))

    grep -E '^FATAL\|' "$RAW" 2>/dev/null | while IFS='|' read -r _ fa fk fd; do
        printf '%s\t%s\t%s\n' "$fa" "$fk" "$fd" >> "$FATAL_TSV"
    done

    parse_stream "$A" "$RAW" "$INFO_TSV"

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

FINAL_TSV="${WORK}/final.tsv"
: > "$FINAL_TSV"
if [ -s "$FATAL_TSV" ]; then
    while IFS=$'\t' read -r fa fk fd; do
        printf '%s\t%s\t-\tCOLLECT\t-\t%s\n' "$fa" "$fk" "$fd" >> "$ALL_TSV"
    done < "$FATAL_TSV"
fi

judge "$ALL_TSV" "$FINAL_TSV"

for A in "${ALIAS_ARR[@]}"; do
    awk -F'\t' -v a="$A" '$1 == a' "$FINAL_TSV" > "${STATUS_DIR}/db_tablespace_status_${A}.tsv"
done
cp -f "$FINAL_TSV" "${STATUS_DIR}/db_tablespace_status_all.tsv" 2>/dev/null || true

CNT_TOTAL=$(wc -l < "$FINAL_TSV" 2>/dev/null | tr -d ' ')
CNT_CRIT=$(awk -F'\t' '$7 == "CRIT"'    "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
CNT_NOTICE=$(awk -F'\t' '$7 == "NOTICE"' "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
CNT_WARN=$(awk -F'\t' '$7 == "WARN"'    "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
CNT_UNK=$(awk  -F'\t' '$7 == "UNKNOWN"' "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
CNT_OK=$(awk   -F'\t' '$7 == "OK"'      "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
TS_N=$(awk     -F'\t' '$2 == "TS1" && $4 == "USED_PCT"' "$FINAL_TSV" 2>/dev/null | wc -l | tr -d ' ')
INST_BAD=$(awk -F'\t' '($7 == "CRIT" || $7 == "WARN" || $7 == "NOTICE" || $7 == "UNKNOWN") {bad[$1] = 1} END {print length(bad) + 0}' "$FINAL_TSV")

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
TABLESPACES=${TS_N:-0}
ROWS=${CNT_TOTAL:-0}
OK=${CNT_OK:-0}
NOTICE=${CNT_NOTICE:-0}
WARN=${CNT_WARN:-0}
CRIT=${CNT_CRIT:-0}
UNKNOWN=${CNT_UNK:-0}
STATUS_RC=${STATUS_RC}
EOF

# --- 邮件片段：有告警出表格，无告警出一行绿字（带最紧的表空间）---
EMAIL_FRAG="${STATUS_DIR}/db_tablespace_status_email.html"
{
    printf '<div style="margin-top:12px;padding-top:10px;border-top:1px dashed #e6e8eb;">\n'
    printf '<div style="font-size:13px;font-weight:bold;color:#12395c;margin-bottom:8px;">表空间容量</div>\n'
    if [ "${CNT_CRIT:-0}" -eq 0 ] && [ "${CNT_WARN:-0}" -eq 0 ] && [ "${CNT_NOTICE:-0}" -eq 0 ] && [ "${CNT_UNK:-0}" -eq 0 ]; then
        printf '<div style="background:#eef8f1;color:#1a7f37;padding:9px 12px;border-radius:4px;">'
        awk -F'\t' -v ts_total="${TS_N:-0}" '
            function human(mb) {
                return (mb >= 1024) ? sprintf("%.1f GB", mb / 1024) : sprintf("%.0f MB", mb)
            }
            $2 == "TS9" {
                n++
                if (best == "" || $5 + 0 > bestpct) {
                    best = $1 " " $3; bestpct = $5 + 0
                    f = $6; sub(/.*free=/, "", f); sub(/ MB.*$/, "", f)
                    bestfree = f + 0
                }
            }
            END {
                if (n > 0) printf "%d 个实例共 %s 个表空间，无告警；最紧 %s（使用率 %.1f%%，剩余 %s）", n, ts_total, best, bestpct, human(bestfree)
                else       printf "%s 个表空间，无告警", ts_total
            }
        ' "$FINAL_TSV" 2>/dev/null
        printf '</div>\n'
    else
        printf '<div style="background:#fdf6ec;color:#8a5a00;padding:9px 12px;border-radius:4px;margin-bottom:8px;">'
        printf '%s 个表空间，共 %s 项需关注：<b style="color:#c62828">严重 %s（红）</b> / <b style="color:#b26a00">告警 %s（橙）</b> / <b style="color:#8a6d00">关注 %s（黄）</b> / 未采集 %s' \
            "${TS_N:-0}" "$((CNT_CRIT + CNT_WARN + CNT_NOTICE + CNT_UNK))" \
            "${CNT_CRIT:-0}" "${CNT_WARN:-0}" "${CNT_NOTICE:-0}" "${CNT_UNK:-0}"
        printf '<div style="font-size:11px;color:#8a5a00;margin-top:4px;">阈值：≥%s%% 关注(黄) · %s 告警(橙) · ≥%s%% 严重(红)</div>\n' \
            "$TS_NOTICE_PCT" "$WARN_DESC" "$TS_CRIT_PCT"
        printf '</div>\n'
        printf '<table role="presentation" width="100%%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;table-layout:fixed;">\n'
        printf '<tr style="background:#f0f3f7;">'
        printf '<th align="left" style="width:8%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">实例</th>'
        printf '<th align="left" style="width:24%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">表空间</th>'
        printf '<th align="right" style="width:11%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;white-space:nowrap;">使用率</th>'
        printf '<th align="right" style="width:14%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;white-space:nowrap;">剩余</th>'
        printf '<th align="center" style="width:9%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">结论</th>'
        printf '<th align="left" style="width:34%%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">建议</th>'
        printf '</tr>\n'
        awk -F'\t' '
            function free_of(d,   n, a, i) {
                n = split(d, a, ";")
                for (i = 1; i <= n; i++) if (index(a[i], "free=") == 1) return substr(a[i], 6)
                return "-"
            }
            $2 == "TS1" && $4 == "USED_PCT" && ($7 == "CRIT" || $7 == "WARN" || $7 == "NOTICE") {
                if ($7 == "CRIT")        { col = "#c62828"; txt = "严重"; bg = "#fdf0f0" }
                else if ($7 == "WARN")   { col = "#b26a00"; txt = "告警"; bg = "#fff6e9" }
                else                     { col = "#8a6d00"; txt = "关注"; bg = "#fffbe6" }
                printf "<tr style=\"background:%s\"><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;font-weight:bold;color:#222\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#444\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;text-align:right;color:#222;white-space:nowrap\">%s%%</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;text-align:right;color:#222;white-space:nowrap\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;text-align:center;color:%s;font-weight:bold\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#555\">%s</td></tr>\n", bg, $1, $3, $5, free_of($6), col, txt, $8
            }
        ' "$FINAL_TSV"
        printf '</table>\n'
        # 采集失败（连不上/没权限）时表格里不会有表空间行，这里单独说明，避免看起来「什么都没查到」
        if [ "${CNT_UNK:-0}" -gt 0 ]; then
            printf '<div style="font-size:11.5px;color:#a12020;margin-top:6px;">另有 %s 项未采集（ssh/zsql/权限），详见附件报告。</div>\n' "$CNT_UNK"
        fi
    fi
    # redo / 归档一句话摘要（无告警也照常出，属于常驻观测项）
    printf '<div style="font-size:11.5px;color:#4a5568;margin-top:8px;">redo 日志与归档见巡检报告 <code>check_GaussDB_status</code> 的「redo 日志与归档」一节。</div>\n'
    printf '<div style="font-size:11.5px;color:#888;margin-top:6px;">明细见附件 <code>db_tablespace_status/db_tablespace_status_%s.html</code>，机读明细 <code>db_tablespace_status_all.tsv</code>。</div>\n' "$DDATE"
    printf '</div>\n'
} > "$EMAIL_FRAG"

# --- 人读报告 ---
HTML="${STATUS_DIR}/db_tablespace_status_${DDATE}.html"
UNIT_DESC="$(awk -F'\t' '$2 == "TS0" && $4 == "UNIT" {printf "%s=%s(%s) ", $1, $5, $6}' "$FINAL_TSV" 2>/dev/null)"
if [ "$SMALL_ON" = "1" ]; then
    SMALL_NOTE_HTML="    <div>· <b>「容量 ≤${TS_SMALL_CAP_MB} MB」为什么按总容量而不是剩余</b>：小表空间扩容余量本就有限，百分比到 ${TS_NOTICE_PCT}% 时剩余可能只有几十 MB；反之 1 GB 的空表空间剩余 1024 MB 却毫无风险。所以用「容量 + 使用率」两个条件同时成立才判橙。容量按显示精度（0.1 MB）取整后比较，避免 1024.04 MB 显示成 1024.0 却被判「非小容量」。想把该规则关掉，设 <code>TS_SMALL_CAP_MB=0</code>。</div>"
else
    SMALL_NOTE_HTML=""
fi

{
cat <<EOF
<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="UTF-8">
<title>GaussDB 表空间巡检 ${DDATE}</title></head>
<body style="margin:0;padding:0;background:#f4f5f7;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f5f7;padding:24px 0;">
<tr><td align="center">
<table role="presentation" width="960" cellpadding="0" cellspacing="0" style="background:#ffffff;border:1px solid #e3e5e8;border-radius:6px;font-family:'Microsoft YaHei',Arial,sans-serif;font-size:13px;color:#333;">
  <tr><td style="background:#12395c;padding:18px 24px;border-radius:6px 6px 0 0;">
    <div style="color:#ffffff;font-size:18px;font-weight:bold;">A7 ZAIN CRM &nbsp;|&nbsp; GaussDB 表空间巡检</div>
    <div style="color:#bcd0e4;font-size:12px;margin-top:6px;">容量 · 使用率 · 剩余空间 · 碎片对账 &nbsp;·&nbsp; ${DDATE}</div>
  </td></tr>
EOF

if [ "$STATUS_RC" = "0" ]; then
    BAN_BG="#eef8f1"; BAN_TX="#1a7f37"
    BAN="全部 ${#ALIAS_ARR[@]} 个实例、${TS_N:-0} 个表空间均正常（均低于 ${TS_NOTICE_PCT}% 关注线）"
else
    BAN_BG="#fdf6ec"; BAN_TX="#8a5a00"
    BAN="严重 ${CNT_CRIT:-0}（红） / 告警 ${CNT_WARN:-0}（橙） / 关注 ${CNT_NOTICE:-0}（黄） / 未采集 ${CNT_UNK:-0}（共 ${TS_N:-0} 个表空间）"
fi
cat <<EOF
  <tr><td style="padding:18px 24px 6px 24px;">
    <div style="background:${BAN_BG};color:${BAN_TX};padding:10px 14px;border-radius:4px;font-weight:bold;">${BAN}</div>
  </td></tr>
  <tr><td style="padding:10px 24px 0 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="font-size:12px;color:#555;">
      <tr>
        <td style="padding:3px 0;">巡检时间：<b style="color:#222">$(date '+%Y-%m-%d %H:%M:%S')</b></td>
        <td style="padding:3px 0;">检查项：<b style="color:#222">$(for c in $CHECKS; do printf '%s %s、' "$c" "$(chk_name "$c")"; done | sed 's/、$//')</b></td>
      </tr>
      <tr>
        <td style="padding:3px 0;">告警阈值：<b style="color:#8a6d00">≥${TS_NOTICE_PCT}% 关注(黄)</b> · <b style="color:#b26a00">${WARN_DESC} 告警(橙)</b> · <b style="color:#c62828">≥${TS_CRIT_PCT}% 严重(红)</b></td>
        <td style="padding:3px 0;">单位判定：<b style="color:#222">${TS_UNIT}</b></td>
      </tr>
    </table>
  </td></tr>

  <tr><td style="padding:16px 24px 0 24px;">
    <div style="font-size:14px;font-weight:bold;color:#12395c;border-left:3px solid #12395c;padding-left:8px;margin-bottom:8px;">一、需要关注的表空间</div>
EOF
if [ "$((CNT_CRIT + CNT_WARN + CNT_NOTICE + CNT_UNK))" -eq 0 ]; then
    echo '    <div style="padding:10px 12px;background:#eef8f1;color:#1a7f37;border-radius:4px;">无告警项，所有表空间使用率均在阈值内。</div>'
else
    echo '    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;table-layout:fixed;">'
    echo '      <tr style="background:#f0f3f7;">'
    echo '        <th align="left" style="width:8%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">实例</th>'
    echo '        <th align="left" style="width:24%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">表空间</th>'
    echo '        <th align="right" style="width:10%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;white-space:nowrap;">使用率</th>'
    echo '        <th align="right" style="width:13%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;white-space:nowrap;">剩余(MB)</th>'
    echo '        <th align="right" style="width:8%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;white-space:nowrap;">文件数</th>'
    echo '        <th align="center" style="width:8%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">结论</th>'
    echo '        <th align="left" style="width:29%;padding:8px 9px;border-bottom:1px solid #d9dee5;color:#12395c;">建议动作</th>'
    echo '      </tr>'
    awk -F'\t' '
        function free_of(d,   n, a, i) {
            n = split(d, a, ";")
            for (i = 1; i <= n; i++) if (index(a[i], "free=") == 1) return substr(a[i], 6)
            return "-"
        }
        function files_of(d,   n, a, i) {
            n = split(d, a, ";")
            for (i = 1; i <= n; i++) if (index(a[i], "files=") == 1) return substr(a[i], 7)
            return "-"
        }
        $2 == "TS1" && $4 == "USED_PCT" && ($7 == "CRIT" || $7 == "WARN" || $7 == "NOTICE" || $7 == "UNKNOWN") {
            if ($7 == "CRIT")      { col = "#c62828"; txt = "严重"; bg = "#fdf0f0" }
            else if ($7 == "WARN") { col = "#b26a00"; txt = "告警"; bg = "#fff6e9" }
            else if ($7 == "NOTICE"){ col = "#8a6d00"; txt = "关注"; bg = "#fffbe6" }
            else                   { col = "#8a8a8a"; txt = "未采集"; bg = "#fbfbfb" }
            printf "      <tr style=\"background:%s\"><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;font-weight:bold;color:#222\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#444\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;text-align:right;color:#222;white-space:nowrap\">%s%%</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;text-align:right;color:#222;white-space:nowrap\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;text-align:right;color:#444;white-space:nowrap\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;text-align:center;color:%s;font-weight:bold\">%s</td><td style=\"padding:7px 9px;border-bottom:1px solid #eceef1;color:#555\">%s</td></tr>\n", bg, $1, $3, $5, free_of($6), files_of($6), col, txt, $8
        }
    ' "$FINAL_TSV"
    echo '    </table>'
fi
echo '  </td></tr>'

echo '  <tr><td style="padding:18px 24px 0 24px;">'
echo '    <div style="font-size:14px;font-weight:bold;color:#12395c;border-left:3px solid #12395c;padding-left:8px;margin-bottom:8px;">二、分实例明细（表空间 + 数据文件）</div>'
for A in "${ALIAS_ARR[@]}"; do
    F="${STATUS_DIR}/db_tablespace_status_${A}.tsv"
    ROWS_A=$(awk -F'\t' '$2 == "TS1" && $4 == "USED_PCT"' "$F" 2>/dev/null | wc -l | tr -d ' ')
    BAD_A=$(awk -F'\t' '($7=="CRIT"||$7=="WARN"||$7=="UNKNOWN") && $2=="TS1"' "$F" 2>/dev/null | wc -l | tr -d ' ')
    if [ "${BAD_A:-0}" -eq 0 ]; then HEAD_COL="#1a7f37"; HEAD_TXT="正常"
    else HEAD_COL="#b26a00"; HEAD_TXT="告警 ${BAD_A} 项"; fi
    echo "    <div style=\"margin:14px 0 6px 0;font-size:13px;font-weight:bold;color:#222;\">${A} <span style=\"color:#888;font-weight:normal;font-size:12px;\">（${ROWS_A:-0} 个表空间）</span> <span style=\"color:${HEAD_COL};font-weight:bold;font-size:12px;\">${HEAD_TXT}</span></div>"
    echo '    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;table-layout:fixed;">'
    echo '      <tr style="background:#f7f8fa;">'
    echo '        <th align="left" style="width:26%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">表空间</th>'
    echo '        <th align="left" style="width:13%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">类型</th>'
    echo '        <th align="right" style="width:14%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">总(MB)</th>'
    echo '        <th align="right" style="width:14%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">已用(MB)</th>'
    echo '        <th align="right" style="width:14%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">剩余(MB)</th>'
    echo '        <th align="right" style="width:11%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">使用率</th>'
    echo '        <th align="center" style="width:8%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">结论</th>'
    echo '      </tr>'
    awk -F'\t' '
        function kv(d, key,   n, a, i, v) {
            n = split(d, a, ";")
            for (i = 1; i <= n; i++) if (index(a[i], key "=") == 1) {
                v = substr(a[i], length(key) + 2)
                sub(/ MB$/, "", v)          # 列头已写 (MB)，值里不再重复单位
                return v
            }
            return "-"
        }
        $2 == "TS1" && $4 == "USED_PCT" {
            if ($7 == "CRIT")       { col = "#c62828"; txt = "严重" }
            else if ($7 == "WARN")  { col = "#b26a00"; txt = "告警" }
            else if ($7 == "NOTICE"){ col = "#8a6d00"; txt = "关注" }
            else if ($7 == "UNKNOWN"){ col = "#8a8a8a"; txt = "未采集" }
            else if ($7 == "OK")    { col = "#1a7f37"; txt = "正常" }
            else                    { col = "#6b7280"; txt = "-" }
            printf "      <tr><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#12395c;font-family:Consolas,monospace\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#555\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:right;color:#444;white-space:nowrap\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:right;color:#444;white-space:nowrap\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:right;color:#222;white-space:nowrap\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:right;color:#222;font-weight:bold;white-space:nowrap\">%s%%</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:center;color:%s;font-weight:bold\">%s</td></tr>\n", $3, kv($6,"type"), kv($6,"total"), kv($6,"used"), kv($6,"free"), $5, col, txt
        }
    ' "$F"
    echo '    </table>'

    # ---- 该实例的数据文件：先按表空间汇总，再列逐文件明细 ----
    FD_N=$(awk -F'\t' '$2 == "DF1"' "$F" 2>/dev/null | wc -l | tr -d ' ')
    TS_DF_N=$(awk -F'\t' '$2 == "DF2"' "$F" 2>/dev/null | wc -l | tr -d ' ')
    if [ "${TS_DF_N:-0}" -gt 0 ]; then
        echo "    <div style=\"margin:12px 0 6px 0;font-size:12px;color:#5a6472;\">数据文件按表空间汇总：<b style=\"color:#222\">${TS_DF_N}</b> 个表空间 / <b style=\"color:#222\">${FD_N:-0}</b> 个文件</div>"
        echo '    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;table-layout:fixed;">'
        echo '      <tr style="background:#f7f8fa;">'
        echo '        <th align="left" style="width:20%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">表空间</th>'
        echo '        <th align="right" style="width:8%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">文件数</th>'
        echo '        <th align="right" style="width:12%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">合计(MB)</th>'
        echo '        <th align="left" style="width:60%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">文件路径</th>'
        echo '      </tr>'
        awk -F'\t' '
            function kv(d, key,   n, a, i) {
                n = split(d, a, ";")
                for (i = 1; i <= n; i++) if (index(a[i], key "=") == 1) return substr(a[i], length(key) + 2)
                return "-"
            }
            $2 == "DF2" {
                p = kv($6, "paths")
                gsub(/, /, "<br>", p)
                printf "      <tr><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#12395c;font-weight:bold\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:right;color:#444\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:right;color:#222;white-space:nowrap\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#666;font-family:Consolas,monospace;font-size:11px;word-break:break-all;line-height:1.6\">%s</td></tr>\n", $3, kv($6,"files"), $5, p
            }
        ' "$F"
        echo '    </table>'
    fi
    if [ "${FD_N:-0}" -gt 0 ]; then
        echo "    <div style=\"margin:12px 0 6px 0;font-size:12px;color:#5a6472;\">逐文件明细：<b style=\"color:#222\">${FD_N}</b> 个文件</div>"
        echo '    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12px;table-layout:fixed;">'
        echo '      <tr style="background:#f7f8fa;">'
        echo '        <th align="left" style="width:18%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">表空间</th>'
        echo '        <th align="right" style="width:6%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">序号</th>'
        echo '        <th align="right" style="width:10%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">大小(MB)</th>'
        echo '        <th align="center" style="width:9%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">自动扩展</th>'
        echo '        <th align="right" style="width:9%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;white-space:nowrap;">上限(GB)</th>'
        echo '        <th align="center" style="width:8%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">状态</th>'
        echo '        <th align="left" style="width:40%;padding:6px 9px;border-bottom:1px solid #e0e3e8;color:#5a6472;">文件路径</th>'
        echo '      </tr>'
        awk -F'\t' '
            function kv(d, key,   n, a, i) {
                n = split(d, a, ";")
                for (i = 1; i <= n; i++) if (index(a[i], key "=") == 1) return substr(a[i], length(key) + 2)
                return "-"
            }
            $2 == "DF1" {
                if ($7 == "CRIT")      { col = "#c62828"; txt = "达上限" }
                else if ($7 == "WARN") { col = "#b26a00"; txt = "接近上限" }
                else                   { col = "#1a7f37"; txt = "正常" }
                printf "      <tr><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#12395c;font-weight:bold\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:right;color:#444;white-space:nowrap\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:right;color:#222;white-space:nowrap\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:center;color:#444;white-space:nowrap\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:right;color:#444;white-space:nowrap\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;text-align:center;color:%s;white-space:nowrap\">%s</td><td style=\"padding:5px 9px;border-bottom:1px solid #f0f1f3;color:#666;font-family:Consolas,monospace;word-break:break-all\">%s</td></tr>\n", $3, kv($6,"seq"), $5, kv($6,"auto"), kv($6,"max_gb"), col, txt, kv($6,"path")
            }
        ' "$F"
        echo '    </table>'
    fi
done
echo '  </td></tr>'

cat <<EOF
  <tr><td style="padding:18px 24px 4px 24px;font-size:12px;color:#666;line-height:1.9;">
    <div style="font-size:14px;font-weight:bold;color:#12395c;border-left:3px solid #12395c;padding-left:8px;margin-bottom:8px;">三、口径与判定说明</div>
    <div>· <b>单位判定</b>：${UNIT_DESC:-无（未取到段数据，按字节处理）}</div>
    <div>· <b>判定方法</b>：用「所有表空间 USED_SIZE 之和 ÷ ADM_SEGMENTS 字节总量」比值判定——≈1 为字节，≈1/8192 为页；判错会让使用率差 8192 倍，所以每次都会把依据写在这里。</div>
    <div>· <b>阈值（三档，脚本 / 邮件 / 报告同一口径）</b>：<b style="color:#8a6d00">使用率 ≥${TS_NOTICE_PCT}% → 关注（黄）</b>；<b style="color:#b26a00">使用率 ${WARN_DESC} → 告警（橙）</b>；<b style="color:#c62828">使用率 ≥${TS_CRIT_PCT}% → 严重（红）</b>；其余正常（绿）。判定按「严重 → 告警 → 关注」顺序单向下降，先命中先生效，不存在优先级倒挂。</div>
${SMALL_NOTE_HTML}
    <div>· <b>temp/undo</b> 波动大属正常；业务表空间持续上涨才需要处理。共享存储模式下 temp/undo 要连对应节点才查得到。</div>
    <div>· <b>数据文件两层</b>：先按表空间汇总（文件数/合计/路径清单），再列逐文件明细（含自动扩展与单文件上限）。单文件还能长多少受挂载点剩余空间限制，库内看不到，需主机 <code>df -h</code> 配合。</div>
    <div>· <b>扩容</b>：<code>ALTER TABLESPACE ... ADD DATAFILE</code> 或对未开自动扩展的文件调 <code>MAXSIZE</code>；主机侧用 <code>du -sh \$GAUSSDATA/data/data_dn1/*</code>、<code>df -h</code> 核对。</div>
    <div>· <b>重查询</b>（schema 汇总 / Top30 / 表与索引 / GAP 对账）不在日报里跑，手工执行：<code>./check_GaussDB_tablespace.sh --deep</code>。</div>
  </td></tr>
  <tr><td style="padding:14px 24px 22px 24px;">
    <div style="border-top:1px solid #eceef1;padding-top:12px;font-size:11.5px;color:#9aa0a6;">
      本报告由 check_GaussDB_tablespace.sh 自动生成 &nbsp;|&nbsp; Inspur &nbsp;|&nbsp; A7 ZAIN CRM Delivery Team &nbsp;|&nbsp; 产物 ${STATUS_DIR}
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
ok "表空间巡检完成，用时 $((T_ALL1 - T_ALL0)) 秒"
info "  表空间 ${TS_N:-0} 个：严重 ${CNT_CRIT:-0}(红) / 告警 ${CNT_WARN:-0}(橙) / 关注 ${CNT_NOTICE:-0}(黄) / 未采集 ${CNT_UNK:-0} / 正常 ${CNT_OK:-0}"
info "  redo 日志与归档不在本报告内，见 check_GaussDB_status 巡检报告的「二、redo 日志与归档」"
info "  报告 ${HTML}"
info "  明细 ${STATUS_DIR}/db_tablespace_status_all.tsv"
[ "$((DB_FAIL + DB_DEAD))" -gt 0 ] && warn "  采集失败实例：$((DB_FAIL + DB_DEAD)) 个（详见 raw/）"
hr

exit "$STATUS_RC"

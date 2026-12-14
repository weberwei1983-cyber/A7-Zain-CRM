#!/bin/bash
# =============================================================================
#  diag_reverse_order_#4.sh — CBS 4 号反向工单（停复机）失败只读诊断导出
#
#  用途
#    按《4号反向工单失败排查手册》第 2/3 节，对 IBS_COM.COM_REVERSE_ORDER_*
#    与 IBS_CSA.INF_SUBSCRIBER* 做只读查询，导出多份 CSV → 打 zip → SMTP 发信。
#    全脚本无任何 DML/DDL，只有 SELECT。
#
#  部署
#    执行机：pr-k8s01（10.11.139.85），用户 bservice，与 5 个 DB 节点 omm 免密
#    路径  ：/home/bservice/scripts/diag_reverse_order_#4.sh   chmod 755
#    同目录：smtp_send_mail.sh（发信依赖，纯 bash + /dev/tcp）
#
#  用法
#    ./diag_reverse_order_#4.sh                 默认：执行 + 打包 + 发信
#    ./diag_reverse_order_#4.sh --probe-only   只做连接/登录/表可用性预检，不导出
#    ./diag_reverse_order_#4.sh --no-mail       只执行 + 打包，不发信
#    ./diag_reverse_order_#4.sh --dry-run       只生成 SQL 到 ./dryrun_sql，不连库
#    ./diag_reverse_order_#4.sh --biz-type 4    业务类型（默认 4）
#    ./diag_reverse_order_#4.sh --keep 5        产物保留份数（默认 5）
#    ./diag_reverse_order_#4.sh -h
#
#  可覆盖环境变量
#    COM_HOST=10.11.139.111   csa 侧：CSA_HOST=10.11.139.114
#    SSH_USER=omm  SSH_PORT=22  ZSQL_BIN=zsql  DB_LOGIN="/ as SYSDBA"
#    OUT_BASE=/home/bservice/diag_rev_order   QUERY_TIMEOUT=180  ID_BATCH=200
#    RECP_TO=weberwei1983@163.com
#    EMAIL_SERVER_IP=10.11.200.212  EMAIL_SERVER_PORT=25  EMAIL_FROM=MTN@mtn.com.sy
#    SMTP_SH=<同目录 smtp_send_mail.sh 绝对路径>
#
#  产物（$OUT_BASE/<时间戳>/）
#    csv/Q*.csv  明细见 README.txt
#    raw/*.raw   zsql 原始输出（排障用，含错误行）
#    README.txt  口径与列说明
#    body.txt    邮件正文
#    diag_revorder_<时间戳>.zip  发信附件
#    log/run_<时间戳>.log
# =============================================================================

# 自举：保证跑在真正的 bash（SUSE 的 /bin/sh 是 bash POSIX 模式，禁用进程替换）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi
set -uo pipefail

# ---------------------------------------------------------------------------
# 1. 配置
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COM_HOST="${COM_HOST:-10.11.139.111}"     # IBS_COM / IBS_FLOWABLE / MTN_COM
CSA_HOST="${CSA_HOST:-10.11.139.114}"     # IBS_CSA / ECAF_AUTH / MTN_CSA
SSH_USER="${SSH_USER:-omm}"
SSH_PORT="${SSH_PORT:-22}"
ZSQL_BIN="${ZSQL_BIN:-zsql}"              # 命令名或绝对路径；找不到会尝试 /opt/gaussdb 常见路径
DB_LOGIN="${DB_LOGIN:-/ as SYSDBA}"       # SYS 只允许本地登录，走 os 认证

BIZ_TYPE="${BIZ_TYPE:-4}"                 # BUSINESS_TYPE，BINARY_BIGINT，按数值比较
OUT_BASE="${OUT_BASE:-/home/bservice/diag_rev_order}"
QUERY_TIMEOUT="${QUERY_TIMEOUT:-180}"     # 单条 SQL 超时（秒），远端有 timeout 命令时生效
ID_BATCH="${ID_BATCH:-200}"               # csa 侧 IN 查询每批号码数
KEEP_DIRS="${KEEP_DIRS:-5}"               # 产物目录保留份数

RECP_TO="${RECP_TO:-weberwei1983@163.com}"
EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"
SMTP_SH="${SMTP_SH:-${SCRIPT_DIR}/smtp_send_mail.sh}"

MAIL_ON=1
DRY_RUN=0
PROBE_ONLY=0

# ---------------------------------------------------------------------------
# 2. 通用函数
# ---------------------------------------------------------------------------
TS="$(date '+%Y%m%d_%H%M%S')"
WORK=""
LOGFILE=""
FAILED_ITEMS=()
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

log() {
    local lvl="$1"; shift
    local line; line="$(date '+%Y-%m-%d %H:%M:%S') [${lvl}] $*"
    printf '%s\n' "$line"
    [ -n "$LOGFILE" ] && printf '%s\n' "$line" >> "$LOGFILE"
}
info() { log INFO "$@"; }
ok()   { log OK   "$@"; }
warn() { log WARN "$@"; }
err()  { log FAIL "$@"; }
die()  { err "$1"; exit "${2:-1}"; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

usage() {
    # 打印文件头的注释块（第 2 行到第二个 # ===== 结束标记之间），不硬编行号
    awk 'NR == 1 { next }
         /^# =====/ { n++; if (n == 2) exit }
         { sub(/^# ?/, ""); print }' "$0"
    exit 0
}

# SQL 压成单行 + 分号（zsql 行式执行多行语句会静默变形，与 check_GaussDB_status.sh 同一套处理）
awk_compact() {
    awk '
        /^[[:space:]]*(--|$)/ { next }
        {
            l = $0
            gsub(/[[:space:]]+/, " ", l)
            sub(/^ /, "", l); sub(/ $/, "", l)
            buf = (buf == "" ? l : buf " " l)
            if (l ~ /;[[:space:]]*$/) { print buf; buf = "" }
        }
        END { if (buf != "") print buf }
    ' "$1"
}

# zsql 会话头：HEADING OFF 去表头（表头由脚本自己写），PAGESIZE 0 去分页，
# LINESIZE 32767 防长行折断（折行会让整行静默丢数据）
SQL_PREAMBLE='SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 32767
SET FEEDBACK OFF
SET TRIMSPOOL ON
SET ECHO OFF'

ssh_ok() { ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@$1" true >/dev/null 2>&1; }

probe_zsql() {   # $1=ip  → stdout: 绝对路径；rc=1 找不到
    local ip="$1" p found
    found="$(ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
              "bash -lc 'command -v ${ZSQL_BIN} 2>/dev/null'" 2>/dev/null \
              | tr -d '\r' | grep -E '^/' | head -1)"
    if [ -n "$found" ]; then printf '%s' "$found"; return 0; fi
    for p in /opt/gaussdb/app/bin/zsql /opt/gaussdb/app/zsql /opt/gaussdb/bin/zsql \
             /opt/gaussdb/app/bin/zsql.sh; do
        if ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" "test -x '${p}'" >/dev/null 2>&1; then
            printf '%s' "$p"; return 0
        fi
    done
    return 1
}

probe_login() {  # $1=ip  $2=zsql绝对路径  → rc=0 可登录
    local ip="$1" z="$2" out
    out="$(printf '%s\n' 'SET HEADING OFF
SET PAGESIZE 0
SET FEEDBACK OFF
SELECT '"'"'PROBE|'"'"' || TO_CHAR(COUNT(*)) FROM DV_SESSIONS;' \
            | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" "${z} ${DB_LOGIN}" 2>&1 | tr -d '\r')"
    printf '%s\n' "$out" | grep -q 'PROBE|'
}

# 远端 timeout（有则限时，避免慢 SQL 挂死）
probe_timeout() { # $1=ip → stdout: "timeout Ns " 或 ""
    local ip="$1"
    if ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" \
        'command -v timeout >/dev/null 2>&1' >/dev/null 2>&1; then
        printf 'timeout %ss ' "$QUERY_TIMEOUT"
    fi
}

exec_q() {   # $1=ip  $2=sql文件  $3=输出csv  $4=表头(CSV, 英文列名)  $5=append(0/1)
    local ip="$1" sqlf="$2" csvf="$3" hdr="$4" append="${5:-0}"
    local name raw line_cnt e zcmd z tmo
    name="$(basename "$csvf" .csv)"
    raw="$WORK/raw/${name}.raw"
    mkdir -p "$WORK/raw"

    if [ "$ip" = "$COM_HOST" ]; then
        z="$ZSQL_COM"; tmo="$TIMEOUT_COM"
    else
        z="$ZSQL_CSA"; tmo="$TIMEOUT_CSA"
    fi
    [ -n "$z" ] || z="$ZSQL_BIN"
    zcmd="${tmo}${z} ${DB_LOGIN}"

    { printf '%s\n' "$SQL_PREAMBLE"; awk_compact "$sqlf"; } \
        | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" "$zcmd" 2>&1 \
        | tr -d '\r' > "$raw"

    # 只保留以双引号开头的行（每列已用 " 包裹），其余都是 zsql 提示/错误噪声；
    # 去掉行首空白，避免 SET TRIMSPOOL 未生效时 CSV 被前导空格污染
    grep -a '^[[:space:]]*"' "$raw" 2>/dev/null | sed 's/^[[:space:]]*//' > "$WORK/tmp.body" || true
    line_cnt="$(wc -l < "$WORK/tmp.body" | tr -d ' ')"

    if [ "$append" = "0" ]; then
        { printf '\xEF\xBB\xBF'; printf '%s\n' "$hdr"; cat "$WORK/tmp.body"; } > "$csvf"
    else
        cat "$WORK/tmp.body" >> "$csvf"
    fi

    if [ "$line_cnt" -gt 0 ]; then
        ok "[${name}] ${line_cnt} 行"
    else
        # 只在「非数据行」里找错误关键字，避免把 ERR_MSG 里的 error 字样当成 SQL 报错
        e="$(grep -av '^[[:space:]]*"' "$raw" 2>/dev/null \
             | grep -aiE 'GS-[0-9]{5}|ORA-|error|invalid|not exist|does not exist|syntax' \
             | head -3 | tr '\n' ' ')"
        if [ -n "$e" ]; then
            warn "[${name}] 0 行，判定失败：${e}"
            FAILED_ITEMS+=("${name}: ${e}")
        else
            warn "[${name}] 0 行（无匹配数据，非错误）"
        fi
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 3. SQL 定义（多行书写便于维护，执行前由 awk_compact 压单行）
#    统一输出契约：整行拼成【一列】输出，每列用 " 包裹、列间 , 分隔
#    → 单列输出，彻底避开 SET COLSEP / LINESIZE 折列问题
#    自由文本一律 REPLACE 掉 CHR(10)/CHR(13)/双引号
# ---------------------------------------------------------------------------
gen_sql() {
    local d="$1"; mkdir -p "$d"

    # ---- Q1 状态 × 服务类型 × 新老状态 分布 -------------------------------
    cat > "$d/Q1_state_dist.sql" <<'SQL'
SELECT '"' || NVL(TO_CHAR(STATE), '') || '","' || NVL(SERVICE_TYPE, '') || '","' ||
       NVL(OLD_STATUS, '') || '","' || NVL(NEW_STATUS, '') || '","' ||
       TO_CHAR(COUNT(*)) || '","' ||
       NVL(TO_CHAR(MIN(CREATE_TIME), 'YYYY-MM-DD HH24:MI:SS'), '') || '","' ||
       NVL(TO_CHAR(MAX(CREATE_TIME), 'YYYY-MM-DD HH24:MI:SS'), '') || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_TODO
 WHERE BUSINESS_TYPE = __BIZ__
 GROUP BY STATE, SERVICE_TYPE, OLD_STATUS, NEW_STATUS
 ORDER BY COUNT(*) DESC;
SQL

    # ---- Q2 失败原因归类（ERR_MSG 前 80 字符） ---------------------------
    cat > "$d/Q2_err_dist.sql" <<'SQL'
SELECT '"' || NVL(STATE, '') || '","' ||
       NVL(REPLACE(REPLACE(REPLACE(SUBSTR(ERR_MSG, 1, 80), CHR(10), ' '), CHR(13), ' '), '"', '""'), '') || '","' ||
       TO_CHAR(COUNT(*)) || '","' ||
       NVL(TO_CHAR(MIN(CREATE_TIME), 'YYYY-MM-DD HH24:MI:SS'), '') || '","' ||
       NVL(TO_CHAR(MAX(CREATE_TIME), 'YYYY-MM-DD HH24:MI:SS'), '') || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_TODO
 WHERE BUSINESS_TYPE = __BIZ__
 GROUP BY STATE, SUBSTR(ERR_MSG, 1, 80)
 ORDER BY COUNT(*) DESC;
SQL

    # ---- Q3 按天分布（看是否集中在某次上线之后） -------------------------
    cat > "$d/Q3_day_dist.sql" <<'SQL'
SELECT '"' || TO_CHAR(CREATE_TIME, 'YYYY-MM-DD') || '","' || NVL(SERVICE_TYPE, '') || '","' ||
       NVL(STATE, '') || '","' || TO_CHAR(COUNT(*)) || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_TODO
 WHERE BUSINESS_TYPE = __BIZ__
 GROUP BY TO_CHAR(CREATE_TIME, 'YYYY-MM-DD'), SERVICE_TYPE, STATE
 ORDER BY TO_CHAR(CREATE_TIME, 'YYYY-MM-DD'), SERVICE_TYPE, STATE;
SQL

    # ---- Q4 MQ 发送失败 ---------------------------------------------------
    cat > "$d/Q4_mq_failed.sql" <<'SQL'
SELECT '"' || NVL(MQ_TOPIC, '') || '","' || NVL(STATE, '') || '","' ||
       TO_CHAR(COUNT(*)) || '","' ||
       NVL(TO_CHAR(MIN(CREATE_TIME), 'YYYY-MM-DD HH24:MI:SS'), '') || '","' ||
       NVL(TO_CHAR(MAX(CREATE_TIME), 'YYYY-MM-DD HH24:MI:SS'), '') || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_SYNC_MQ_FAILED
 WHERE BUSINESS_TYPE = __BIZ__
 GROUP BY MQ_TOPIC, STATE
 ORDER BY COUNT(*) DESC;
SQL

    # ---- Q5 同一用户多张未完成单（停/复交错嫌疑）------------------------
    #      不使用 STRING_AGG/LISTAGG（不同版本支持度不一），只给计数与时间，顺序由明细核对
    cat > "$d/Q5_multi_order.sql" <<'SQL'
SELECT '"' || TO_CHAR(SUBSCRIBER_ID) || '","' || TO_CHAR(COUNT(*)) || '","' ||
       NVL(TO_CHAR(MIN(CREATE_TIME), 'YYYY-MM-DD HH24:MI:SS'), '') || '","' ||
       NVL(TO_CHAR(MAX(CREATE_TIME), 'YYYY-MM-DD HH24:MI:SS'), '') || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_TODO
 WHERE BUSINESS_TYPE = __BIZ__ AND SUBSCRIBER_ID IS NOT NULL
 GROUP BY SUBSCRIBER_ID
HAVING COUNT(*) > 1
 ORDER BY COUNT(*) DESC;
SQL

    # ---- Q6 全量明细（含 ERR_MSG 全文，逐单核对 / 重推清单）--------------
    cat > "$d/Q6_todo_detail.sql" <<'SQL'
SELECT '"' || TO_CHAR(SEQ_ID) || '","' ||
       NVL(TO_CHAR(SUBSCRIBER_ID), '') || '","' ||
       NVL(REPLACE(REPLACE(SERVICE_NUMBER, CHR(10), ' '), CHR(13), ' '), '') || '","' ||
       NVL(SERVICE_TYPE, '') || '","' || NVL(OLD_STATUS, '') || '","' || NVL(NEW_STATUS, '') || '","' ||
       NVL(STATE, '') || '","' || NVL(TO_CHAR(RETRY_TIMES), '') || '","' || NVL(IS_CHARGED, '') || '","' ||
       NVL(TO_CHAR(CREATE_TIME, 'YYYY-MM-DD HH24:MI:SS'), '') || '","' ||
       NVL(TO_CHAR(OPERATE_DATE, 'YYYY-MM-DD HH24:MI:SS'), '') || '","' ||
       NVL(MQ_MSG_STATE, '') || '","' || NVL(TRANSACTION_ID, '') || '","' ||
       NVL(REPLACE(REPLACE(REPLACE(ERR_MSG, CHR(10), ' '), CHR(13), ' '), '"', '""'), '') || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_TODO
 WHERE BUSINESS_TYPE = __BIZ__
 ORDER BY CREATE_TIME DESC, SEQ_ID;
SQL

    # ---- Q6b 关联用精简键（列少且干净，供本地 awk 与 csa 结果对接）-------
    cat > "$d/Q6b_join_keys.sql" <<'SQL'
SELECT '"' || TO_CHAR(SEQ_ID) || '","' ||
       NVL(TO_CHAR(SUBSCRIBER_ID), '') || '","' ||
       NVL(SERVICE_NUMBER, '') || '","' || NVL(SERVICE_TYPE, '') || '","' ||
       NVL(OLD_STATUS, '') || '","' || NVL(NEW_STATUS, '') || '","' ||
       NVL(STATE, '') || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_TODO
 WHERE BUSINESS_TYPE = __BIZ__
 ORDER BY CREATE_TIME DESC, SEQ_ID;
SQL

    # ---- Q7 DONE 表同期成功量（确认成功率分母）----------------------------
    cat > "$d/Q7_done_dist.sql" <<'SQL'
SELECT '"' || TO_CHAR(CREATE_TIME, 'YYYY-MM-DD') || '","' || NVL(SERVICE_TYPE, '') || '","' ||
       NVL(STATE, '') || '","' || TO_CHAR(COUNT(*)) || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_DONE
 WHERE BUSINESS_TYPE = __BIZ__
 GROUP BY TO_CHAR(CREATE_TIME, 'YYYY-MM-DD'), SERVICE_TYPE, STATE
 ORDER BY TO_CHAR(CREATE_TIME, 'YYYY-MM-DD'), SERVICE_TYPE, STATE;
SQL

    # ---- Q10 核心表行数基线（确认「400 条」是 TODO 总量还是子集）----------
    #      不用 ALL_TABLES：GaussDB 100 无此视图，字典在 SYS.SYS_TABLES（只有 USER#）
    cat > "$d/Q10_table_rows.sql" <<'SQL'
SELECT '"' || 'COM_REVERSE_ORDER_CHANGE_STATUS_TODO' || '","' || TO_CHAR(COUNT(*)) || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_TODO WHERE BUSINESS_TYPE = __BIZ__
UNION ALL
SELECT '"' || 'COM_REVERSE_ORDER_CHANGE_STATUS_DONE' || '","' || TO_CHAR(COUNT(*)) || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_DONE WHERE BUSINESS_TYPE = __BIZ__
UNION ALL
SELECT '"' || 'COM_REVERSE_ORDER_SYNC_MQ_FAILED' || '","' || TO_CHAR(COUNT(*)) || '"'
  FROM IBS_COM.COM_REVERSE_ORDER_SYNC_MQ_FAILED WHERE BUSINESS_TYPE = __BIZ__;
SQL

    # ---- Q10b 反向工单 OpType 相关字典（结构已按 ddl 核实，且只取相关码值）--
    cat > "$d/Q10b_sysdict.sql" <<'SQL'
SELECT '"' || NVL(DICT_CODE, '') || '","' || NVL(DICT_NAME, '') || '","' ||
       NVL(DICT_VAL, '') || '","' || NVL(DICT_DESC, '') || '"'
  FROM ECAF_AUTH.SYS_DICT
 WHERE UPPER(DICT_CODE) LIKE '%REVERSE%'
    OR UPPER(DICT_NAME) LIKE '%REVERSE%'
    OR UPPER(DICT_CODE) LIKE '%OP%'
    OR UPPER(DICT_NAME) LIKE '%OP%'
    OR UPPER(DICT_CODE) LIKE '%STATUS%'
 ORDER BY DICT_CODE;
SQL

    # ---- Q8 CRM 当前状态（csa 侧，按 SUBSCRIBER_ID 分批 IN）--------------
    cat > "$d/Q8_crm_status_tpl.sql" <<'SQL'
SELECT '"' || TO_CHAR(s.SUBSCRIBER_ID) || '","' || NVL(s.STATUS, '') || '","' ||
       NVL(s.STATUS_DETAIL, '') || '","' ||
       NVL(REPLACE(REPLACE(REPLACE(s.STATUS_REASON, CHR(10), ' '), CHR(13), ' '), '"', '""'), '') || '","' ||
       NVL(s.SERVICE_NUMBER, '') || '","' || NVL(s.SERVICE_TYPE, '') || '","' ||
       NVL(s.IMSI, '') || '","' || NVL(s.NETWORK_TYPE, '') || '"'
  FROM IBS_CSA.INF_SUBSCRIBER s
 WHERE s.SUBSCRIBER_ID IN (__IDS__)
   AND (s.VALID_END_DATETIME IS NULL OR s.VALID_END_DATETIME > CURRENT_TIMESTAMP);
SQL

    # ---- Q9 未结束停机历史（判断能否关闭记录，手册 3.1）------------------
    cat > "$d/Q9_open_suspend_tpl.sql" <<'SQL'
SELECT '"' || TO_CHAR(h.SUBSCRIBER_ID) || '","' || NVL(TO_CHAR(h.ID), '') || '","' ||
       NVL(h.STATUS, '') || '","' || NVL(h.ENABLE, '') || '","' || NVL(h.PRE_STATUS, '') || '","' ||
       NVL(REPLACE(REPLACE(REPLACE(h.REASON, CHR(10), ' '), CHR(13), ' '), '"', '""'), '') || '","' ||
       NVL(REPLACE(REPLACE(REPLACE(h.STATUS_REASON, CHR(10), ' '), CHR(13), ' '), '"', '""'), '') || '","' ||
       NVL(h.OPERATOR_NAME, '') || '","' || NVL(h.OPERATOR_ID, '') || '","' ||
       NVL(TO_CHAR(h.ORDER_ID), '') || '","' ||
       NVL(TO_CHAR(h.VALID_START_DATETIME, 'YYYY-MM-DD HH24:MI:SS'), '') || '"'
  FROM IBS_CSA.INF_SUBSCRIBER_STATUS h
 WHERE h.VALID_END_DATETIME IS NULL
   AND h.SUBSCRIBER_ID IN (__IDS__)
 ORDER BY h.SUBSCRIBER_ID, h.VALID_START_DATETIME;
SQL
}

# ---------------------------------------------------------------------------
# 4. 表可用性预检：缺表直接 FATAL（不带着残缺清单往下跑）
#
#    ⚠ 不要用 ALL_TABLES / USER_TABLES 之类的 Oracle 兼容视图判断：
#      GaussDB 100（Zengine）里没有 ALL_TABLES（官方文档命中 0 处），字典在
#      SYS.SYS_TABLES，且它只有 USER#（用户 ID），要按 schema 查得再 join
#      SYS.SYS_USERS，多一层猜测、多一层失败面。
#      改为直接对目标表发 SELECT 1 FROM <表> WHERE 1 = 0：
#        表在   → 0 行、无报错
#        表不在 → GS-xxxxx（table or view does not exist）等真实错误原样返回
#      既能判存在，又能把真实报错带出来（预检失败时最需要的就是这句话）。
# ---------------------------------------------------------------------------
probe_table() {   # $1=ip  $2=OWNER.TABLE  →  stdout "OK|" 或 "MISS|<错误行>"
    local ip="$1" tbl="$2" z out err
    if [ "$ip" = "$COM_HOST" ]; then z="$ZSQL_COM"; else z="$ZSQL_CSA"; fi
    [ -n "$z" ] || z="$ZSQL_BIN"

    out="$(
        { printf '%s\n' "$SQL_PREAMBLE"
          printf 'SELECT 1 FROM %s WHERE 1 = 0;\n' "$tbl"; } \
        | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${ip}" "${z} ${DB_LOGIN}" 2>&1 | tr -d '\r'
    )"
    err="$(printf '%s\n' "$out" \
           | grep -iE 'GS-[0-9]{5}|does not exist|not exist|invalid|no such|insufficient|denied' \
           | head -2 | tr '\n' ' ' | sed 's/ *$//')"
    if [ -n "$err" ]; then printf 'MISS|%s' "$err"; else printf 'OK|'; fi
}

preflight() {
    info "=== 前置自检 ==="

    local ip
    for ip in "$COM_HOST" "$CSA_HOST"; do
        if ! ssh_ok "$ip"; then
            die "ssh 不通：${SSH_USER}@${ip}:${SSH_PORT}（检查免密互信 / 网络）"
        fi
        ok "ssh ${SSH_USER}@${ip}"
    done

    ZSQL_COM="$(probe_zsql "$COM_HOST")" || die "com 节点找不到 zsql（可用 ZSQL_BIN=绝对路径 指定）"
    ZSQL_CSA="$(probe_zsql "$CSA_HOST")" || die "csa 节点找不到 zsql（可用 ZSQL_BIN=绝对路径 指定）"
    ok "zsql: com=${ZSQL_COM}  csa=${ZSQL_CSA}"

    probe_login "$COM_HOST" "$ZSQL_COM" || die "com 节点 zsql '${DB_LOGIN}' 登录失败（实例未服务或认证方式变化）"
    probe_login "$CSA_HOST" "$ZSQL_CSA" || die "csa 节点 zsql '${DB_LOGIN}' 登录失败（实例未服务或认证方式变化）"
    ok "zsql 登录正常（com / csa）"

    local miss=0 t r
    info "--- com 侧（${COM_HOST}）目标表 ---"
    for t in IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_TODO \
             IBS_COM.COM_REVERSE_ORDER_CHANGE_STATUS_DONE \
             IBS_COM.COM_REVERSE_ORDER_SYNC_MQ_FAILED; do
        r="$(probe_table "$COM_HOST" "$t")"
        case "$r" in
            OK*)  ok "  ${t}" ;;
            *)    err "  ${t} → ${r#*|}"; miss=$((miss + 1)) ;;
        esac
    done

    info "--- csa 侧（${CSA_HOST}）目标表 ---"
    for t in IBS_CSA.INF_SUBSCRIBER IBS_CSA.INF_SUBSCRIBER_STATUS; do
        r="$(probe_table "$CSA_HOST" "$t")"
        case "$r" in
            OK*)  ok "  ${t}" ;;
            *)    err "  ${t} → ${r#*|}"; miss=$((miss + 1)) ;;
        esac
    done

    if [ "$miss" -gt 0 ]; then
        err "共 ${miss} 张目标表不可用，终止（不做残缺导出）"
        err "排查方向：① 该 IP 上是否就是本套 A7 生产库（可能是 DR/历史库）；"
        err "          ② schema 是否已迁移（INF_SUBSCRIBER 也可能在 smc 的 IBS_SMC）；"
        err "          ③ SYS 是否被限制了跨 schema 读权限。"
        err "定位命令（在 DB 节点本机执行，只读）："
        err "  SELECT ID, NAME FROM SYS.SYS_USERS WHERE NAME IN ('IBS_COM','IBS_CSA');"
        err "  SELECT u.NAME, t.NAME FROM SYS.SYS_TABLES t, SYS.SYS_USERS u"
        err "   WHERE t.USER# = u.ID AND u.NAME = 'IBS_COM' AND t.NAME LIKE 'COM_REVERSE_ORDER%';"
        die "预检未通过" 2
    fi

    TIMEOUT_COM="$(probe_timeout "$COM_HOST")"
    TIMEOUT_CSA="$(probe_timeout "$CSA_HOST")"
    [ -n "$TIMEOUT_COM" ] || warn "com 节点无 timeout 命令，慢 SQL 可能长时间挂住"
    ok "自检通过：5 张目标表全部可用"
}

# ---------------------------------------------------------------------------
# 5. 主流程
# ---------------------------------------------------------------------------
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run)      DRY_RUN=1 ;;
            --probe-only)   PROBE_ONLY=1 ;;
            --no-mail)      MAIL_ON=0 ;;
            --biz-type)     BIZ_TYPE="${2:?}"; shift ;;
            --com-host)     COM_HOST="${2:?}"; shift ;;
            --csa-host)     CSA_HOST="${2:?}"; shift ;;
            --keep)         KEEP_DIRS="${2:?}"; shift ;;
            -h|--help)      usage ;;
            *) die "未知参数：$1（-h 看用法）" 1 ;;
        esac
        shift
    done
    case "$BIZ_TYPE" in ''|*[!0-9]*) die "BIZ_TYPE 必须是数字：$BIZ_TYPE" 1 ;; esac
}

clean_old_dirs() {
    [ -d "$OUT_BASE" ] || return 0
    local n
    n="$(find "$OUT_BASE" -maxdepth 1 -mindepth 1 -type d -name '20*' 2>/dev/null | wc -l | tr -d ' ')"
    if [ "${n:-0}" -gt "$KEEP_DIRS" ]; then
        find "$OUT_BASE" -maxdepth 1 -mindepth 1 -type d -name '20*' 2>/dev/null \
            | sort | head -n "$((n - KEEP_DIRS))" | while IFS= read -r d; do
                case "$d" in "$OUT_BASE"/20*) rm -rf -- "$d" && info "清理历史产物: $d" ;; esac
            done
    fi
}

do_com_queries() {
    info "=== [com ${COM_HOST}] IBS_COM 只读导出 ==="
    exec_q "$COM_HOST" "$SQLDIR/Q1_state_dist.sql"  "$CSVDIR/Q1_state_dist.csv" \
        '"STATE","SERVICE_TYPE","OLD_STATUS","NEW_STATUS","CNT","FIRST_TIME","LAST_TIME"'
    exec_q "$COM_HOST" "$SQLDIR/Q2_err_dist.sql"    "$CSVDIR/Q2_err_dist.csv" \
        '"STATE","ERR_MSG_80","CNT","FIRST_TIME","LAST_TIME"'
    exec_q "$COM_HOST" "$SQLDIR/Q3_day_dist.sql"    "$CSVDIR/Q3_day_dist.csv" \
        '"DAY","SERVICE_TYPE","STATE","CNT"'
    exec_q "$COM_HOST" "$SQLDIR/Q4_mq_failed.sql"   "$CSVDIR/Q4_mq_failed.csv" \
        '"MQ_TOPIC","STATE","CNT","FIRST_TIME","LAST_TIME"'
    exec_q "$COM_HOST" "$SQLDIR/Q5_multi_order.sql" "$CSVDIR/Q5_multi_order.csv" \
        '"SUBSCRIBER_ID","CNT","FIRST_TIME","LAST_TIME"'
    exec_q "$COM_HOST" "$SQLDIR/Q6_todo_detail.sql" "$CSVDIR/Q6_todo_detail.csv" \
        '"SEQ_ID","SUBSCRIBER_ID","SERVICE_NUMBER","SERVICE_TYPE","OLD_STATUS","NEW_STATUS","STATE","RETRY_TIMES","IS_CHARGED","CREATE_TIME","OPERATE_DATE","MQ_MSG_STATE","TRANSACTION_ID","ERR_MSG"'
    exec_q "$COM_HOST" "$SQLDIR/Q6b_join_keys.sql"  "$CSVDIR/Q6b_join_keys.csv" \
        '"SEQ_ID","SUBSCRIBER_ID","SERVICE_NUMBER","SERVICE_TYPE","OLD_STATUS","NEW_STATUS","STATE"'
    exec_q "$COM_HOST" "$SQLDIR/Q7_done_dist.sql"   "$CSVDIR/Q7_done_dist.csv" \
        '"DAY","SERVICE_TYPE","STATE","CNT"'
    exec_q "$COM_HOST" "$SQLDIR/Q10_table_rows.sql" "$CSVDIR/Q10_table_rows.csv" \
        '"TABLE_NAME","ROWS"'
}

build_ids() {
    # 从 Q6b 取 SUBSCRIBER_ID（第 2 列，纯数字，无特殊字符），去重排序
    local f="$CSVDIR/Q6b_join_keys.csv" ids="$WORK/subscriber_ids.txt"
    [ -f "$f" ] || { warn "Q6b 不存在，跳过 csa 关联查询"; : > "$ids"; return 0; }
    sed '1d' "$f" | sed 's/^\xEF\xBB\xBF//; s/^"//' \
        | awk -F'","' 'NF>=2 { id=$2; gsub(/[^0-9]/, "", id); if (id != "") print id }' \
        | sort -u > "$ids"
    local n; n="$(wc -l < "$ids" | tr -d ' ')"
    ok "待关联号码 ${n} 个（来源 Q6b 第 2 列）"
}

do_csa_queries() {
    local ids="$WORK/subscriber_ids.txt"
    local n; n="$(wc -l < "$ids" | tr -d ' ')"
    if [ "${n:-0}" -eq 0 ]; then
        warn "号码清单为空，csa 侧查询跳过"
        return 0
    fi
    info "=== [csa ${CSA_HOST}] IBS_CSA 只读导出（每批 ${ID_BATCH} 个号码）==="
    local bdir="$WORK/batch"; rm -rf "$bdir"; mkdir -p "$bdir"
    split -l "$ID_BATCH" -a 4 "$ids" "$bdir/part_"

    local part idlist rendered first=1 tmpl
    for part in "$bdir"/part_*; do
        [ -s "$part" ] || continue
        idlist="$(paste -sd, "$part")"
        info "  批次 $(basename "$part")：$(wc -l < "$part" | tr -d ' ') 个号码"

        # Q8 当前状态
        tmpl="$SQLDIR/Q8_crm_status_tpl.sql"; rendered="$WORK/q8_rendered.sql"
        sed "s/__IDS__/${idlist}/" "$tmpl" > "$rendered"
        exec_q "$CSA_HOST" "$rendered" "$CSVDIR/Q8_crm_status.csv" \
            '"SUBSCRIBER_ID","CRM_STATUS","STATUS_DETAIL","STATUS_REASON","SERVICE_NUMBER","SERVICE_TYPE","IMSI","NETWORK_TYPE"' \
            "$((first == 1 ? 0 : 1))"

        # Q9 未结束停机历史
        tmpl="$SQLDIR/Q9_open_suspend_tpl.sql"; rendered="$WORK/q9_rendered.sql"
        sed "s/__IDS__/${idlist}/" "$tmpl" > "$rendered"
        exec_q "$CSA_HOST" "$rendered" "$CSVDIR/Q9_open_suspend.csv" \
            '"SUBSCRIBER_ID","ID","STATUS","ENABLE","PRE_STATUS","REASON","STATUS_REASON","OPERATOR_NAME","OPERATOR_ID","ORDER_ID","VALID_START_DATETIME"' \
            "$((first == 1 ? 0 : 1))"

        first=0
    done

    # Q10b 反向工单 OpType 相关字典（ECAF_AUTH.SYS_DICT，缺失则记失败项不中断）
    exec_q "$CSA_HOST" "$SQLDIR/Q10b_sysdict.sql" "$CSVDIR/Q10b_sysdict.csv" \
        '"DICT_CODE","DICT_NAME","DICT_VAL","DICT_DESC"'
}

# 本地关联：CRM 状态 ≠ 工单 NEW_STATUS（手册 3.1 的核心清单）
local_join() {
    local k="$CSVDIR/Q6b_join_keys.csv" s="$CSVDIR/Q8_crm_status.csv"
    local h="$CSVDIR/Q9_open_suspend.csv" o="$CSVDIR/Q11_mismatch.csv"

    # 三份输入任一缺失都补齐为空表（awk 对不存在的文件会直接报错退出，Q11 就静默丢了）
    local hdr_k='"SEQ_ID","SUBSCRIBER_ID","SERVICE_NUMBER","SERVICE_TYPE","OLD_STATUS","NEW_STATUS","STATE"'
    local hdr_s='"SUBSCRIBER_ID","CRM_STATUS","STATUS_DETAIL","STATUS_REASON","SERVICE_NUMBER","SERVICE_TYPE","IMSI","NETWORK_TYPE"'
    local hdr_h='"SUBSCRIBER_ID","ID","STATUS","ENABLE","PRE_STATUS","REASON","STATUS_REASON","OPERATOR_NAME","OPERATOR_ID","ORDER_ID","VALID_START_DATETIME"'
    [ -s "$k" ] || { warn "Q6b 缺失，按空处理"; { printf '\xEF\xBB\xBF'; printf '%s\n' "$hdr_k"; } > "$k"; }
    [ -s "$h" ] || { [ -f "$h" ] || { warn "Q9 缺失，按空处理"; { printf '\xEF\xBB\xBF'; printf '%s\n' "$hdr_h"; } > "$h"; }; }

    if [ ! -s "$s" ]; then
        warn "Q8 无数据，跳过不一致关联（Q11 只写表头）"
        { printf '\xEF\xBB\xBF'
          printf '"SEQ_ID","SUBSCRIBER_ID","SERVICE_NUMBER","SERVICE_TYPE","OLD_STATUS","NEW_STATUS","TODO_STATE","CRM_STATUS","STATUS_DETAIL","STATUS_REASON","OPEN_SUSPEND_CNT","VERDICT"\n'; } > "$o"
        MISM_TOTAL=0
        return 0
    fi

    # 单遍扫描三文件：先读工单键(KFILE)，再读 CRM 状态(SFILE)与停机历史(HFILE)，END 里出清单
    awk -F'","' -v KFILE="$k" -v SFILE="$s" -v HFILE="$h" -v out="$o" '
        function cl(v) { sub(/^"/, "", v); sub(/"$/, "", v); return v }
        BEGIN { printf "\xEF\xBB\xBF" > out
                printf "\"SEQ_ID\",\"SUBSCRIBER_ID\",\"SERVICE_NUMBER\",\"SERVICE_TYPE\",\"OLD_STATUS\",\"NEW_STATUS\",\"TODO_STATE\",\"CRM_STATUS\",\"STATUS_DETAIL\",\"STATUS_REASON\",\"OPEN_SUSPEND_CNT\",\"VERDICT\"\n" > out }
        FILENAME == KFILE {
            if (FNR == 1) next
            sid = cl($2); if (sid == "" || sid !~ /^[0-9]+$/) next   # 非数字行（表头/脏数据）直接跳过
            seq[sid] = cl($1); svc[sid] = cl($3); stype[sid] = cl($4)
            oldst[sid] = cl($5); newst[sid] = cl($6); st[sid] = cl($7)
            order[++nk] = sid
            next
        }
        FILENAME == SFILE {
            if (FNR == 1) next
            sid = cl($1)
            crm[sid] = cl($2); detail[sid] = cl($3); reason[sid] = cl($4)
            next
        }
        FILENAME == HFILE {
            if (FNR == 1) next
            sid = cl($1)
            susp[sid]++
            next
        }
        END {
            for (i = 1; i <= nk; i++) {
                sid = order[i]
                if (sid in seen) continue          # 同一号码多张单只出一行，避免 Q11 重复行
                seen[sid] = 1
                if (!(sid in crm)) { nf++; continue }          # csa 库查不到该 SUBSCRIBER_ID
                if (crm[sid] == newst[sid]) { same++; continue }  # 状态一致，不是本次目标
                n = susp[sid] + 0
                # 网络失败/积压与「找不到停机历史」是两类问题，可能叠加，复合标注
                if (st[sid] == "3")
                    v = (n > 0) ? "B2-P0+A1:network_fail,crm_not_changed,open_suspend" \
                                : "B2-P0:network_fail,crm_not_changed"
                else if (st[sid] == "0")
                    v = (n > 0) ? "B0+A1:pending,crm_not_changed,open_suspend" \
                                : "B0:pending,crm_not_changed"
                else if (n > 0)          v = "A1:crm_not_changed_with_open_suspend"
                else                     v = "A2:crm_not_changed_no_suspend_history"
                printf "\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%s\",\"%d\",\"%s\"\n",
                       seq[sid], sid, svc[sid], stype[sid], oldst[sid], newst[sid], st[sid],
                       crm[sid], detail[sid], reason[sid], n, v > out
                cnt[v]++; tot++
            }
            if (tot == 0) print "\"-\",\"-\",\"-\",\"-\",\"-\",\"-\",\"-\",\"-\",\"-\",\"-\",0,\"NO_MISMATCH\"" > out
            for (k in cnt) printf "%s|%d\n", k, cnt[k] > (out ".cnt")
            printf "CRM_NOT_FOUND|%d\nSTATUS_ALREADY_MATCH|%d\n", nf + 0, same + 0 > (out ".cnt")
        }
    ' "$k" "$s" "$h"

    MISM_TOTAL="$(sed '1d' "$o" 2>/dev/null | wc -l | tr -d ' ')"
    case "$(sed -n '2p' "$o" 2>/dev/null)" in
        *NO_MISMATCH*) MISM_TOTAL=0 ;;
    esac
    ok "Q11 状态不一致清单：${MISM_TOTAL} 条"
    [ -f "${o}.cnt" ] && while IFS='|' read -r k v; do info "    ${k} = ${v}"; done < "${o}.cnt"
}

make_summary() {
    local o="$CSVDIR/Q12_summary.csv"
    {
        printf '\xEF\xBB\xBF'
        printf '"ITEM","VALUE"\n'
    } > "$o"

    cnt() { # $1=csv → 去表头后的数据行数（文件不存在或无匹配都返回 0）
        if [ -f "$1" ]; then sed '1d' "$1" 2>/dev/null | grep -c . ; else echo 0; fi
    }
    local d="$CSVDIR"
    {
        printf '"TODO_TOTAL_ROWS","%s"\n'          "$(cnt "$d/Q6_todo_detail.csv")"
        printf '"MISMATCH_ROWS","%s"\n'            "${MISM_TOTAL:-0}"
        printf '"CRM_STATUS_ROWS","%s"\n'          "$(cnt "$d/Q8_crm_status.csv")"
        printf '"OPEN_SUSPEND_ROWS","%s"\n'        "$(cnt "$d/Q9_open_suspend.csv")"
        printf '"MQ_FAILED_GROUPS","%s"\n'         "$(cnt "$d/Q4_mq_failed.csv")"
        printf '"MULTI_ORDER_SUBSCRIBERS","%s"\n'  "$(cnt "$d/Q5_multi_order.csv")"
        printf '"FAILED_EXPORTS","%s"\n'           "${#FAILED_ITEMS[@]}"
        printf '"RUN_TS","%s"\n'                   "$(date '+%Y-%m-%d %H:%M:%S %z')"
        printf '"BIZ_TYPE","%s"\n'                 "$BIZ_TYPE"
    } >> "$o"
    ok "Q12 汇总已生成"
}

render_mail_body() {
    local f="$WORK/body.txt"
    {
        printf 'CBS 4 号反向工单（停复机）失败诊断数据 — 只读导出\n\n'
        printf '执行时间：%s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')"
        printf '执行主机：%s\n' "$(hostname)"
        printf 'com 实例：%s（IBS_COM）\ncsa 实例：%s（IBS_CSA）\n' "$COM_HOST" "$CSA_HOST"
        printf '业务类型：BUSINESS_TYPE=%s\n\n' "$BIZ_TYPE"
        printf '导出结果：\n'
        printf '  TODO 明细行数        : %s\n' "$(sed '1d' "$CSVDIR/Q6_todo_detail.csv" 2>/dev/null | grep -c . || true)"
        printf '  状态不一致（Q11）    : %s\n' "${MISM_TOTAL:-0}"
        printf '  CRM 状态行（Q8）     : %s\n' "$(sed '1d' "$CSVDIR/Q8_crm_status.csv" 2>/dev/null | grep -c . || true)"
        printf '  未结束停机历史（Q9） : %s\n' "$(sed '1d' "$CSVDIR/Q9_open_suspend.csv" 2>/dev/null | grep -c . || true)"
        printf '\n失败项：\n'
        if [ "${#FAILED_ITEMS[@]}" -eq 0 ]; then
            printf '  无\n'
        else
            local it; for it in "${FAILED_ITEMS[@]}"; do printf '  - %s\n' "$it"; done
        fi
        printf '\n说明：\n'
        printf '  1) 全部为只读 SELECT，无任何数据修改。\n'
        printf '  2) CSV 为 UTF-8 带 BOM，Excel 双击可直接打开；列含义见压缩包内 README.txt。\n'
        printf '  3) 跨实例关联（IBS_COM 与 IBS_CSA）在脚本本地完成，Q11 即「CRM 状态 ≠ 工单 NEW_STATUS」清单。\n'
        printf '  4) 明细为全量，未做行数截断。\n'
    } > "$f"
    MAIL_BODY="$f"
}

write_readme() {
    local r="$WORK/README.txt"
    {
        printf 'CBS 4 号反向工单失败诊断 — 产物说明\n'
        printf '生成时间: %s\n执行主机: %s\n\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$(hostname)"
        printf '数据源: com=%s(IBS_COM)  csa=%s(IBS_CSA)  BUSINESS_TYPE=%s\n' "$COM_HOST" "$CSA_HOST" "$BIZ_TYPE"
        printf '性质  : 全部只读 SELECT\n\n'
        printf '== CSV 清单 ==\n'
        printf 'Q1_state_dist.csv    STATE × SERVICE_TYPE × OLD/NEW 分布 + 首末时间 —— 400 条失败分类起点\n'
        printf 'Q2_err_dist.csv      STATE × ERR_MSG 前80字符 + 计数 —— 对照手册第2节原因表\n'
        printf 'Q3_day_dist.csv      按天 × 服务类型 × STATE —— 是否集中在某次上线后\n'
        printf 'Q4_mq_failed.csv     MQ_FAILED 按 TOPIC/STATE —— MQ 没发出的单\n'
        printf 'Q5_multi_order.csv   同一用户多张未完成单 —— 停/复交错覆盖嫌疑\n'
        printf 'Q6_todo_detail.csv   全量明细(含 ERR_MSG 全文) —— 逐单核对与重推清单\n'
        printf 'Q6b_join_keys.csv    关联用精简键(7列) —— 生成 Q11 用\n'
        printf 'Q7_done_dist.csv     DONE 表同期成功量 —— 成功率分母\n'
        printf 'Q8_crm_status.csv    CRM 当前 STATUS/STATUS_DETAIL/STATUS_REASON/IMSI/NETWORK_TYPE\n'
        printf 'Q9_open_suspend.csv  未结束停机历史(REASON/OPERATOR_NAME/ORDER_ID)\n'
        printf 'Q10_table_rows.csv   三张核心表 BUSINESS_TYPE=%s 的行数基线\n' "$BIZ_TYPE"
        printf 'Q10b_sysdict.csv     ECAF_AUTH.SYS_DICT 中 OpType/REVERSE/STATUS 相关码值（表不存在则记失败项）\n'
        printf 'Q11_mismatch.csv     ★ CRM 状态 ≠ 工单 NEW_STATUS 清单 + 判定分类\n'
        printf 'Q12_summary.csv      本次导出行数汇总\n\n'
        printf '== Q11 判定口径 ==\n'
        printf 'B2-P0  : TODO STATE=3（网络未下发），且 CRM 未改成 NEW_STATUS —— 用户实际仍停机\n'
        printf 'B0     : TODO STATE=0（积压未同步），CRM 未改\n'
        printf 'A1     : CRM 未改，且存在未结束停机历史 —— 手册 3.1「找不到可关闭停机记录」\n'
        printf 'A2     : CRM 未改，且无未结束停机历史 —— 需查 ser-csa 日志与停机历史是否被物理删除\n\n'
        printf '== 已知限制 ==\n'
        printf '1) IBS_COM 在 com 实例、INF_SUBSCRIBER* 在 csa 实例，无法库内 JOIN，故 Q11 由本地 awk 关联生成。\n'
        printf '2) 若 csa 侧号码未命中（Q8 缺该 SUBSCRIBER_ID），该单不进入 Q11 —— 视为「用户资料不在 csa 库」，需人工确认。\n'
        printf '3) Q9 只取 VALID_END_DATETIME IS NULL 的记录；历史已结束的停机记录不在其中（属预期）。\n'
        printf '4) Q10 只做行数基线；Q10b 只取字典里 REVERSE/OP/STATUS 相关码值，未命中属正常。\n'
        printf '5) ERR_MSG 已去掉换行、内嵌双引号转义为 ""；SUBSTR 截 80 字符仅用于归类。\n'
        printf '\n== 失败项 ==\n'
        if [ "${#FAILED_ITEMS[@]}" -eq 0 ]; then
            printf '无\n'
        else
            local it; for it in "${FAILED_ITEMS[@]}"; do printf -- '- %s\n' "$it"; done
            printf '（对应 raw/*.raw 保留了 zsql 原始输出，可用于定位语法或权限问题）\n'
        fi
    } > "$r"
    ok "README.txt 已生成"
}

pack() {
    [ -n "$WORK" ] || { err "pack: WORK 未初始化，跳过打包"; return 1; }

    # 必需产物齐了才打包，避免把残缺附件发出去
    local missing="" f
    for f in "$WORK/README.txt" "$WORK/body.txt"; do
        [ -s "$f" ] || missing="${missing} $(basename "$f")"
    done
    ls "$CSVDIR"/*.csv >/dev/null 2>&1 || missing="${missing} csv/*.csv"
    if [ -n "$missing" ]; then
        err "pack: 缺少产物${missing}，取消打包"
        return 1
    fi

    ZIP="$WORK/diag_revorder_${TS}.zip"
    if command -v zip >/dev/null 2>&1; then
        if ( cd "$WORK" && zip -q -j "$ZIP" csv/Q*.csv README.txt body.txt ); then
            ok "打包完成(zip): $ZIP ($(ls -lh "$ZIP" | awk '{print $5}'))"
        else
            err "zip 打包失败"; return 1
        fi
    else
        warn "无 zip 命令，改用 tar.gz"
        ZIP="$WORK/diag_revorder_${TS}.tar.gz"
        if ( cd "$WORK" && tar czf "$ZIP" csv/Q*.csv README.txt body.txt ); then
            ok "打包完成(tar.gz): $ZIP ($(ls -lh "$ZIP" | awk '{print $5}'))"
        else
            err "tar 打包失败"; return 1
        fi
    fi

    local sz; sz="$(stat -c %s "$ZIP" 2>/dev/null || echo 0)"
    [ "${sz:-0}" -gt 7340032 ] && warn "附件 ${sz} 字节，超过 7MB（base64 后可能触发 10MB 邮件上限），必要时分批发送"
    return 0
}

send_mail() {
    [ "$MAIL_ON" = "1" ] || { warn "已指定 --no-mail，跳过发信"; return 0; }
    [ -f "$SMTP_SH" ] || { warn "找不到 ${SMTP_SH}，跳过发信（可用 SMTP_SH=... 指定）"; return 1; }
    info "=== 发信（${EMAIL_SERVER_IP}:${EMAIL_SERVER_PORT} → ${RECP_TO}）==="
    (
        export EMAIL_SERVER_IP EMAIL_SERVER_PORT EMAIL_FROM
        export RECP_TO
        export EMAIL_TITLE="[A7-CRM][4号反向工单诊断] 只读导出 $(date '+%Y-%m-%d %H:%M')（$(sed '1d' "$CSVDIR/Q6_todo_detail.csv" 2>/dev/null | grep -c . || true) 条明细 / 不一致 ${MISM_TOTAL:-0} 条）"
        export EMAIL_CONTENT="$MAIL_BODY"
        export EMAIL_ATTACHMENT="$ZIP"
        export EMAIL_LOGPATH="$WORK/log"
        sh "$SMTP_SH"
    )
    local rc=$?
    [ "$rc" -eq 0 ] && ok "邮件发送成功" || err "邮件发送失败 rc=${rc}（详见 $WORK/log/）"
    return "$rc"
}

main() {
    parse_args "$@"

    if [ "$DRY_RUN" = "1" ]; then
        local d="${DRYRUN_DIR:-./dryrun_sql}"; rm -rf "$d"; gen_sql "$d"
        # 替换业务类型占位，便于本地肉眼校验
        # 注意：不用 find -exec（部分环境报 environment is too large for exec），改 shell 循环
        local f
        for f in "$d"/*.sql; do [ -f "$f" ] && sed -i "s/__BIZ__/${BIZ_TYPE}/g" "$f"; done
        info "dry-run：SQL 已生成到 ${d}（未连库、未发信）"
        printf '\n--- Q1 压行后实际发送内容 ---\n'
        { printf '%s\n' "$SQL_PREAMBLE"; awk_compact "$d/Q1_state_dist.sql"; }
        printf '\n--- Q9 模板（占位未替换）---\n'
        awk_compact "$d/Q9_open_suspend_tpl.sql"
        exit 0
    fi

    WORK="${OUT_BASE}/${TS}"
    mkdir -p "$WORK/csv" "$WORK/raw" "$WORK/log" || die "无法创建产物目录 ${WORK}"
    LOGFILE="$WORK/log/run_${TS}.log"
    CSVDIR="$WORK/csv"
    SQLDIR="$WORK/sql"
    MISM_TOTAL=0
    TIMEOUT_COM=""; TIMEOUT_CSA=""
    MAIL_BODY=""

    info "================= 开始诊断导出 ================="
    info "产物目录：${WORK}"
    clean_old_dirs
    gen_sql "$SQLDIR"
    local f
    for f in "$SQLDIR"/*.sql; do [ -f "$f" ] && sed -i "s/__BIZ__/${BIZ_TYPE}/g" "$f"; done
    ok "SQL 已生成：$(ls "$SQLDIR" | wc -l | tr -d ' ') 个"

    preflight
    if [ "$PROBE_ONLY" = "1" ]; then
        ok "(--probe-only) 预检完成，未执行导出"
        exit 0
    fi
    do_com_queries
    build_ids
    do_csa_queries
    local_join
    make_summary
    render_mail_body
    write_readme
    if pack; then
        send_mail || true
    else
        err "打包失败，跳过发信（产物仍保留在 ${WORK}）"
    fi

    hr
    info "完成。产物：${WORK}"
    info "TODO 明细：$(sed '1d' "$CSVDIR/Q6_todo_detail.csv" 2>/dev/null | grep -c . || true) 行 | 不一致：${MISM_TOTAL:-0} | 失败项：${#FAILED_ITEMS[@]}"
    info "日志：${LOGFILE}"
    printf '%s\n' "$WORK" > "${OUT_BASE}/.latest" 2>/dev/null || true
}

main "$@"

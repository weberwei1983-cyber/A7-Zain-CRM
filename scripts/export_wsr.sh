#!/bin/bash
# =============================================================================
#  export_wsr.sh — GaussDB WSR 报告导出脚本（跨机：ssh + zsql）
#
#  用途
#    在「脚本执行服务器」上运行。由于 SYS 用户被锁定只能本地登录，
#    本脚本先 ssh 到目标数据库服务器，在目标机本机用
#        zsql / as SYSDBA
#    按时间区间查询 ADM_HIST_SNAPSHOT 定位快照号，生成 WSR 报告，
#    再 scp 回传到脚本执行服务器。
#
#  用法
#    export_wsr.sh <数据库标识> <数据库IP> <开始时间> <结束时间>
#    export_wsr.sh <数据库标识> <数据库IP> --snap <起快照号> <止快照号>
#    export_wsr.sh --list <数据库IP> [N]          # 只查看最近 N 个快照（默认 20）
#
#    时间格式：yyyyMMddhh  （10 位数字，hh 取 00~23）
#
#  示例
#    export_wsr.sh com 10.11.139.113 2026110400 2026110500
#    export_wsr.sh csa 10.11.139.116 2026110400 2026110500
#    export_wsr.sh smc 10.11.139.122 --snap 11411 11416
#
#  产出
#    目标机：/home/omm/export_wsr/wsr_<标识>_<开始>_<结束>.html
#    本  机：/home/omm/export_wsr/wsr_<标识>_<开始>_<结束>.html
#    命  名：wsr_#数据库标识#_#开始时间yyyyMMddhh#_#结束时间yyyyMMddhh#
#            例 wsr_com_2026110400_2026110500.html
#
#  部署
#    脚本默认放 /home/omm/scripts/export_wsr.sh（chmod 755）。
#    脚本内无硬编码自身路径，直接放 /home/omm/export_wsr.sh 也能跑。
#
#  选项
#    --snap MIN MAX   直接指定快照号区间，跳过按时间定位
#    --clean-remote   回传校验通过后删除目标机上的报告（默认保留）
#    --list [N]       只列出目标机最近 N 个快照，不生成报告
#    -h, --help       显示帮助
#
#  可覆盖的环境变量
#    SSH_USER=omm        SSH_PORT=22
#    REMOTE_DIR=/home/omm/export_wsr     （目标机输出目录，自动创建）
#    LOCAL_DIR=/home/omm/export_wsr      （本机保存目录，自动创建）
#    LOG_DIR=$LOCAL_DIR/log              KEEP_DAYS=30（日志保留天数）
#    ZSQL_BIN=zsql       （目标机 zsql 命令名，或绝对路径）
#
#  前提
#    · 执行服务器已与目标机建立 ssh 互信（批量模式免密）
#    · 目标机 omm 用户可执行 zsql；SYS 本地登录
#    · WSR 硬约束：起快照号 < 止快照号；两快照间数据库不能重启过，
#      也不能执行过 ALTER SYSTEM RESET STATISTIC；输出文件必须【不存在】
# =============================================================================

# 自举：保证跑在「真正的 bash」里。
#   · dash/ksh 等非 bash：BASH_VERSION 为空，直接换 bash
#   · 用 `sh 脚本` 调用时，SUSE 的 /bin/sh 是 bash 的 POSIX 模式：
#     BASH_VERSION 有值，但进程替换 <(...) 被禁用，会报
#     "syntax error near unexpected token `<'"。这里靠 shopt -oq posix 识别并重入。
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi
set -uo pipefail
set +H                                    # 关闭历史展开

# ---------------------------------------------------------------------------
# 0. 配置（全部可用环境变量覆盖，正常不需要改脚本）
# ---------------------------------------------------------------------------
SSH_USER="${SSH_USER:-omm}"
SSH_PORT="${SSH_PORT:-22}"
REMOTE_DIR="${REMOTE_DIR:-/home/omm/export_wsr}"     # 目标机输出目录
LOCAL_DIR="${LOCAL_DIR:-/home/omm/export_wsr}"       # 本机保存目录
LOG_DIR="${LOG_DIR:-${LOCAL_DIR}/log}"
KEEP_DAYS="${KEEP_DAYS:-30}"
ZSQL_BIN="${ZSQL_BIN:-zsql}"
WITH_SQL="${WITH_SQL:-1}"            # 1=附带导出 SQL 全文（WSR 里只有 30 字符片段）
SQL_BATCH="${SQL_BATCH:-100}"        # 每次 IN 查询的 SQL_ID 个数

# StrictHostKeyChecking=no 兼容 OpenSSH 5.x~7.x
# （accept-new 是 7.6+ 才支持的值，CentOS 7 自带 7.4，写了会直接报错）
SSH_OPTS=(-o ConnectTimeout=15 -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR)

# 运行期变量
ALIAS=""; DB_IP=""; BEGIN_TIME=""; END_TIME=""
SNAP_MODE=0; SNAP_ARG1=""; SNAP_ARG2=""
LIST_MODE=0; LIST_N=20
CLEAN_REMOTE=0
REMOTE_ZSQL=""; CONN_EXPR=""
REPORT_NAME=""; LOG_FILE=""
BEGIN_TS=""; END_TS=""
SNAP_MIN=""; SNAP_MIN_TS=""; SNAP_MAX=""; SNAP_MAX_TS=""; SNAP_CNT=""

# ---------------------------------------------------------------------------
# 1. 基础函数
# ---------------------------------------------------------------------------
usage() {
    cat <<'EOF'
用法:
  export_wsr.sh <数据库标识> <数据库IP> <开始时间> <结束时间>
  export_wsr.sh <数据库标识> <数据库IP> --snap <起快照号> <止快照号>
  export_wsr.sh --list <数据库IP> [N]

时间格式: yyyyMMddhh (10 位, hh=00~23)

示例:
  export_wsr.sh com 10.11.139.113 2026110400 2026110500
  export_wsr.sh csa 10.11.139.116 2026110400 2026110500
  export_wsr.sh smc 10.11.139.122 --snap 11411 11416
  export_wsr.sh --list 10.11.139.113 30

选项:
  --snap MIN MAX    直接指定快照号区间, 跳过按时间定位
  --clean-remote    回传成功后删除目标机报告(默认保留)
  --list            只列出最近 N 个快照, 不生成报告 (写法: --list <IP> [N])
  --no-sql          不导出 SQL 全文 (默认会导出)
  -h, --help        显示本帮助

产出:
  目标机 /home/omm/export_wsr/wsr_<标识>_<开始>_<结束>.html
  本  机 /home/omm/export_wsr/wsr_<标识>_<开始>_<结束>.html
         /home/omm/export_wsr/wsr_<标识>_<开始>_<结束>.sql       (SQL 全文)
         /home/omm/export_wsr/wsr_<标识>_<开始>_<结束>.sqlid.txt (SQL_ID 清单)
EOF
    exit 1
}

# 双写：屏幕 + 日志。刻意不用 exec > >(tee ...)，进程替换的 tee 会在
# 脚本退出时被截断，最后几行常丢。
log() {
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    printf '%s\n' "$line"
    [ -n "$LOG_FILE" ] && printf '%s\n' "$line" >> "$LOG_FILE"
    return 0
}

# 缩进打印外部命令的多行输出（同样双写）
log_block() {
    local indent="${1:-    }" line
    while IFS= read -r line; do
        printf '%s%s\n' "$indent" "$line"
        [ -n "$LOG_FILE" ] && printf '%s%s\n' "$indent" "$line" >> "$LOG_FILE"
    done
    return 0
}

die() { log "ERROR: $*"; exit 1; }

# 20261030180000 -> 2026-10-30 18:00:00
fmt_ts() {
    local t="$1"
    if [ ${#t} -eq 14 ]; then
        printf '%s-%s-%s %s:%s:%s' "${t:0:4}" "${t:4:2}" "${t:6:2}" "${t:8:2}" "${t:10:2}" "${t:12:2}"
    else
        printf '%s' "$t"
    fi
}

# 校验 yyyyMMddhh
check_time() {
    local t="$1" name="$2"
    case "$t" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) : ;;
        *) die "${name}时间格式错误：'$t'，应为 yyyyMMddhh（10 位数字）" ;;
    esac
    local y="${t:0:4}" m="${t:4:2}" d="${t:6:2}" h="${t:8:2}"
    # 10# 前缀：08/09 按八进制解析会报 value too great for base
    local mi=$((10#$m)) di=$((10#$d)) hi=$((10#$h))
    [ "$mi" -ge 1 ] && [ "$mi" -le 12 ] || die "${name}时间月份非法：$m"
    [ "$di" -ge 1 ] && [ "$di" -le 31 ] || die "${name}时间日期非法：$d"
    [ "$hi" -ge 0 ] && [ "$hi" -le 23 ] || die "${name}时间小时非法：$h（应为 00~23）"
    date -d "${y}-${m}-${d}" +%Y%m%d >/dev/null 2>&1 \
        || die "${name}时间不是有效日期：${y}-${m}-${d}"
}

check_snap() {
    case "$1" in
        ''|*[!0-9]*) die "快照号必须是正整数：'$1'" ;;
    esac
    [ "$1" -gt 0 ] || die "快照号必须大于 0：'$1'"
}

# ---------------------------------------------------------------------------
# 2. 远端执行封装
# ---------------------------------------------------------------------------
rexec() {          # 远端执行一条命令串
    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" "$1"
}

rexec_login() {    # 登录 shell：为了拿到 GaussDB 的 PATH / 环境变量
    local q
    q="$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
    ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" "bash -lc '${q}'"
}

zsql_exec() {      # $1 = SQL，走 stdin 喂给远端 zsql（SYS 本地登录）
    printf '%s\n' "$1" \
        | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" "${REMOTE_ZSQL} ${CONN_EXPR}"
}

# 判断「脚本执行服务器」是否就是「目标数据库服务器」这台机器。
# 先比 /etc/machine-id（最可靠），拿不到再退回比 hostname。
same_host() {
    local lmid rmid lh rh
    lmid="$(cat /etc/machine-id 2>/dev/null | tr -d ' \r\n')"
    rmid="$(rexec 'cat /etc/machine-id 2>/dev/null' 2>/dev/null | tr -d ' \r\n' | head -1)"
    if [ -n "$lmid" ] && [ -n "$rmid" ]; then
        [ "$lmid" = "$rmid" ]
        return
    fi
    lh="$(hostname 2>/dev/null | tr -d '\r\n')"
    rh="$(rexec 'hostname' 2>/dev/null | tr -d '\r\n' | head -1)"
    [ -n "$lh" ] && [ "$lh" = "$rh" ]
}

# ---------------------------------------------------------------------------
# 3. 参数解析
# ---------------------------------------------------------------------------
[ $# -lt 1 ] && usage

POS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)      usage ;;
        --clean-remote) CLEAN_REMOTE=1; shift ;;
        --no-sql)       WITH_SQL=0; shift ;;
        --with-sql)     WITH_SQL=1; shift ;;
        --list)         LIST_MODE=1; shift ;;
        --snap)
            SNAP_MODE=1
            [ $# -ge 3 ] || die "--snap 需要两个参数：--snap <起快照号> <止快照号>"
            SNAP_ARG1="$2"; SNAP_ARG2="$3"; shift 3 ;;
        --)             shift; POS+=("$@"); break ;;
        -*)             die "未知选项：$1（用 -h 查看用法）" ;;
        *)              POS+=("$1"); shift ;;
    esac
done

if [ "$LIST_MODE" = "1" ]; then
    [ ${#POS[@]} -lt 1 ] && usage
    DB_IP="${POS[0]}"
    ALIAS="list"
    # 第二个位置参数是可选的数量：--list <IP> [N]
    if [ ${#POS[@]} -ge 2 ]; then
        case "${POS[1]}" in
            ''|*[!0-9]*) die "--list 的数量必须是正整数：'${POS[1]}'" ;;
            *) LIST_N="${POS[1]}" ;;
        esac
        [ "$LIST_N" -gt 0 ] || die "--list 的数量必须大于 0"
    fi
elif [ "$SNAP_MODE" = "1" ]; then
    [ ${#POS[@]} -lt 2 ] && usage
    ALIAS="${POS[0]}"; DB_IP="${POS[1]}"
else
    [ ${#POS[@]} -lt 4 ] && usage
    ALIAS="${POS[0]}"; DB_IP="${POS[1]}"
    BEGIN_TIME="${POS[2]}"; END_TIME="${POS[3]}"
fi

case "$ALIAS" in
    *[!A-Za-z0-9_-]*) die "数据库标识只能包含字母、数字、下划线、连字符：'$ALIAS'" ;;
esac
case "$DB_IP" in
    ''|*[!0-9A-Za-z.:-]*) die "数据库 IP 不合法：'$DB_IP'" ;;
esac

if [ "$LIST_MODE" != "1" ]; then
    if [ "$SNAP_MODE" = "1" ]; then
        check_snap "$SNAP_ARG1"; check_snap "$SNAP_ARG2"
        [ "$SNAP_ARG1" -lt "$SNAP_ARG2" ] \
            || die "起快照号必须小于止快照号（当前 ${SNAP_ARG1} >= ${SNAP_ARG2}），否则 WSR 会报 GS-00601"
        REPORT_NAME="wsr_${ALIAS}_snap_${SNAP_ARG1}_${SNAP_ARG2}"
    else
        check_time "$BEGIN_TIME" "开始"
        check_time "$END_TIME"   "结束"
        [ "$BEGIN_TIME" -lt "$END_TIME" ] \
            || die "开始时间必须早于结束时间（当前 ${BEGIN_TIME} >= ${END_TIME}）"
        REPORT_NAME="wsr_${ALIAS}_${BEGIN_TIME}_${END_TIME}"
        BEGIN_TS="${BEGIN_TIME}0000"      # yyyyMMddhh -> yyyyMMddhhmmss
        END_TS="${END_TIME}0000"
    fi
fi

# ---------------------------------------------------------------------------
# 4. 目录与日志
# ---------------------------------------------------------------------------
mkdir -p "$LOCAL_DIR" "$LOG_DIR" 2>/dev/null || die "无法创建本地目录：$LOCAL_DIR / $LOG_DIR"
if [ "$LIST_MODE" = "1" ]; then
    LOG_FILE="${LOG_DIR}/wsr_list_${DB_IP//[:\/]/_}_$(date +%H%M%S).log"
else
    LOG_FILE="${LOG_DIR}/${REPORT_NAME}_$(date +%H%M%S).log"
fi
: > "$LOG_FILE" 2>/dev/null || true
find "$LOG_DIR" -name '*.log' -mtime +"$KEEP_DAYS" -exec rm -f {} \; 2>/dev/null || true

if [ "$LIST_MODE" = "1" ]; then
    log "=========================================================="
    log " 查看快照清单"
    log " 目标主机 : ${SSH_USER}@${DB_IP}:${SSH_PORT}"
    log "=========================================================="
else
    log "=========================================================="
    log " GaussDB WSR 报告导出"
    log " 数据库标识 : ${ALIAS}"
    log " 目标主机   : ${SSH_USER}@${DB_IP}:${SSH_PORT}"
    if [ "$SNAP_MODE" = "1" ]; then
        log " 快照区间   : ${SNAP_ARG1} ~ ${SNAP_ARG2}（直接指定）"
    else
        log " 时间范围   : ${BEGIN_TIME} ~ ${END_TIME}（按 ADM_HIST_SNAPSHOT 定位）"
    fi
    log " 报告名称   : ${REPORT_NAME}.html"
    log " 目标机目录 : ${REMOTE_DIR}"
    log " 本机目录   : ${LOCAL_DIR}"
    log "=========================================================="
fi

# ---------------------------------------------------------------------------
# 5. ssh 连通性
# ---------------------------------------------------------------------------
log "--- 检查 ssh 连接 ---"
if ! ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" true >/dev/null 2>&1; then
    die "ssh 互信不通：${SSH_USER}@${DB_IP}
       先在执行服务器建立互信：
         ssh-copy-id -p ${SSH_PORT} ${SSH_USER}@${DB_IP}
       再验证（必须免密返回 ok）：
         ssh -o BatchMode=yes ${SSH_USER}@${DB_IP} 'echo ok'"
fi
log "[OK] ssh 可用"

# ---------------------------------------------------------------------------
# 6. 探测 zsql 与本地 SYS 连接方式
# ---------------------------------------------------------------------------
log "--- 探测目标机 zsql ---"
case "$ZSQL_BIN" in
    /*) REMOTE_ZSQL="$ZSQL_BIN" ;;
    *)  REMOTE_ZSQL="$(rexec_login "command -v ${ZSQL_BIN} 2>/dev/null" | tr -d '\r' | grep -E '^/' | head -1)" ;;
esac
if [ -z "$REMOTE_ZSQL" ]; then
    die "目标机找不到 ${ZSQL_BIN}。请在目标机确认：
         bash -lc 'command -v zsql; echo \$PATH'
       已知绝对路径时可指定：
         ZSQL_BIN=/opt/gaussdb/app/bin/zsql $0 ..."
fi
log "[OK] zsql : ${REMOTE_ZSQL}"

log "--- 验证 zsql / as SYSDBA 本地登录 ---"

# 探活语句刻意不用 DUAL：部分 GaussDB T 实例没有 DUAL 表，
# 会报 GS-00843 The table or view SYS.DUAL does not exist，
# 从而被误判成"登录失败"。这里直接用 ADM_HIST_SNAPSHOT —— 反正后面也要查它。
PROBE_SQL="SELECT TO_CHAR(COUNT(*)) AS PROBE_CNT FROM ADM_HIST_SNAPSHOT;"

PROBE_OUT=""
INSTANCE_DOWN=0
detect_conn() {
    local cand out
    for cand in "/ as SYSDBA" "'/ as SYSDBA'"; do
        out="$(printf '%s\n' "$PROBE_SQL" \
            | ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" \
              "${REMOTE_ZSQL} ${cand}" 2>&1 | tr -d '\r')"
        # 0) 实例根本没在服务：uds socket 连不上。换连接串写法也没用，直接报。
        if printf '%s\n' "$out" | grep -qiE 'GS-00332|uds connection|uds_emerg|Connection refused|errno: *111'; then
            PROBE_OUT="$out"; INSTANCE_DOWN=1; return 2
        fi
        # 1) 认证/登录失败：换下一种连接串写法继续试
        if printf '%s\n' "$out" | grep -qiE 'not logged on|invalid user|cannot connect|login denied|is locked|account locked|authentication'; then
            PROBE_OUT="$out"; continue
        fi
        # 2) 有纯数字行 = 连上且 ADM_HIST_SNAPSHOT 可见，最理想
        if printf '%s\n' "$out" | grep -qE '^[[:space:]]*[0-9]+[[:space:]]*$'; then
            CONN_EXPR="$cand"; PROBE_LEVEL="full"; return 0
        fi
        # 3) 连上了，但探活语句本身报错（对象不存在 / 权限不足等）：
        #    不算登录失败，继续往下走，让后续步骤暴露真实原因
        if printf '%s\n' "$out" | grep -qiE 'connected|GS-[0-9]{5}|ORA-[0-9]{5}'; then
            CONN_EXPR="$cand"; PROBE_LEVEL="partial"; PROBE_OUT="$out"; return 0
        fi
        PROBE_OUT="$out"
    done
    return 1
}

detect_conn
CONN_RC=$?
if [ "$CONN_RC" = "2" ]; then
    log "[FAIL] zsql 连接实例失败："
    printf '%s\n' "${PROBE_OUT:-（无输出）}" | log_block
    die "目标机 ${DB_IP} 上的数据库实例连不上（UDS 本地 socket 被拒绝，errno 111）。
       这不是脚本/网络问题：ssh 和 zsql 都正常，是实例没在提供服务。
       常见原因：
         · 实例未启动，或正在启动/重启中
         · 实例已挂，socket 文件残留
         · 这台是备机/该 DN 不对外提供服务
       在目标机检查：
         ps -ef | grep -i zengine | grep -v grep
         ls -l /opt/gaussdb/data/data_dn1/protect/uds_emerg.server
         zctl status            # 或 gs_ctl status -D <数据目录>
       实例起来之后再重跑本脚本。"
fi
if [ "$CONN_RC" != "0" ]; then
    log "[FAIL] 本机 zsql 登录返回："
    printf '%s\n' "${PROBE_OUT:-（无输出）}" | log_block
    die "无法通过 zsql 以 SYSDBA 本地登录。
       手工在目标机验证：
         ssh ${SSH_USER}@${DB_IP}
         ${REMOTE_ZSQL} / as SYSDBA
       常见原因：SYS 被锁 / 目标机环境变量未加载 / 需在 omm 下执行。"
fi
log "[OK] 登录方式：${REMOTE_ZSQL} ${CONN_EXPR}"
if [ "$PROBE_LEVEL" = "partial" ]; then
    log "[WARN] 登录成功，但探活语句有报错（下面会继续尝试取快照）："
    printf '%s\n' "$PROBE_OUT" | log_block
fi

rexec "mkdir -p '${REMOTE_DIR}' && chmod 700 '${REMOTE_DIR}'" \
    || die "目标机创建目录失败：${REMOTE_DIR}"
log "[OK] 目标机目录就绪：${REMOTE_DIR}"

# ---------------------------------------------------------------------------
# 7. 拉取快照清单（一次查询，本地解析）
# ---------------------------------------------------------------------------
log "--- 查询 ADM_HIST_SNAPSHOT ---"

# 只用最基础的两列拼接：不依赖 DUAL，也不依赖 NVL / STARTUP_TIME，
# 换了版本或对象结构不同也不会一上来就报错。
SQL_DUMP="SELECT TO_CHAR(SNAP_ID) || '|' || TO_CHAR(SNAP_TIME,'YYYYMMDDHH24MISS')
  FROM ADM_HIST_SNAPSHOT
 ORDER BY SNAP_TIME DESC;"

SNAP_RAW="$(zsql_exec "$SQL_DUMP" 2>&1 | tr -d '\r')"
# 去掉行首尾空白再匹配：部分客户端会把列值按列宽右/左补齐
SNAP_ROWS="$(printf '%s\n' "$SNAP_RAW" \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | grep -E '^[0-9]+\|[0-9]{14}$')"

if [ -z "$SNAP_ROWS" ]; then
    log "[FAIL] 查询输出："
    printf '%s\n' "$SNAP_RAW" | log_block
    die "没能从 ADM_HIST_SNAPSHOT 取到任何快照记录。
       请手工确认：
         SELECT * FROM ADM_HIST_SNAPSHOT ORDER BY SNAP_TIME DESC;
         SELECT STATUS FROM ADM_HIST_WR_CONTROL;    -- 自动快照开关，期望 Y"
fi

# 按快照时间升序重排，便于后续比对。
# 不用进程替换 < <(...)：POSIX 模式下会被禁用（sh 调用会报语法错误）。
# here-string 在普通 bash 和 POSIX 模式下都可用，也免去临时文件。
SORTED_SNAPS="$(printf '%s\n' "$SNAP_ROWS" | sort -t'|' -k2,2)"
ROWS=()
while IFS= read -r line; do ROWS+=("$line"); done <<< "$SORTED_SNAPS"
TOTAL_SNAP=${#ROWS[@]}
log "[OK] 已取到 ${TOTAL_SNAP} 个快照"

# --list 模式：打印最近 N 个后退出
if [ "$LIST_MODE" = "1" ]; then
    log "--- 最近 ${LIST_N} 个快照（按时间倒序）---"
    i=0
    for (( idx=${#ROWS[@]}-1; idx >= 0; idx-- )); do
        IFS='|' read -r id ts st <<< "${ROWS[$idx]}"
        printf '%sSNAP %-12s %s\n' "    " "$id" "$(fmt_ts "$ts")" | log_block
        i=$((i+1))
        [ "$i" -ge "$LIST_N" ] && break
    done
    log "日志：${LOG_FILE}"
    exit 0
fi

# ---------------------------------------------------------------------------
# 8. 定位快照区间
# ---------------------------------------------------------------------------
if [ "$SNAP_MODE" = "1" ]; then
    SNAP_MIN="$SNAP_ARG1"
    SNAP_MAX="$SNAP_ARG2"
    SNAP_MIN_TS=""; SNAP_MAX_TS=""
    for row in "${ROWS[@]}"; do
        IFS='|' read -r id ts st <<< "$row"
        [ "$id" = "$SNAP_MIN" ] && SNAP_MIN_TS="$ts"
        [ "$id" = "$SNAP_MAX" ] && SNAP_MAX_TS="$ts"
    done
    log "--- 使用指定快照区间：SNAP ${SNAP_MIN} ~ ${SNAP_MAX} ---"
    [ "$SNAP_MIN" -lt "$SNAP_MAX" ] || die "起快照号必须小于止快照号"
else
    log "--- 按时间定位快照号 ---"
    log "     开始 ${BEGIN_TIME}  ->  ${BEGIN_TS:0:4}-${BEGIN_TS:4:2}-${BEGIN_TS:6:2} ${BEGIN_TS:8:2}:${BEGIN_TS:10:2}:${BEGIN_TS:12:2}"
    log "     结束 ${END_TIME}  ->  ${END_TS:0:4}-${END_TS:4:2}-${END_TS:6:2} ${END_TS:8:2}:${END_TS:10:2}:${END_TS:12:2}"

    # 开始：不早于开始时间的最小快照（升序第一个满足 >= 的）
    for row in "${ROWS[@]}"; do
        IFS='|' read -r id ts st <<< "$row"
        if (( 10#$ts >= 10#$BEGIN_TS )); then SNAP_MIN="$id"; SNAP_MIN_TS="$ts"; break; fi
    done
    # 结束：不晚于结束时间的最大快照（升序最后一个满足 <= 的）
    for row in "${ROWS[@]}"; do
        IFS='|' read -r id ts st <<< "$row"
        if (( 10#$ts <= 10#$END_TS )); then SNAP_MAX="$id"; SNAP_MAX_TS="$ts"; fi
    done

    if [ -z "$SNAP_MIN" ]; then
        die "开始时间 ${BEGIN_TIME} 之后没有可用快照（快照可能已被清理或时间在未来）。
       现有最新快照：$(fmt_ts "$(printf '%s' "${ROWS[${#ROWS[@]}-1]}" | awk -F'|' '{print $2}')")
       可用 --list ${DB_IP} 查看清单。"
    fi
    if [ -z "$SNAP_MAX" ]; then
        die "结束时间 ${END_TIME} 之前没有可用快照。
       现有最早快照：$(fmt_ts "$(printf '%s' "${ROWS[0]}" | awk -F'|' '{print $2}')")
       可用 --list ${DB_IP} 查看清单。"
    fi
    if [ "$SNAP_MIN" -ge "$SNAP_MAX" ]; then
        die "区间内快照不足（起 SNAP ${SNAP_MIN}，止 SNAP ${SNAP_MAX}）。
       WSR 要求起快照号严格小于止快照号。请放宽时间范围，或用 --snap 指定。"
    fi
    log "[OK] 快照区间：SNAP ${SNAP_MIN} ~ ${SNAP_MAX}"
fi

log "     起快照时间：$(fmt_ts "${SNAP_MIN_TS:-未知}")"
log "     止快照时间：$(fmt_ts "${SNAP_MAX_TS:-未知}")"

# 统计区间内快照数
SNAP_CNT=0
for row in "${ROWS[@]}"; do
    IFS='|' read -r id ts _ <<< "$row"
    if [ "$id" -ge "$SNAP_MIN" ] && [ "$id" -le "$SNAP_MAX" ]; then
        SNAP_CNT=$((SNAP_CNT+1))
    fi
done
log "     区间内快照数：${SNAP_CNT} 个"

# 重启检查：单独查一次，查不了就跳过（不影响主流程）
RESTART_SQL="SELECT TO_CHAR(COUNT(DISTINCT STARTUP_TIME)) AS CNT_RESTART
  FROM ADM_HIST_SNAPSHOT
 WHERE SNAP_ID BETWEEN ${SNAP_MIN} AND ${SNAP_MAX};"
RESTART_OUT="$(zsql_exec "$RESTART_SQL" 2>&1 | tr -d '\r')"
RESTART_CNT="$(printf '%s\n' "$RESTART_OUT" | grep -E '^[[:space:]]*[0-9]+[[:space:]]*$' | tr -d ' ' | head -1)"
if [ -z "$RESTART_CNT" ]; then
    log "[WARN] 重启检查跳过（STARTUP_TIME 列不可用或无权限），继续执行"
elif [ "$RESTART_CNT" -gt 1 ]; then
    die "区间 SNAP ${SNAP_MIN}~${SNAP_MAX} 内数据库重启过（DB_STARTUP_TIME 有 ${RESTART_CNT} 个不同值）。
       WSR 要求两个快照之间不能重启，否则生成失败。
       请缩小范围避开重启点，或用 --snap 精确指定区间。"
else
    log "[OK] 区间内无重启记录"
fi

[ "$SNAP_CNT" -ge 2 ] \
    || log "[WARN] 区间内快照数不足 2 个，WSR 可能无法生成有效对比，请留意输出"

# ---------------------------------------------------------------------------
# 9. 生成 WSR 报告
# ---------------------------------------------------------------------------
RPATH="${REMOTE_DIR}/${REPORT_NAME}.html"

# WSR 硬约束：输出文件必须不存在。
# 有同名文件时先改名备份（而不是直接删），避免误删上一次的报告。
log "--- 处理目标机同名旧文件（WSR 要求输出文件不存在）---"
R_BAK="${RPATH}.$(date +%Y%m%d%H%M%S).bak"
BK_OUT="$(rexec "if [ -f '${RPATH}' ]; then mv -f '${RPATH}' '${R_BAK}' && echo BACKED; else echo NONE; fi" 2>&1 | tr -d '\r')"
case "$BK_OUT" in
    *BACKED*) log "     目标机同名旧报告已备份 -> ${R_BAK}" ;;
    *NONE*)   log "     目标机无同名文件" ;;
    *)        die "无法处理目标机同名文件：${RPATH}（检查目录写权限）
       ${BK_OUT}" ;;
esac

log "--- 执行 wsr ${SNAP_MIN} ${SNAP_MAX} \"${RPATH}\" ---"
WSR_OUT="$(zsql_exec "wsr ${SNAP_MIN} ${SNAP_MAX} \"${RPATH}\";" 2>&1 | tr -d '\r')"
printf '%s\n' "$WSR_OUT" | log_block

if printf '%s\n' "$WSR_OUT" | grep -q 'GS-00601'; then
    die "WSR 报 GS-00601：起快照号大于止快照号（${SNAP_MIN} / ${SNAP_MAX}）"
fi
if printf '%s\n' "$WSR_OUT" | grep -qi 'Build failed'; then
    die "WSR 报 Build failed，常见原因：
       · 两快照间数据库重启过
       · 两快照间执行过 ALTER SYSTEM RESET STATISTIC
       · zsql 客户端字符集与服务端不一致
       手工复核：${REMOTE_ZSQL} / as SYSDBA  然后  wsr ${SNAP_MIN} ${SNAP_MAX} \"${RPATH}\";"
fi
if ! printf '%s\n' "$WSR_OUT" | grep -qi 'Generation Success'; then
    die "未检测到 'WSR report Generation Success'，生成可能失败，请核对上面输出。"
fi
log "[OK] 生成成功"

R_SIZE="$(rexec "stat -c%s '${RPATH}' 2>/dev/null || wc -c < '${RPATH}'" | tr -d '\r' | head -1)"
R_SIZE="${R_SIZE//[!0-9]/}"
if [ -z "$R_SIZE" ] || [ "$R_SIZE" -le 0 ]; then
    die "目标机报告不存在或为 0 字节：${RPATH}"
fi
if   [ "$R_SIZE" -lt 1024 ];    then log "     报告大小：${R_SIZE} 字节"
elif [ "$R_SIZE" -lt 1048576 ]; then log "     报告大小：$(( R_SIZE / 1024 )) KB"
else                                 log "     报告大小：$(( R_SIZE / 1048576 )) MB"
fi

# ---------------------------------------------------------------------------
# 10. 回传并校验
# ---------------------------------------------------------------------------
TARGET="${LOCAL_DIR}/${REPORT_NAME}.html"

# 关键场景：脚本就运行在数据库服务器上，且 LOCAL_DIR == REMOTE_DIR。
# 这时 TARGET 和 RPATH 是【同一个文件】——绝不能再 mv 备份，更不能 scp 自己到自己，
# 否则会把刚生成的报告改名/截断（现场踩过：备份后 scp 报 No such file or directory）。
SAME_FILE=0
# 追加 [ -s "$RPATH" ]：只有本机确实能看到这个文件才认定"同一份"，
# 万一 hostname 撞车之类的误判，会自动退回 scp，不会把报告弄丢。
if [ "${LOCAL_DIR%/}" = "${REMOTE_DIR%/}" ] && same_host && [ -s "$RPATH" ]; then
    SAME_FILE=1
fi

if [ "$SAME_FILE" = "1" ]; then
    TARGET="$RPATH"
    log "--- 执行服务器即目标机且目录相同，报告已在位，跳过回传 ---"
else
    if [ -s "$TARGET" ]; then
        BAK="${TARGET}.$(date +%Y%m%d%H%M%S).bak"
        mv -f "$TARGET" "$BAK" && log "     已备份同名旧文件 -> ${BAK}"
    fi

    log "--- scp 回传 ---"
    scp -q "${SSH_OPTS[@]}" -P "$SSH_PORT" \
        "${SSH_USER}@${DB_IP}:${RPATH}" "$TARGET" \
        || die "scp 回传失败：${SSH_USER}@${DB_IP}:${RPATH} -> ${TARGET}"
fi

[ -s "$TARGET" ] || die "本地文件为空或不存在：${TARGET}"

L_SIZE="$(wc -c < "$TARGET" | tr -d ' \r')"
if [ "$SAME_FILE" = "1" ]; then
    log "[OK] 报告已在位（${L_SIZE} 字节）"
else
    [ "$L_SIZE" -eq "$R_SIZE" ] \
        || die "回传大小不一致：目标机 ${R_SIZE} 字节，本机 ${L_SIZE} 字节"
    log "[OK] 大小一致（${R_SIZE} 字节）"

    # md5 双端比对（任一端无 md5sum 就跳过）
    R_MD5="$(rexec "md5sum '${RPATH}' 2>/dev/null | cut -d' ' -f1" | tr -d '\r' | grep -E '^[0-9a-f]{32}$' | head -1)"
    L_MD5="$(md5sum "$TARGET" 2>/dev/null | cut -d' ' -f1)"
    if [ -n "$R_MD5" ] && [ -n "$L_MD5" ]; then
        [ "$R_MD5" = "$L_MD5" ] || die "md5 不一致：目标机 ${R_MD5}，本机 ${L_MD5}"
        log "[OK] md5 一致（${L_MD5}）"
    else
        log "[WARN] 任一端无 md5sum，已完成大小校验"
    fi
fi

if grep -qi 'Workload Statistics' "$TARGET" 2>/dev/null; then
    TITLE="$(grep -oiE 'Snap(s| Id)?[^<]{0,40}' "$TARGET" | head -1)"
    log "[OK] 内容校验通过（含 Workload Statistics）${TITLE:+，${TITLE}}"
else
    log "[WARN] 文件里未找到 'Workload Statistics'，可能不是完整报告，建议打开确认"
fi

# ---------------------------------------------------------------------------
# 11. 附带导出 SQL 全文
#    WSR 报告里 SQL 文本只保留前 30 个字符（原始报告就是 "SELECT * FROM ( SELECT TMP.*, ..."），
#    做优化分析时不够用。这里按报告里的 SQL_ID 去历史视图把完整语句取回来，
#    生成同名 .sql 文件（外加一份纯 ID 清单 .sqlid.txt）。
# ---------------------------------------------------------------------------
if [ "$WITH_SQL" = "1" ]; then
    log "--- 导出 SQL 全文（按报告中的 SQL_ID）---"

    IDS_FILE="${LOCAL_DIR}/${REPORT_NAME}.sqlid.txt"
    SQL_FILE="${LOCAL_DIR}/${REPORT_NAME}.sql"

    # 报告里 SQL_ID 是锚点：<a class="wsrc" href="#1492991088">1492991088</a>
    grep -o 'href="#[0-9]\{9,10\}"' "$TARGET" 2>/dev/null \
        | sed 's/.*#//; s/"$//' | sort -u > "$IDS_FILE"
    ID_CNT="$(wc -l < "$IDS_FILE" 2>/dev/null | tr -d ' ')"
    ID_CNT="${ID_CNT:-0}"

    if [ "$ID_CNT" -eq 0 ]; then
        log "[WARN] 报告里没提取到 SQL_ID（报告结构可能不同），跳过 SQL 全文导出"
        rm -f "$IDS_FILE"
    else
        log "     提取到 ${ID_CNT} 个 SQL_ID -> $(basename "$IDS_FILE")"

        SQL_SRC="ADM_HIST_SQLTEXT"          # 历史视图：与导出的快照区间对得上
        SQL_BATCH="${SQL_BATCH:-100}"       # 每批 IN 的个数

        {
            echo "-- ============================================================"
            echo "-- GaussDB WSR 配套：SQL 全文导出"
            echo "-- 来源报告 : ${REPORT_NAME}.html"
            echo "-- 数据库   : ${ALIAS} (${DB_IP})"
            echo "-- 快照区间 : SNAP ${SNAP_MIN} ~ ${SNAP_MAX}"
            echo "-- SQL_ID 数: ${ID_CNT}"
            echo "-- 生成时间 : $(date '+%Y-%m-%d %H:%M:%S')"
            echo "-- 说明     : WSR 报告只保留 SQL 前 30 字符，此为按 SQL_ID 回查的完整文本"
            echo "-- ============================================================"
            echo
        } > "$SQL_FILE"

        # 取一批：$1=视图名  $2='id1','id2',...
        fetch_batch() {
            zsql_exec "SELECT SQL_ID || '|' || SQL_TEXT AS SQLTXT
  FROM $1
 WHERE SQL_ID IN ($2);" 2>&1 | tr -d '\r'
        }

        # 把一批原始输出解析成 SQL 块追加到文件（按行首 ID| 切分，续行归入上一条）
        parse_batch() {
            awk -v outf="$SQL_FILE" '
                function flush() {
                    if (pid == "" || (pid in seen)) return
                    seen[pid] = 1
                    print "-- ============================================================" >> outf
                    print "-- SQL_ID: " pid >> outf
                    print "-- ============================================================" >> outf
                    if (pbuf == "") print "（该 SQL_ID 在视图中文本为空）" >> outf
                    else             print pbuf >> outf
                    print "" >> outf
                }
                BEGIN { pid = ""; pbuf = "" }
                {
                    line = $0
                    if (line ~ /^[0-9]{9,10}\|/) {
                        flush()
                        split(line, a, "|")
                        pid  = a[1]
                        pbuf = substr(line, length(pid) + 2)
                        next
                    }
                    if (pid == "") next
                    if (line ~ /^[[:space:]]*-+[[:space:]]*$/) next
                    if (line ~ /^[[:space:]]*[0-9]+ rows? fetched\./) next
                    if (line ~ /^[[:space:]]*SQL>[[:space:]]*$/) next
                    if (line ~ /^[[:space:]]*$/) next
                    pbuf = pbuf "\n" line
                }
                END { flush(); close(outf) }
            '
        }

        i=1; done_n=0; switched=0
        while [ "$i" -le "$ID_CNT" ]; do
            INLIST="$(sed -n "${i},$((i + SQL_BATCH - 1))p" "$IDS_FILE" \
                | awk '{ if (NR > 1) printf ","; printf "\047%s\047", $1 }')"
            OUT="$(fetch_batch "$SQL_SRC" "$INLIST")"

            # 首选视图不可用（版本差异/权限）：退回到当前游标缓存 DV_SQLS
            if [ "$switched" = "0" ] && printf '%s\n' "$OUT" | grep -qiE 'GS-[0-9]{5}|ORA-[0-9]{5}'; then
                ALT="$(fetch_batch "SYS.DV_SQLS" "$INLIST")"
                if ! printf '%s\n' "$ALT" | grep -qiE 'GS-[0-9]{5}|ORA-[0-9]{5}'; then
                    SQL_SRC="SYS.DV_SQLS"; OUT="$ALT"; switched=1
                    log "[WARN] ADM_HIST_SQLTEXT 不可用，改用 SYS.DV_SQLS（只有当前游标缓存，旧 SQL 可能查不到）"
                fi
            fi

            printf '%s\n' "$OUT" | parse_batch
            done_n=$((done_n + SQL_BATCH))
            [ "$done_n" -gt "$ID_CNT" ] && done_n=$ID_CNT
            log "     进度：${done_n}/${ID_CNT}"
            i=$((i + SQL_BATCH))
        done

        MATCHED="$(grep -c '^-- SQL_ID: ' "$SQL_FILE" 2>/dev/null | tr -d ' ')"
        MATCHED="${MATCHED:-0}"

        # 未命中的 ID 单独留一份，方便人工补查
        MISS_FILE="${LOCAL_DIR}/${REPORT_NAME}.sqlid.missing.txt"
        grep '^-- SQL_ID: ' "$SQL_FILE" 2>/dev/null | sed 's/^-- SQL_ID: //' | sort -u > "${SQL_FILE}.matched.tmp"
        grep -vxF -f "${SQL_FILE}.matched.tmp" "$IDS_FILE" > "$MISS_FILE" 2>/dev/null
        rm -f "${SQL_FILE}.matched.tmp"
        MISS_CNT="$(wc -l < "$MISS_FILE" 2>/dev/null | tr -d ' ')"; MISS_CNT="${MISS_CNT:-0}"

        if [ "$MATCHED" -eq 0 ]; then
            log "[WARN] 一条 SQL 全文都没取到（视图 ${SQL_SRC} 无对应记录），仅保留 SQL_ID 清单"
            rm -f "$SQL_FILE" "$MISS_FILE"
        else
            log "[OK] SQL 全文：${MATCHED}/${ID_CNT} 条 -> $(basename "$SQL_FILE")"
            if [ "$MISS_CNT" -gt 0 ]; then
                log "[WARN] ${MISS_CNT} 个 SQL_ID 未取到全文（匿名块/DDL/已出缓存），清单在 $(basename "$MISS_FILE")"
                sed -n '1,5p' "$MISS_FILE" | log_block "       "
            else
                rm -f "$MISS_FILE"
            fi
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 12. 收尾
# ---------------------------------------------------------------------------
if [ "$CLEAN_REMOTE" = "1" ]; then
    # 同机同目录时，"目标机文件"就是报告本身，删了就没了
    if [ "$SAME_FILE" = "1" ]; then
        log "[WARN] 执行服务器即目标机，--clean-remote 会删掉报告本身，已忽略"
    else
        rexec "rm -f '${RPATH}'" >/dev/null 2>&1 || true
        log "--- 已删除目标机报告（--clean-remote）---"
    fi
else
    if [ "$SAME_FILE" = "1" ]; then
        log "--- 报告位置：${TARGET} ---"
    else
        log "--- 目标机保留：${RPATH}（加 --clean-remote 可删除）---"
    fi
fi

log "=========================================================="
log " 导出完成"
log " 报告     : ${TARGET}"
log " 快照区间 : SNAP ${SNAP_MIN} ~ ${SNAP_MAX}（${SNAP_CNT} 个快照）"
log " 覆盖时间 : $(fmt_ts "${SNAP_MIN_TS:-?}") ~ $(fmt_ts "${SNAP_MAX_TS:-?}")"
log " 日志     : ${LOG_FILE}"
log "=========================================================="
exit 0

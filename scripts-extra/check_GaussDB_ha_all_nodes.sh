#!/bin/bash
# =============================================================================
#  check_GaussDB_ha_all_nodes.sh  —  A7 ZAIN CRM 五套 GaussDB 主备角色/同步状态批量体检
#
#  位置   : /home/bservice/scripts/check_GaussDB_ha_all_nodes.sh
#           （与 config.env、smtp_send_email.sh / smtp_send_mail.sh 同目录）
#  版本   : v2.5 / 2026-12-03
#           v2.0 出 HTML + 发信；v2.1 改远端投递方式 + 自诊断 + 任务目录改名；
#           v2.2 ssh 选项版本自适应（accept-new 不支持则降级为 no），
#                修掉 85（OpenSSH 7.2）上 10 台瞬间全灭的问题；
#           v2.3 报告版面调整：「拓扑异常」「采集失败原始输出」移至文末，
#                正文改为 明细 → OS 探测 → 判读口径，横幅指引改为「见文末」；
#           v2.4 OS 探测并入主采集（payload 先打 OSINFO 再 exec zsql），
#                10 台节点全部有数据、不再二次 ssh；表格加「实例状态」列；
#           v2.5 明细表「读写」列着色（READ WRITE 绿 / READ ONLY 红）
#  文档   : 同目录 check_GaussDB_ha_all_nodes.md
#
#  做什么 :
#    ① 从执行机（bservice@pr-k8s01）ssh 到每个 DB 节点的 omm 用户，执行
#       SQL-5（角色自适应判定，详见 sql/ha_role_sync_check.sql），一次拿回
#       角色/状态/读写/链路/回放延迟/结论
#    ② 连不上的节点自动留证：原始输出落盘并写进报告（不再只显示"连不上"），
#       同时补一次 OS 探测（实例目录 + zengine 进程）
#    ③ 自动识别拓扑异常：主库跑在 -b 节点、主库链路断连、整库两节点均失联
#    ④ 生成 HTML 报告 → 打包 zip → 调 smtp_send_email.sh 发信
#
#  远端投递为什么这么写（v2.1 关键改动）:
#    旧版把整条 SQL 塞进 ssh 的命令行参数（ssh omm@h "zsql ... -c \"$SQL\""），
#    多行 + 多层引号 + 非交互 shell 的 PATH，任何一环不对就整台失败，而且报错
#    只有一句"连不上（无 GS 码）"，无从判断是 ssh 挂了还是 zsql 找不到。
#    现改为：本地生成一个执行体脚本（含 zsql 路径探测），用
#        ssh omm@<node> 'bash -s'  < 执行体
#    通过 stdin 送过去，远端 bash 原样执行 —— 不经过引号拼接，且远端先自己
#    command -v zsql（找不到再试常见安装路径），找不到会回 NODIAG| 明确标识。
#
#  用法 :
#    ./check_GaussDB_ha_all_nodes.sh                  # 10 节点 + 出报告 + 发信
#    ./check_GaussDB_ha_all_nodes.sh -m               # 只出报告不发信（首次验证用）
#    ./check_GaussDB_ha_all_nodes.sh --diag           # 只做跳转连通性自检并打印原始输出
#    ./check_GaussDB_ha_all_nodes.sh --os             # 兼容保留：OS 探测已默认覆盖全部节点
#    ./check_GaussDB_ha_all_nodes.sh --mail-on-alarm  # 全绿时不发信（报告仍落盘）
#    ./check_GaussDB_ha_all_nodes.sh pr-db-plt-a pr-db-plt-b   # 只查指定节点
#    ./check_GaussDB_ha_all_nodes.sh -k 14            # 产物保留 14 天（默认 30）
#
#  退出码 : 0 全部 OK/WARN   1 存在 CRIT   2 存在连不上节点   3 发信失败
#
#  依赖   : ssh（bservice@执行机 → omm@DB节点 免密）、zsql、zip、
#           smtp_send_email.sh（或 smtp_send_mail.sh）
# =============================================================================

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

### -h 先于配置加载处理，保证配置文件缺失时也能看用法
usage() { awk 'NR>1 && /^#/ {sub(/^# ?/,""); if ($0 ~ /^=+$/ && n>0) exit; print; n++; next} NR>1 {exit}' "$0"; }
for _a in "$@"; do
    case "$_a" in -h|--help) usage; exit 0 ;; esac
done
unset _a

# -----------------------------------------------------------------------------
# 0. 配置（优先级：外部 export > config.env > 脚本默认）
# -----------------------------------------------------------------------------
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"
SELF_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"

if [ -z "${CONFIG_ENV:-}" ]; then
    if [ -r "${BIN_PATH}/config.env" ]; then
        CONFIG_ENV="${BIN_PATH}/config.env"
    elif [ -n "$SELF_DIR" ] && [ -r "${SELF_DIR}/config.env" ]; then
        CONFIG_ENV="${SELF_DIR}/config.env"
    else
        CONFIG_ENV="${BIN_PATH}/config.env"
    fi
fi
export CONFIG_ENV
if [ -r "$CONFIG_ENV" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_ENV" || echo "警告：配置文件加载失败，改用内置默认值：$CONFIG_ENV" >&2
fi

### 任务目录：/home/bservice/email/A7_Zain_CRM_GaussHACheck_<YYYYmmdd>_<HHMMSS>/
export EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"
TASKNAME="${TASKNAME:-A7_Zain_CRM_GaussHACheck_$(date +%Y%m%d_%H%M%S)}"
LOCAL_DIR="${EMAIL_BASE}/${TASKNAME}"
LOG_DIR="${LOCAL_DIR}/log"
FAIL_DIR="${LOCAL_DIR}/fail"
RUN_LOG="${LOG_DIR}/${TASKNAME}.log"
HTML_FILE="${LOCAL_DIR}/ha_check.html"
ZIP_FILE="${LOCAL_DIR}/${TASKNAME}.zip"
ROWS_FILE="${LOCAL_DIR}/ha_rows.txt"
OS_FILE="${LOCAL_DIR}/os_probe.txt"
ANOM_FILE="${LOCAL_DIR}/anomaly.txt"
PAYLOAD_FILE="${LOCAL_DIR}/.remote_payload.sh"

### SMTP（与磁盘/LDAP/WSR 巡检共用一套）
export EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
export EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
export EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"
export EMAIL_LOGPATH="${EMAIL_LOGPATH:-${EMAIL_BASE}/log}"

### 收件人：唯一定义处是 config.env 的 RECP_LIST，脚本内不留副本。
### 这里只解析不退出——-m（不发信）或 -h 时不需要收件人；真正发信前再校验。
RECP_TO_DEFAULT="$(IFS=';'; printf '%s' "${RECP_LIST[*]:-}")"
export RECP_TO="${HA_RECP_TO:-${RECP_TO:-${RECP_TO_DEFAULT}}}"
if [ -n "$RECP_TO" ]; then
    RECP_CNT=$(( $(printf '%s' "$RECP_TO" | tr -cd ';' | wc -c) + 1 ))
else
    RECP_CNT=0
fi

### 采集参数
### 跳转链路固定为：本机当前用户(bservice) --ssh--> DB节点 omm
SSH_USER="${HA_SSH_USER:-omm}"
SSH_BIN="$(command -v ssh 2>/dev/null || true)"
TIMEOUT_BIN="$(command -v timeout 2>/dev/null || true)"
SSH_VER="$([ -n "$SSH_BIN" ] && "$SSH_BIN" -V 2>&1 | head -1)"

### StrictHostKeyChecking=accept-new 只有 OpenSSH >= 7.6 才有。
### 老版本（85 上就是）遇到它会直接报 `command-line line 0: unsupported
### option "accept-new"` 并退出 255 —— 2026-12-03 首次上线时 10 台全
### "连不上（无 GS 码）" 的真因就是这一行，与数据库无关。
### 这里先探测本机 ssh 支不支持，不支持就退回历史版本都认的 no。
SSH_SHK="accept-new"
if [ -n "$SSH_BIN" ] && ! "$SSH_BIN" -o StrictHostKeyChecking=accept-new -G localhost >/dev/null 2>&1; then
    SSH_SHK="no"
fi
SSH_OPTS="-o ConnectTimeout=${HA_SSH_TIMEOUT:-8} -o StrictHostKeyChecking=${SSH_SHK} -o LogLevel=ERROR"
### 主机指纹变化 / known_hosts 不可写时的放宽参数（仅在首次失败后重试一次）
SSH_OPTS_RELAX="-o ConnectTimeout=${HA_SSH_TIMEOUT:-8} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
CMD_TIMEOUT="${HA_CMD_TIMEOUT:-45}"
OS_TIMEOUT="${HA_OS_TIMEOUT:-20}"
DB_LOGIN="${HA_DB_LOGIN:-/ as SYSDBA}"

DEFAULT_HOSTS="
pr-db-csa-a pr-db-csa-b
pr-db-com-a pr-db-com-b
pr-db-smc-a pr-db-smc-b
pr-db-plt-a pr-db-plt-b
pr-db-his-a pr-db-his-b
"

# -----------------------------------------------------------------------------
# 1. 参数
# -----------------------------------------------------------------------------
DO_MAIL=1
DO_OS=0
DO_DIAG=0
MAIL_ON_ALARM=0
KEEP_DAYS="${KEEP_DAYS:-30}"
HOSTS=""

while [ $# -gt 0 ]; do
    case "$1" in
        -m|--no-mail)      DO_MAIL=0 ;;
        --os)              DO_OS=1 ;;
        --diag)            DO_DIAG=1 ;;
        --mail-on-alarm)   MAIL_ON_ALARM=1 ;;
        -k|--keep)         shift; KEEP_DAYS="${1:-30}" ;;
        -h|--help)         usage; exit 0 ;;
        -*)                echo "未知选项：$1（-h 看用法）" >&2; exit 2 ;;
        *)                 HOSTS="$HOSTS $1" ;;
    esac
    shift
done
[ -z "$(echo $HOSTS)" ] && HOSTS="$DEFAULT_HOSTS"

mkdir -p "$LOCAL_DIR" "$LOG_DIR" "$FAIL_DIR" "$EMAIL_LOGPATH" 2>/dev/null \
    || { echo "错误：目录创建失败 $LOCAL_DIR / $EMAIL_LOGPATH" >&2; exit 2; }
: > "$ROWS_FILE"; : > "$OS_FILE"; : > "$ANOM_FILE"

# -----------------------------------------------------------------------------
# 2. 日志
# -----------------------------------------------------------------------------
log()  { _l="$(date '+%H:%M:%S') [$1] ${*:2}"; printf '%s\n' "$_l"; printf '%s\n' "$_l" >>"$RUN_LOG"; }
info() { log INFO "$@"; }
ok()   { log OK   "$@"; }
warn() { log WARN "$@"; }
err()  { log FAIL "$@"; }
hr()   { printf '%s\n' "------------------------------------------------------------" >>"$RUN_LOG"; }
esc()  { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# -----------------------------------------------------------------------------
# 3. SQL-5（角色自适应判定，单行竖线分隔，便于解析）
#    改口径请同步改 sql/ha_role_sync_check.sql 的 SQL-5，两边必须一致。
# -----------------------------------------------------------------------------
read -r -d '' SQL <<'EOSQL'
SELECT 'ROW|' || NVL(t.INSTANCE_NAME,'?') || '|' || NVL(t.HOST_NAME,'?')
       || '|' || NVL(t.DB_NAME,'?') || '|' || NVL(t.DATABASE_ROLE,'?')
       || '|' || NVL(t.DATABASE_CONDITION,'?') || '|' || NVL(t.OPEN_STATUS,'?')
       || '|' || t.LINK_TOTAL || '|' || t.LINK_UP || '|' || t.LINK_DOWN || '|' || t.LINK_OFF
       || '|' || t.MAX_REPLAY_LAG_MS || '|' ||
       CASE
         WHEN NVL(t.DATABASE_CONDITION,'-') <> 'NORMAL'
              THEN 'CRIT-库状态=' || t.DATABASE_CONDITION
         WHEN t.DATABASE_ROLE = 'PRIMARY' THEN
              CASE
                WHEN NVL(t.OPEN_STATUS,'-') <> 'READ WRITE' THEN 'WARN-主库非读写(' || t.OPEN_STATUS || ')'
                WHEN t.LINK_TOTAL = 0 THEN 'WARN-未配置备机链路(单机部署?)'
                WHEN t.LINK_DOWN > 0 THEN 'CRIT-备机链路断连(' || t.LINK_DOWN || ' 条)'
                WHEN t.LINK_UP = 0 AND t.LINK_OFF < t.LINK_TOTAL THEN 'CRIT-链路已配置但未进入同步态'
                WHEN t.LINK_UP = 0 THEN 'WARN-链路全部未启用(NOT RUNNING/DEFER)'
                WHEN t.MAX_REPLAY_LAG_MS >= 1800000 THEN 'CRIT-回放延迟超30分钟'
                WHEN t.MAX_REPLAY_LAG_MS >= 300000 THEN 'WARN-回放延迟超5分钟'
                WHEN t.LINK_CONNECTING > 0 THEN 'WARN-有链路处于CONNECTED过渡态'
                ELSE 'OK-主库且主备同步正常'
              END
         WHEN t.DATABASE_ROLE IN ('PHYSICAL_STANDBY','DMS_STANDBY','CASCADED_PHYSICAL_STANDBY') THEN
              CASE
                WHEN NVL(t.OPEN_STATUS,'-') <> 'READ ONLY' THEN 'WARN-备机非只读(' || t.OPEN_STATUS || ')'
                WHEN NVL(t.SWITCHOVER_STATUS,'-') = 'TO PRIMARY' THEN 'OK-备机正常(可切换)'
                ELSE 'OK-备机正常'
              END
         ELSE 'WARN-未知角色(' || t.DATABASE_ROLE || ')'
       END AS SUMMARY_LINE
  FROM (
        SELECT MAX(I.INSTANCE_NAME) AS INSTANCE_NAME, MAX(I.HOST_NAME) AS HOST_NAME,
               MAX(D.NAME) AS DB_NAME, MAX(D.DATABASE_ROLE) AS DATABASE_ROLE,
               MAX(D.DATABASE_CONDITION) AS DATABASE_CONDITION,
               MAX(D.STATUS) AS DB_STATUS, MAX(D.OPEN_STATUS) AS OPEN_STATUS,
               MAX(D.PROTECTION_MODE) AS PROTECTION_MODE,
               MAX(D.SWITCHOVER_STATUS) AS SWITCHOVER_STATUS,
               MAX(D.FAILOVER_STATUS) AS FAILOVER_STATUS,
               MAX(NVL(D.NEED_REPAIR_REASON,'-')) AS NEED_REPAIR_REASON,
               MAX(NVL(D.READONLY_REASON,'-')) AS READONLY_REASON,
               (SELECT COUNT(*) FROM DV_HA_SYNC_INFO) AS LINK_TOTAL,
               (SELECT COUNT(*) FROM DV_HA_SYNC_INFO WHERE STATUS IN ('SHIFTING','CONNECTED')) AS LINK_UP,
               (SELECT COUNT(*) FROM DV_HA_SYNC_INFO WHERE STATUS = 'CONNECTED') AS LINK_CONNECTING,
               (SELECT COUNT(*) FROM DV_HA_SYNC_INFO WHERE STATUS = 'DISCONNECTED') AS LINK_DOWN,
               (SELECT COUNT(*) FROM DV_HA_SYNC_INFO WHERE STATUS = 'NOT RUNNING') AS LINK_OFF,
               (SELECT NVL(MAX(REPLAY_LAG),0) FROM DV_HA_SYNC_INFO WHERE STATUS IN ('SHIFTING','CONNECTED')) AS MAX_REPLAY_LAG_MS,
               (SELECT NVL(MAX(CASE WHEN FLUSH_LAG >= 0 THEN FLUSH_LAG END),0) FROM DV_HA_SYNC_INFO WHERE STATUS IN ('SHIFTING','CONNECTED')) AS MAX_FLUSH_LAG_MS
          FROM DV_DATABASE D, DV_INSTANCE I
       ) t
EOSQL

# -----------------------------------------------------------------------------
# 4. 远端执行体（本地生成一次，之后每台经 ssh stdin 送过去执行）
# -----------------------------------------------------------------------------
build_payload() {
    {
        cat <<'PH'
#!/bin/bash
# 由 check_GaussDB_ha_all_nodes.sh 生成，经 ssh stdin 送到 DB 节点由远端 bash 执行。
# 做三件事：补 PATH → 采 OS 侧信息（实例目录/进程数）→ 定位 zsql 并执行 SQL。
# OS 信息在 exec zsql 之前输出，因此 zsql 失败时也能拿到（失败节点同样有 OS 数据）。
for p in /opt/gaussdb/app/zengine/bin /opt/gaussdb/app/bin /home/omm/zengine/bin /opt/gaussdb/bin; do
    [ -d "$p" ] && PATH="$p:$PATH"
done
export PATH
echo "OSINFO|$(ls -d /opt/gaussdb/data/*/ 2>/dev/null | paste -sd, -)|$(ps -ef 2>/dev/null | grep '[z]engine' | wc -l)"
ZSQL="$(command -v zsql 2>/dev/null || true)"
if [ -z "$ZSQL" ]; then
    echo "NODIAG|zsql_not_found|PATH=$PATH"
    exit 0
fi
read -r -d '' SQL <<'EOSQL'
PH
        printf '%s\n' "$SQL"
        printf 'EOSQL\n'
        printf 'exec "$ZSQL" %s -c "$SQL"\n' "'${DB_LOGIN}'"
    } >"$PAYLOAD_FILE"
    chmod 600 "$PAYLOAD_FILE" 2>/dev/null || true
}
build_payload

# -----------------------------------------------------------------------------
# 5. 远端调用封装
#    ssh_exec  : host / 脚本体 / 超时 / ssh 参数  → 合并输出（stdout+stderr）
#    collect   : 带一次自愈重试（主机指纹变化、known_hosts 不可写）
# -----------------------------------------------------------------------------
ssh_exec() {
    local h="$1" body="$2" tmo="${3:-$CMD_TIMEOUT}" opts="${4:-$SSH_OPTS}" out="" rc=0
    if [ -n "$TIMEOUT_BIN" ]; then
        out="$(printf '%s\n' "$body" | "$TIMEOUT_BIN" "$tmo" "$SSH_BIN" $opts "${SSH_USER}@${h}" 'bash -s' 2>&1)"; rc=$?
    else
        out="$(printf '%s\n' "$body" | "$SSH_BIN" $opts "${SSH_USER}@${h}" 'bash -s' 2>&1)"; rc=$?
    fi
    printf '%s' "$out"
    return "$rc"
}

collect() {
    local h="$1" body="$2" tmo="$3" out="" rc=0
    out="$(ssh_exec "$h" "$body" "$tmo")"; rc=$?
    printf '%s\n' "$out" | grep -q '^ROW|' && { printf '%s' "$out"; return 0; }
    case "$out" in
        *"REMOTE HOST IDENTIFICATION HAS CHANGED"*|*"Host key verification failed"*|*"known_hosts"*"denied"*)
            warn " ${h} → 首次连接被主机指纹/known_hosts 拦住，放宽校验重试一次"
            out="$(ssh_exec "$h" "$body" "$tmo" "$SSH_OPTS_RELAX")"
            ;;
    esac
    [ "$rc" = "124" ] && out="${out}
TIMEOUT|${tmo}s 内未返回（ssh 或远端 zsql 卡住）"
    printf '%s' "$out"
    return "$rc"
}

# -----------------------------------------------------------------------------
# 5.1 跳转自检（--diag）：把「本机 → omm@节点」这一跳的原始输出原样打出来
# -----------------------------------------------------------------------------
if [ "$DO_DIAG" = "1" ]; then
    hr
    info "=============== 跳转自检（--diag）==============="
    info " 本机     : $(whoami)@$(hostname)"
    info " ssh      : ${SSH_BIN:-（未找到）}"
    info " timeout  : ${TIMEOUT_BIN:-（未找到，将不设上限）}"
    info " ssh 版本 : ${SSH_VER:-未知}"
    info " 指纹校验 : StrictHostKeyChecking=${SSH_SHK}$([ "$SSH_SHK" = "no" ] && echo "（本机 ssh 不支持 accept-new，已自动降级）")"
    info " 远端用户 : ${SSH_USER}"
    info " 跳转链路 : $(whoami)@$(hostname) --ssh--> ${SSH_USER}@<node>"
    info " 执行体   : ${PAYLOAD_FILE}（$(wc -l <"$PAYLOAD_FILE" | tr -d ' ') 行）"
    for h in $HOSTS; do
        printf '\n===== %s =====\n' "$h"
        printf '%s\n' '--- ① 远端身份与 zsql ---'
        ssh_exec "$h" 'echo "REMOTE_USER=$(whoami)@$(hostname)"; echo "REMOTE_PATH=$PATH"; Z=$(command -v zsql 2>/dev/null || true); echo "ZSQL=${Z:-NOT_FOUND}"' "$OS_TIMEOUT" | sed 's/^/    /'
        printf '\n'
        printf '%s\n' '--- ② 执行体原始输出（前 20 行）---'
        ssh_exec "$h" "$(cat "$PAYLOAD_FILE")" "$CMD_TIMEOUT" | sed -n '1,20p' | sed 's/^/    /'
        printf '\n'
    done
    printf '\n自检结束。若 ① 就失败，问题在 ssh 这一跳；若 ① 正常而 ② 报错，问题在 zsql。\n'
    exit 0
fi

# -----------------------------------------------------------------------------
# 6. 采集
# -----------------------------------------------------------------------------
n_ok=0; n_warn=0; n_crit=0; n_unreach=0
UNREACH_HOSTS=""
HOST_TOTAL=$(echo $HOSTS | wc -w)
PAYLOAD_BODY="$(cat "$PAYLOAD_FILE")"

hr
info "=============== A7 ZAIN CRM 主备体检开始 ==============="
info " 节点数   : $(echo $HOSTS | wc -w)"
info " 任务目录 : ${LOCAL_DIR}"
info " 跳转链路 : $(whoami)@$(hostname) --ssh--> ${SSH_USER}@<node>"
info " ssh      : ${SSH_BIN:-未找到}（timeout：${TIMEOUT_BIN:-无，将不设上限}）"
info " ssh 版本 : ${SSH_VER:-未知}"
info " 指纹校验 : StrictHostKeyChecking=${SSH_SHK}$([ "$SSH_SHK" = "no" ] && echo "（本机 ssh 不支持 accept-new，已自动降级）")"
info " 发信     : $([ "$DO_MAIL" = "1" ] && echo "是（${RECP_CNT} 人）" || echo "否（-m）")"

if [ -z "$SSH_BIN" ]; then
    err "本机找不到 ssh，无法采集。"
    exit 2
fi

### 6.0 先对第一台做一次连通性自检，失败原因立刻可见（不必等 10 台全跑完）
PREFLIGHT_HTML=""
PRE_HOST="$(echo $HOSTS | awk '{print $1}')"
PRE_RAW="$(ssh_exec "$PRE_HOST" 'echo "REMOTE_USER=$(whoami)@$(hostname)"; echo "REMOTE_PATH=$PATH"; Z=$(command -v zsql 2>/dev/null || true); echo "ZSQL=${Z:-NOT_FOUND}"' "$OS_TIMEOUT")"
pre_user="$(printf '%s\n' "$PRE_RAW" | sed -n 's/^REMOTE_USER=//p' | head -1)"
pre_zsql="$(printf '%s\n' "$PRE_RAW" | sed -n 's/^ZSQL=//p' | head -1)"
pre_path="$(printf '%s\n' "$PRE_RAW" | sed -n 's/^REMOTE_PATH=//p' | head -1)"
case "$pre_zsql" in NOT_FOUND|"") pre_zsql="" ;; esac
if [ -n "$pre_zsql" ]; then
    info " 自检     : ${PRE_HOST} 连通正常（远端 ${pre_user}，zsql=${pre_zsql}）"
    PREFLIGHT_HTML="<li>跳转自检通过：<code>$(whoami)@$(hostname)</code> → <code>${SSH_USER}@${PRE_HOST}</code>，远端 <code>${pre_user}</code>，<code>zsql=${pre_zsql}</code></li>"
elif [ -n "$pre_user" ]; then
    ### ssh 这一跳是通的，但远端 PATH 里没有 zsql
    err " 自检     : ${PRE_HOST} ssh 已通（远端 ${pre_user}），但远端找不到 zsql"
    printf '%s\n' "$PRE_RAW" | sed 's/^/    /'
    printf '%s\n' "$PRE_RAW" >"${FAIL_DIR}/_preflight.log"
    PREFLIGHT_HTML="<li><b>ssh 已通，但远端找不到 zsql</b>：<code>${SSH_USER}@${PRE_HOST}</code> 上 <code>command -v zsql</code> 无结果，远端 PATH=<code>$(printf '%s' "$pre_path" | esc)</code>。脚本已自动尝试 /opt/gaussdb/app/zengine/bin 等常见路径仍失败 → 请确认该节点 zengine 是否安装；若安装在别处，改脚本 <code>build_payload()</code> 里的路径候选列表。</li>"
else
    err " 自检     : ${PRE_HOST} 跳转失败 —— 下面是原始输出，问题在 ssh 这一跳，不是数据库"
    printf '%s\n' "$PRE_RAW" | sed 's/^/    /'
    printf '%s\n' "$PRE_RAW" >"${FAIL_DIR}/_preflight.log"
    PREFLIGHT_HTML="<li><b>跳转自检失败</b>：<code>$(whoami)@$(hostname)</code> → <code>${SSH_USER}@${PRE_HOST}</code> 连远端命令都没跑起来。原始输出：<code>$(printf '%s\n' "$PRE_RAW" | head -2 | tr '\n' ' ' | esc)</code>。此时全部节点都会报「连不上」，请先修 ssh 免密 / 主机指纹 / 网络连通。</li>"
fi

for h in $HOSTS; do
    out="$(collect "$h" "$PAYLOAD_BODY" "$CMD_TIMEOUT")"
    line=$(printf '%s\n' "$out" | grep -m1 '^ROW|')

    ### OS 侧信息随主采集同一次 ssh 回来（payload 在 exec zsql 之前打印），
    ### 因此成功、失败节点都有，不需要再单独 ssh 一次。
    oline=$(printf '%s\n' "$out" | grep -m1 '^OSINFO|')
    if [ -n "$oline" ]; then
        odirs="$(printf '%s' "$oline" | cut -d'|' -f2 | tr '|' '/')"
        oproc="$(printf '%s' "$oline" | cut -d'|' -f3 | tr -d ' ')"
        printf '%s|%s|%s\n' "$h" "${odirs:-（无 /opt/gaussdb/data/* 目录）}" "${oproc:-?}" >>"$OS_FILE"
    else
        printf '%s|%s|%s\n' "$h" "（ssh 层未返回，取不到）" "?" >>"$OS_FILE"
    fi

    if [ -n "$line" ]; then
        printf '%s|%s\n' "$h" "${line#ROW|}" >>"$ROWS_FILE"
        case "$line" in
            *"|CRIT-"*) n_crit=$((n_crit+1));  lvl="CRIT" ;;
            *"|WARN-"*) n_warn=$((n_warn+1));  lvl="WARN" ;;
            *)          n_ok=$((n_ok+1));      lvl="OK"   ;;
        esac
        info " ${h} → ${lvl}"
        continue
    fi

    ### 失败：分类 + 留原始输出（OSINFO 行不进失败日志，避免干扰阅读）
    n_unreach=$((n_unreach+1))
    UNREACH_HOSTS="$UNREACH_HOSTS $h"
    printf '%s\n' "$out" | grep -v '^OSINFO|' >"${FAIL_DIR}/${h}.log"
    printf '%s\n' "$out" >>"$RUN_LOG"

    gs=$(printf '%s\n' "$out" | grep -o 'GS-[0-9]\{5\}' | head -1)
    diag=$(printf '%s\n' "$out" | grep -m1 '^NODIAG|')
    if [ -n "$diag" ]; then
        rsn="远端找不到 zsql（$(printf '%s' "${diag#NODIAG|}" | tr '|' ' ')）"
    else
        reason=$(printf '%s\n' "$out" | grep -v '^Authorized users' | grep -v '^$' | tail -1 \
                 | tr -d '\r' | tr '|' '/' | cut -c1-140)
        case "$reason" in
            *"$gs"*) rsn="$reason" ;;                      # 错误行本身已带 GS 码，不重复
            *)       rsn="${gs:-NO-GS-CODE} $reason" ;;
        esac
    fi
    printf '%s|?|?|?|UNREACHABLE|?|?|0|0|0|0|0|连不上: %s\n' "$h" "$rsn" >>"$ROWS_FILE"
    err " ${h} → 连不上（${gs:-无 GS 码}），原始输出见 fail/${h}.log"
done

# -----------------------------------------------------------------------------
# 7. OS 侧信息已在第 6 节随主采集同一次 ssh 返回（payload 的 OSINFO 行），
#    全部节点都有，无需二次 ssh。--os 仅为兼容旧调用保留，不再产生额外动作。
# -----------------------------------------------------------------------------
if [ "$DO_OS" = "1" ]; then
    info "--- OS 探测已并入主采集（${HOST_CNT} 台均有），--os 无需再指定 ---"
fi

# -----------------------------------------------------------------------------
# 8. 汇总 + 拓扑异常识别
# -----------------------------------------------------------------------------
declare -A ROLE_OF
while IFS='|' read -r h inst hostname db role cond open total up down off lag verdict; do
    ROLE_OF["$h"]="$role"
done <"$ROWS_FILE"

add_anom() { printf '%s\t%s\n' "$1" "$2" >>"$ANOM_FILE"; }   # 级别 / 文字

# 8.1 主库跑在 -b（与其他库拓扑相反），顺带指出 -a 侧状态
for h in $HOSTS; do
    case "$h" in
        *-b)
            if [ "${ROLE_OF[$h]:-}" = "PRIMARY" ]; then
                base="${h#pr-db-}"; base="${base%-b}"
                peer="pr-db-${base}-a"
                case "${ROLE_OF[$peer]:-}" in
                    UNREACHABLE) peer_note="，且 <code>${peer}</code> 实例不可达 → 该库只剩一份实例，无 HA 保护" ;;
                    "")          peer_note="" ;;
                    *)           peer_note="，<code>${peer}</code> 当前为 ${ROLE_OF[$peer]}" ;;
                esac
                add_anom "CRIT" "【${base}】主库跑在 <code>${h}</code>（-b 节点），与该库常规拓扑（主在 -a）相反${peer_note}。若不是有意 switchover，说明曾发生主备切换且未切回；按主机名连 -a 做巡检会直接失败。"
            fi
            ;;
    esac
done

# 8.2 连不上的节点（按失败原因归并：10 台同一个错误只出一条，避免刷屏）
if [ "$n_unreach" -gt 0 ]; then
    declare -a UNR_KEYS=()
    declare -A UNR_MAP=() UNR_CNT=()
    for h in $UNREACH_HOSTS; do
        rsn=$(grep -m1 "^${h}|" "$ROWS_FILE" | awk -F'|' '{print $13}' | sed 's/^连不上: //')
        key="$(printf '%s' "$rsn" | cut -c1-120)"
        if [ -z "${UNR_MAP[$key]+x}" ]; then
            UNR_KEYS+=("$key"); UNR_MAP["$key"]=""; UNR_CNT["$key"]=0
        fi
        UNR_MAP["$key"]="${UNR_MAP[$key]}${UNR_MAP[$key]:+, }<code>${h}</code>"
        UNR_CNT["$key"]=$(( ${UNR_CNT[$key]} + 1 ))
    done
    for key in "${UNR_KEYS[@]}"; do
        add_anom "CRIT" "【节点不可达】${UNR_MAP[$key]}（共 ${UNR_CNT[$key]} 台）采集失败：<code>$(printf '%s' "$key" | esc)</code>。原始输出已存档并展示在「采集失败原始输出」一节，请按那段文字判断是 ssh 跳转问题、zsql 路径问题，还是实例确实没起。这些节点的角色与链路状态为未知，不能当正常。"
    done
fi

# 8.3 主库链路断连 / 未进入同步态
while IFS='|' read -r h inst hostname db role cond open total up down off lag verdict; do
    [ "$role" = "PRIMARY" ] || continue
    case "$verdict" in
        *"断连"*|*"未进入同步态"*)
            add_anom "CRIT" "【${h}】主库有链路不通（UP=${up}/${total}，DOWN=${down}，NOT RUNNING=${off}）：写出的 redo 没有备机接收，此刻宕机无可切换，处于零保护单点状态。"
            ;;
    esac
done <"$ROWS_FILE"

# 8.4 一套库两个节点都连不上（整库失联）
#     全部节点都连不上时由 8.2 统一说明，不再逐库刷 5 条
for h in $HOSTS; do
    [ "$n_unreach" -ge "$HOST_TOTAL" ] && break
    case "$h" in *-a) base="${h%-a}" ;; *) continue ;; esac
    if [ "${ROLE_OF[${base}-a]:-}" = "UNREACHABLE" ] && [ "${ROLE_OF[${base}-b]:-}" = "UNREACHABLE" ]; then
        add_anom "CRIT" "【${base#pr-db-}】<code>${base}-a</code> 与 <code>${base}-b</code> 均不可达 → 整库失联，需立即介入。"
    fi
done

ANOM_N=$(wc -l <"$ANOM_FILE" | tr -d ' ')

# -----------------------------------------------------------------------------
# 9. 生成 HTML
# -----------------------------------------------------------------------------
info "--- 生成 HTML 报告 ---"
NOW="$(date '+%Y-%m-%d %H:%M:%S %Z')"
HOST_CNT="$HOST_TOTAL"

# v2.3：「拓扑异常」「采集失败原始输出」两节移至报告末尾，横幅统一指向文末
if [ "$n_crit" -gt 0 ] && [ "$n_unreach" -gt 0 ]; then
    BANNER_CLS="b-crit"
    BANNER="存在 ${n_crit} 项 CRIT，另有 ${n_unreach} 个节点连不上（角色与链路未知，不等于正常）；待处理项与失败原始输出见<b>文末</b>。"
elif [ "$n_crit" -gt 0 ]; then
    BANNER_CLS="b-crit"
    BANNER="存在 ${n_crit} 项 CRIT，需处理；逐节点明细见下表，<b>待处理项清单见文末</b>。"
elif [ "$n_unreach" -gt 0 ]; then
    BANNER_CLS="b-warn"
    BANNER="无 CRIT，但有 ${n_unreach} 个节点连不上，其角色与链路状态为未知——未知不等于正常。失败原因见<b>文末</b>「采集失败原始输出」。"
elif [ "$n_warn" -gt 0 ]; then
    BANNER_CLS="b-warn"
    BANNER="无 CRIT，有 ${n_warn} 项 WARN，建议关注。"
else
    BANNER_CLS="b-ok"
    BANNER="全部 ${HOST_CNT} 个节点主备结构正常，主库链路全通。"
fi

# 9.1 主表行
ROWS_HTML="${LOCAL_DIR}/rows.html"; : > "$ROWS_HTML"
while IFS='|' read -r h inst hostname db role cond open total up down off lag verdict; do
    case "$role" in
        PHYSICAL_STANDBY|DMS_STANDBY|CASCADED_PHYSICAL_STANDBY)
            link_cell="<span style=\"color:#9aa5b1\">${total}/${up}/${down}/${off} <span style=\"font-size:11px\">（备→级联备，不判）</span></span>"
            pc="p-ok" ;;
        UNREACHABLE)
            link_cell="<span style=\"color:#9aa5b1\">—</span>"
            pc="p-un" ;;
        *)
            link_cell="${total}/${up}/${down}/${off}"
            case "$verdict" in
                *CRIT*) pc="p-crit" ;;
                *WARN*) pc="p-warn" ;;
                *)      pc="p-ok"   ;;
            esac
            ;;
    esac
    if [ "$lag" = "0" ] || [ "$lag" = "?" ]; then lag_cell="$lag"; else lag_cell="${lag} ms"; fi
    # 读写状态着色：READ WRITE 绿（可写，主库应有形态）/ READ ONLY 红（只读，不可写）
    case "$open" in
        "READ WRITE") open_cell="<span class=\"rw-ok\">READ WRITE</span>" ;;
        "READ ONLY")  open_cell="<span class=\"rw-ro\">READ ONLY</span>" ;;
        *)            open_cell="$open" ;;
    esac
    # 判定列可能很长（GS-00332 原文），表格里截断，完整原文在「拓扑异常」章节
    vd_cell="$verdict"
    [ "${#vd_cell}" -gt 96 ] && vd_cell="$(printf '%s' "$vd_cell" | cut -c1-96)…"
    {
      printf '<tr>'
      printf '<td class="mono"><b>%s</b></td>' "$h"
      printf '<td class="mono">%s</td>' "$inst"
      printf '<td>%s</td>' "$role"
      printf '<td>%s</td>' "$cond"
      printf '<td class="mono">%s</td>' "$open_cell"
      printf '<td class="mono">%s</td>' "$link_cell"
      printf '<td class="mono">%s</td>' "$lag_cell"
      printf '<td class="vd"><span class="pill %s">%s</span></td>' "$pc" "$vd_cell"
      printf '</tr>\n'
    } >>"$ROWS_HTML"
done <"$ROWS_FILE"

# 9.2 异常块
ANOM_HTML=""
if [ "$ANOM_N" -gt 0 ]; then
    ANOM_HTML="<section><h2>拓扑异常 / 需要处理（${ANOM_N} 项）</h2><ul class=\"anom\">"
    while IFS="$(printf '\t')" read -r lvl txt; do
        ANOM_HTML="${ANOM_HTML}<li><span class=\"pill p-crit\">${lvl}</span> ${txt}</li>"
    done <"$ANOM_FILE"
    ANOM_HTML="${ANOM_HTML}</ul></section>"
fi

# 9.3 采集失败原始输出（v2.1 新增：不再只给一句"连不上"）
FAIL_HTML=""
if [ "$n_unreach" -gt 0 ]; then
    FAIL_HTML="<section><h2>采集失败原始输出（为什么连不上）</h2>"
    for h in $UNREACH_HOSTS; do
        f="${FAIL_DIR}/${h}.log"
        raw="$(sed -n '1,12p' "$f" 2>/dev/null | esc)"
        [ -n "$raw" ] || raw="（无输出）"
        FAIL_HTML="${FAIL_HTML}<div class=\"failbox\"><div class=\"fh\">${h}</div><pre>${raw}</pre></div>"
    done
    FAIL_HTML="${FAIL_HTML}<p class=\"note\">
读法：<code>Permission denied</code> / <code>Host key verification failed</code> → ssh 这一跳不通（免密或主机指纹问题），与数据库无关；
<code>NODIAG|zsql_not_found</code> → ssh 通了但远端 PATH 里没有 zsql；
<code>GS-xxxxx</code> → ssh 通了、zsql 也执行了，是实例侧报错（如 GS-00332 表示本地实例没在监听 uds）。
完整原始输出已随附件打包在 <code>fail/</code> 目录。</p></section>"
fi

# 9.4 OS 块（全部节点，随主采集返回；附实例状态判定，一眼看出谁没在跑）
OS_HTML=""
if [ -s "$OS_FILE" ]; then
    OS_HTML="<section><h2>OS 侧探测（实例目录 / zengine 进程）</h2><div class=\"scroll\"><table><thead><tr><th>HOST</th><th>实例目录（/opt/gaussdb/data/ 下）</th><th>zengine 进程数</th><th>实例状态</th></tr></thead><tbody>"
    while IFS='|' read -r h dirs proc; do
        case "$proc" in
            0)      st_pill="<span class=\"pill p-crit\">无实例运行</span>" ;;
            "?"|"") st_pill="<span class=\"pill p-un\">未知</span>" ;;
            *)      st_pill="<span class=\"pill p-ok\">运行中</span>" ;;
        esac
        ### 目录只显示 basename、逗号分隔（完整路径太长会把表格撑爆，邮件里折行错乱）
        dcell=""; dcnt=0
        case "$dirs" in
            *"取不到"*|*"无 /opt"*)
                dcell="<span class=\"pill p-crit\">目录取不到</span>" ;;
            *)
                IFS=',' read -ra _darr <<<"$dirs"
                for _d in "${_darr[@]}"; do
                    [ -n "$_d" ] || continue
                    _b="${_d%/}"; _b="${_b##*/}"
                    dcell="${dcell}${_b}、"; dcnt=$((dcnt+1))
                done
                dcell="${dcell%、}"
                [ -n "$dcell" ] || dcell="<span class=\"pill p-crit\">目录为空</span>"
                ;;
        esac
        OS_HTML="${OS_HTML}<tr><td class=\"mono\"><b>${h}</b></td><td class=\"mono dd\">${dcell}</td><td class=\"mono\">${proc}</td><td>${st_pill}</td></tr>"
    done <"$OS_FILE"
    OS_HTML="${OS_HTML}</tbody></table></div><p class=\"note\">进程数为 0 = 该节点没有数据库实例在跑（实例已停 / 切换后未拉起）；目录列标红 = 实例目录不存在（需按 build 重建备机）。本表覆盖全部 ${HOST_CNT} 个节点，数据随主采集同一次 ssh 返回，连不上的节点也会带上。</p></section>"
fi

cat >"$HTML_FILE" <<HTML
<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>A7 ZAIN CRM GaussDB 主备体检 ${NOW}</title>
<style>
 body{margin:0;padding:24px;background:#f5f6f8;font-family:"Segoe UI","Microsoft YaHei",Arial,sans-serif;color:#1f2933;}
 .wrap{max-width:1180px;margin:0 auto;}
 h1{font-size:20px;margin:0 0 4px;}
 .sub{color:#6b7785;font-size:12px;margin-bottom:18px;line-height:1.9;}
 .cards{display:flex;gap:12px;margin-bottom:18px;flex-wrap:wrap;}
 .card{flex:1;min-width:110px;background:#fff;border-radius:8px;padding:12px 14px;box-shadow:0 1px 3px rgba(0,0,0,.08);}
 .card .n{font-size:24px;font-weight:700;line-height:1.15;}
 .card .t{font-size:12px;color:#6b7785;margin-top:2px;}
 .banner{border-radius:8px;padding:12px 14px;margin-bottom:18px;font-size:14px;font-weight:600;}
 .b-ok{background:#eafaf1;color:#1e8449;border-left:4px solid #1e8449;}
 .b-warn{background:#fef5e7;color:#b9770e;border-left:4px solid #e67e22;}
 .b-crit{background:#fdecea;color:#c0392b;border-left:4px solid #c0392b;}
 section{background:#fff;border-radius:8px;padding:16px 18px;margin-bottom:18px;box-shadow:0 1px 3px rgba(0,0,0,.08);}
 h2{font-size:15px;margin:0 0 12px;padding-bottom:8px;border-bottom:1px solid #eceff1;}
 .scroll{overflow-x:auto;}
 table{border-collapse:collapse;width:100%;font-size:12.5px;}
 th{background:#f0f3f6;text-align:left;padding:8px 10px;font-weight:600;white-space:nowrap;border-bottom:2px solid #dde3e9;}
 td{padding:7px 10px;border-bottom:1px solid #f0f2f4;white-space:nowrap;vertical-align:top;}
 td.vd{white-space:normal;word-break:break-word;min-width:300px;max-width:430px;}
 td.dd{white-space:normal;line-height:1.6;min-width:150px;}
 tr:last-child td{border-bottom:none;}
 .mono{font-family:Consolas,"Courier New",monospace;}
 .pill{display:inline-block;padding:2px 8px;border-radius:10px;font-size:11.5px;font-weight:600;}
 .p-ok{background:#eafaf1;color:#1e8449;}
 .p-warn{background:#fef5e7;color:#b9770e;}
 .p-crit{background:#fdecea;color:#c0392b;}
 .p-un{background:#f4ecf7;color:#6c3483;}
 .rw-ok{display:inline-block;padding:2px 8px;border-radius:10px;background:#eafaf1;color:#1e8449;font-weight:600;font-size:11.5px;letter-spacing:.2px;}
 .rw-ro{display:inline-block;padding:2px 8px;border-radius:10px;background:#fdecea;color:#c0392b;font-weight:600;font-size:11.5px;letter-spacing:.2px;}
 ul.anom{margin:0;padding-left:18px;}
 ul.anom li{margin:8px 0;font-size:13px;line-height:1.75;}
 .note{font-size:12px;color:#6b7785;line-height:1.8;margin:10px 0 0;}
 .failbox{margin:0 0 12px;border:1px solid #eceff1;border-radius:6px;overflow:hidden;}
 .failbox .fh{background:#f0f3f6;padding:6px 10px;font-family:Consolas,monospace;font-size:12px;font-weight:600;}
 .failbox pre{margin:0;padding:10px;background:#fbfcfd;font-family:Consolas,monospace;font-size:12px;line-height:1.7;white-space:pre-wrap;word-break:break-all;color:#33404d;}
 code{background:#f0f3f6;padding:1px 5px;border-radius:3px;font-family:Consolas,monospace;font-size:12px;}
 .foot{text-align:center;color:#9aa5b1;font-size:11px;margin:24px 0 8px;}
</style></head><body><div class="wrap">

<h1>A7 ZAIN CRM GaussDB 主备角色 / 同步状态体检</h1>
<div class="sub">采集时间：${NOW} &nbsp;|&nbsp; 节点数：${HOST_CNT} &nbsp;|&nbsp; 任务号：${TASKNAME}<br>
执行机：$(whoami)@$(hostname) &nbsp;|&nbsp; 采集链路：<code>$(whoami)@$(hostname)</code> --ssh--> <code>${SSH_USER}@&lt;node&gt;</code><br>
ssh：${SSH_VER:-未知} &nbsp;|&nbsp; 指纹校验：<code>StrictHostKeyChecking=${SSH_SHK}</code></div>

<div class="cards">
  <div class="card"><div class="n" style="color:#1e8449">${n_ok}</div><div class="t">OK</div></div>
  <div class="card"><div class="n" style="color:#b9770e">${n_warn}</div><div class="t">WARN</div></div>
  <div class="card"><div class="n" style="color:#c0392b">${n_crit}</div><div class="t">CRIT</div></div>
  <div class="card"><div class="n" style="color:#6c3483">${n_unreach}</div><div class="t">连不上</div></div>
</div>

<div class="banner ${BANNER_CLS}">${BANNER}</div>

<section><h2>逐节点明细</h2><div class="scroll"><table>
<thead><tr>
  <th>HOST</th><th>INSTANCE</th><th>角色</th><th>库状态</th><th>读写</th>
  <th>链路 T/U/D/O</th><th>回放延迟</th><th>判定</th>
</tr></thead><tbody>
$(cat "$ROWS_HTML")
</tbody></table></div>
<p class="note">
链路列 <code>T/U/D/O</code> = 总数 / 同步中 / 断连 / 未启用。主库应满足 <code>U=T</code>；
<code>D&gt;0</code> 即断连，<code>O&gt;0</code> 为 <code>ARCHIVE_DEST_STATE_n=DEFER</code> 未启用。
回放延迟取主库侧 <code>DV_HA_SYNC_INFO.REPLAY_LAG</code>（毫秒），0 表示无延迟。<br>
读写列：<span class="rw-ok">READ WRITE</span> 可写（主库应有形态）；
<span class="rw-ro">READ ONLY</span> 只读、不可写。注意<b>备机的正常形态就是 READ ONLY</b>，
标红只表示"当前不可写"，是否正常请以判定列为准。
</p></section>

${OS_HTML}

<section><h2>判读口径（避免误报）</h2>
<ul class="anom">
<li><b>执行环境自检：</b>${PREFLIGHT_HTML}</li>
<li><b>备机侧 LINK 列不参与判读。</b>产品文档明确：<code>DV_HA_SYNC_INFO</code> 在主机上描述「主→备」链路，在备机上描述「备→级联备」。未配级联备时备机侧固定显示 <code>NOT RUNNING</code>，是正常形态，不是故障。</li>
<li><b>SHIFTING 是异步复制的正常稳态</b>，不要按「≠CONNECTED」判异常；<code>CONNECTED</code> 反而是已连上、尚未进入正常发送的过渡态。</li>
<li><b>备机跑「必须是主库」的 SQL 会全红。</b>本脚本用角色自适应口径：主库判链路，备机判接收状态。</li>
<li><b>GS-00332</b>（<code>Failed to establish uds connection ... errno:111</code>）不是数据库故障，是该节点本地实例没在监听 uds（实例已停 / 主备切换后旧实例未拉起 / 连接串指向的实例目录不存在）。此时该节点的角色与链路为<b>未知</b>，不能当正常。</li>
<li><b>老版本 ssh 会让整轮瞬间全灭。</b><code>StrictHostKeyChecking=accept-new</code> 要求 OpenSSH ≥ 7.6，老版本（85 上就是）直接报 <code>command-line line 0: unsupported option "accept-new"</code> 并退出 255，表现为 10 台在同一秒全「连不上（无 GS 码）」——这是客户端参数问题，不是数据库问题。脚本已自动探测并降级，本机实际使用 <code>${SSH_SHK}</code>。</li>
<li><b>主备位置可能反转。</b>GaussDB 100 主备是实例级整库复制，切换后主库会跑到另一台节点；巡检脚本若硬编码「a=主」，切换后会全盘误判。</li>
</ul></section>

${ANOM_HTML}

${FAIL_HTML}

<div class="foot">本报告由 check_GaussDB_ha_all_nodes.sh 自动生成 · ${NOW} · 数据源 DV_DATABASE / DV_INSTANCE / DV_HA_SYNC_INFO</div>
</div></body></html>
HTML

[ -s "$HTML_FILE" ] || { err "HTML 生成失败：$HTML_FILE"; exit 1; }
ok "报告：${HTML_FILE}（$(du -h "$HTML_FILE" | awk '{print $1}')）"

# -----------------------------------------------------------------------------
# 10. 打包（HTML + 原始采集 + 失败原始输出 + 运行日志，便于复核）
# -----------------------------------------------------------------------------
HAS_ATTACH=0
if command -v zip >/dev/null 2>&1; then
    ( cd "$LOCAL_DIR" && zip -r -q "$ZIP_FILE" . -x "$(basename "$ZIP_FILE")" -x '.remote_payload.sh' ) 2>/dev/null
    if [ -s "$ZIP_FILE" ]; then
        HAS_ATTACH=1
        chmod 644 "$ZIP_FILE" 2>/dev/null || true
        ok "附件：${ZIP_FILE}（$(du -h "$ZIP_FILE" | awk '{print $1}')）"
    else
        warn "打包失败，本次只发正文"
    fi
else
    warn "未安装 zip，本次只发正文"
fi

# -----------------------------------------------------------------------------
# 11. 发信
# -----------------------------------------------------------------------------
find_smtp() {
    for n in smtp_send_email.sh smtp_send_mail.sh; do
        for d in "$BIN_PATH" "$SELF_DIR"; do
            [ -n "$d" ] && [ -r "$d/$n" ] && { printf '%s' "$d/$n"; return 0; }
        done
    done
    return 1
}
SMTP_SH="$(find_smtp)" || SMTP_SH=""

SKIP_MAIL=0
if [ "$MAIL_ON_ALARM" = "1" ] && [ "$n_crit" = "0" ] && [ "$n_unreach" = "0" ]; then
    warn "全部节点正常：按 --mail-on-alarm 跳过发信（报告已落盘 ${LOCAL_DIR}）"
    DO_MAIL=0; SKIP_MAIL=1
fi

MAIL_RC=0
if [ "$DO_MAIL" = "1" ]; then
    if [ -z "$RECP_TO" ]; then
        err "收件人为空：请检查 ${CONFIG_ENV} 的 RECP_LIST，或 export RECP_TO=\"a@x.com;b@y.com\""
        MAIL_RC=3
    elif [ -z "$SMTP_SH" ]; then
        err "找不到发信脚本：${BIN_PATH}/smtp_send_email.sh（或 smtp_send_mail.sh）"
        MAIL_RC=3
    else
        export EMAIL_CONTENT="$HTML_FILE"
        export EMAIL_TITLE="A7 ZAIN CRM GaussDB 主备体检 $(date '+%Y-%m-%d') | OK ${n_ok} / WARN ${n_warn} / CRIT ${n_crit} / 连不上 ${n_unreach}"
        if [ "$HAS_ATTACH" = "1" ]; then
            export EMAIL_ATTACHMENT="$ZIP_FILE"
        else
            unset EMAIL_ATTACHMENT
        fi
        info "--- 发信：$(basename "$SMTP_SH") → ${RECP_CNT} 人 ---"
        SMTP_OUT="$( cd "$(dirname "$SMTP_SH")" || exit 90; bash "./$(basename "$SMTP_SH")" 2>&1 )"
        MAIL_RC=$?
        printf '\n===== SMTP %s (rc=%s) =====\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$MAIL_RC" "$SMTP_OUT" >>"$RUN_LOG"
        printf '%s\n' "$SMTP_OUT" | grep -aE '收件人|附件|投递成功|投递失败|全部 .* 被拒|结果:' | sed 's/^/    /' || true
        if [ "$MAIL_RC" -eq 0 ]; then
            ok "邮件发送成功（${RECP_CNT} 人）"
        else
            err "邮件发送失败，rc=${MAIL_RC}（完整输出见 ${RUN_LOG} 的 SMTP 段）"
        fi
        unset SMTP_OUT
    fi
fi

# -----------------------------------------------------------------------------
# 12. 清理历史任务目录（新命名 + 旧 HACheck_* 一并清）
# -----------------------------------------------------------------------------
case "$KEEP_DAYS" in ''|*[!0-9]*) KEEP_DAYS=30 ;; esac
OLD_DIRS="$(find "$EMAIL_BASE" -mindepth 1 -maxdepth 1 -type d \
              \( -name 'A7_Zain_CRM_GaussHACheck_*' -o -name 'HACheck_*' \) \
              -mtime +"$KEEP_DAYS" 2>/dev/null | sort)"
if [ -n "$OLD_DIRS" ]; then
    printf '%s\n' "$OLD_DIRS" | while IFS= read -r d; do
        case "$(basename "$d")" in
            A7_Zain_CRM_GaussHACheck_*|HACheck_*)
                [ "$(readlink -f "$d" 2>/dev/null)" = "$(readlink -f "$LOCAL_DIR" 2>/dev/null)" ] && continue
                rm -rf -- "$d" && info " 已清理过期目录：$d"
                ;;
        esac
    done
fi

# -----------------------------------------------------------------------------
# 13. 汇总
# -----------------------------------------------------------------------------
hr
info "=============== 任务结束 ==============="
info " 结果     : OK ${n_ok} / WARN ${n_warn} / CRIT ${n_crit} / 连不上 ${n_unreach}"
info " 拓扑异常 : ${ANOM_N} 项"
info " 任务目录 : ${LOCAL_DIR}"
info " 报告     : ${HTML_FILE}"
info " 发信     : $([ "$SKIP_MAIL" = "1" ] && echo "按 --mail-on-alarm 跳过" || { [ "$DO_MAIL" = "1" ] && echo "rc=${MAIL_RC}" || echo "已跳过(-m)"; })"

if [ "$MAIL_RC" -ne 0 ]; then
    exit 3
elif [ "$n_crit" -gt 0 ]; then
    exit 1
elif [ "$n_unreach" -gt 0 ]; then
    exit 2
fi
exit 0

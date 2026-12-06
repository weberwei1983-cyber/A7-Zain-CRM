#!/bin/bash
# =============================================================================
#  setup_ldap_cron.sh — 刷新 bservice 的 crontab，登记 LDAP 服务巡检任务
#
#  作用
#    把 check_ldap_status.sh 写入当前用户的 crontab，默认「每小时第 6 分、36 分」执行。
#    幂等：重复执行只会替换自己那一条，不会产生重复条目，也不动其他 cron 任务。
#    条目用标记块包裹，卸载或更新时精准定位，不会误删别人的任务。
#
#  用法
#    ./setup_ldap_cron.sh              # 安装/更新（默认 6,36 分，--mail-on-alarm -k 3）
#    ./setup_ldap_cron.sh -n           # 预览将写入的内容，不实际修改
#    ./setup_ldap_cron.sh --show       # 查看当前 LDAP 相关条目
#    ./setup_ldap_cron.sh --remove     # 卸载（只删自己那一条）
#    ./setup_ldap_cron.sh -h           # 帮助
#
#  可覆盖的环境变量
#    CRON_MINUTES   执行时刻，默认 "6,36"（每小时第 6、36 分）
#    CRON_ARGS      传给脚本的参数，默认 "--mail-on-alarm -k 3"
#    LDAP_SCRIPT    脚本绝对路径，默认 ${BIN_PATH}/check_ldap_status.sh
#    CRON_LOG       cron 层输出落点，默认 ${EMAIL_BASE}/log/cron_ldap.log；设 /dev/null 关闭
#
#  退出码 : 0 成功 | 1 前置检查未通过 | 2 crontab 写入或校验失败
# =============================================================================

# 自举：保证跑在真正的 bash 里
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# ---------------------------------------------------------------------------
# 0. 默认参数
# ---------------------------------------------------------------------------
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"
export EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"

LDAP_SCRIPT="${LDAP_SCRIPT:-${BIN_PATH}/check_ldap_status.sh}"
CRON_MINUTES="${CRON_MINUTES:-6,36}"
CRON_ARGS="${CRON_ARGS:---mail-on-alarm -k 3}"
CRON_LOG="${CRON_LOG:-${EMAIL_BASE}/log/cron_ldap.log}"

MARK_BEGIN="# >>> LDAP_STATUS_CHECK (managed by setup_ldap_cron.sh) >>>"
MARK_END="# <<< LDAP_STATUS_CHECK <<<"
SCRIPT_KEY="check_ldap_status.sh"

ACTION="install"       # install | remove | show
DRY_RUN=0

# ---------------------------------------------------------------------------
# 1. 输出与工具
# ---------------------------------------------------------------------------
if [ -t 1 ]; then
    C_R='\033[0m'; C_G='\033[32m'; C_Y='\033[33m'; C_E='\033[31m'; C_C='\033[36m'
else
    C_R=''; C_G=''; C_Y=''; C_E=''; C_C=''
fi
ok()   { printf "${C_G}[ OK ]${C_R}   %s\n" "$*"; }
fail() { printf "${C_E}[FAIL]${C_R}   %s\n" "$*"; }
warn() { printf "${C_Y}[WARN]${C_R}   %s\n" "$*"; }
info() { printf "${C_C}[INFO]${C_R}   %s\n" "$*"; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

usage() {
    awk 'NR>1 {
        if ($0 ~ /^# ={10,}/) next
        if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next }
        exit
    }' "$0"
    exit 0
}

# ---------------------------------------------------------------------------
# 2. 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY_RUN=1; shift ;;
        --show)       ACTION="show"; shift ;;
        --remove)     ACTION="remove"; shift ;;
        -m|--minutes)
            [ $# -ge 2 ] || { fail "$1 需要时间表达式（如 6,36 或 */30）"; exit 1; }
            CRON_MINUTES="$2"; shift 2 ;;
        -a|--args)
            [ $# -ge 2 ] || { fail "$1 需要传给脚本的参数"; exit 1; }
            CRON_ARGS="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) fail "未知参数：$1（-h 查看用法）"; exit 1 ;;
    esac
done

# ---------------------------------------------------------------------------
# 3. 前置检查
# ---------------------------------------------------------------------------
command -v crontab >/dev/null 2>&1 || { fail "本机没有 crontab 命令（未安装 cron 服务？）"; exit 1; }

CU="$(whoami 2>/dev/null || echo unknown)"

hr
info "操作用户   : ${CU}"
info "目标脚本   : ${LDAP_SCRIPT}"
info "执行时刻   : 每小时第 ${CRON_MINUTES} 分"
info "脚本参数   : ${CRON_ARGS}"
info "cron 日志  : ${CRON_LOG}"
hr

if [ "$ACTION" = "show" ]; then
    info "当前 crontab 中与 LDAP 巡检相关的条目："
    CUR="$(crontab -l 2>/dev/null || true)"
    if printf '%s\n' "$CUR" | grep -qF "$SCRIPT_KEY"; then
        printf '%s\n' "$CUR" | grep -nF "$SCRIPT_KEY" | sed 's/^/    /'
    else
        warn "未发现 ${SCRIPT_KEY} 相关条目"
    fi
    exit 0
fi

if [ "$ACTION" = "install" ]; then
    [ -f "$LDAP_SCRIPT" ] || { fail "脚本不存在：${LDAP_SCRIPT}"; exit 1; }
    [ -x "$LDAP_SCRIPT" ] || { fail "脚本不可执行（chmod 755 ${LDAP_SCRIPT}）：${LDAP_SCRIPT}"; exit 1; }
    ok "待调度脚本：${LDAP_SCRIPT}"

    case "$CRON_MINUTES" in
        ''|*[!0-9,\*/-]*) fail "时间表达式非法：${CRON_MINUTES}"; exit 1 ;;
    esac
fi

# 日志目录：CRON_LOG 不是 /dev/null 时确保目录存在
if [ "$CRON_LOG" != "/dev/null" ]; then
    LOG_DIRNAME="$(dirname "$CRON_LOG")"
    [ -d "$LOG_DIRNAME" ] || mkdir -p "$LOG_DIRNAME" 2>/dev/null \
        || { fail "日志目录无法创建：${LOG_DIRNAME}"; exit 2; }
fi

# ---------------------------------------------------------------------------
# 4. 生成新条目
# ---------------------------------------------------------------------------
CRON_LINE="${CRON_MINUTES} * * * * ${LDAP_SCRIPT} ${CRON_ARGS}"
if [ "$CRON_LOG" = "/dev/null" ]; then
    CRON_LINE="${CRON_LINE} >/dev/null 2>&1"
else
    CRON_LINE="${CRON_LINE} >> ${CRON_LOG} 2>&1"
fi

# ---------------------------------------------------------------------------
# 5. 读取并过滤现有 crontab
#    · 先去掉标记块（含首尾标记行本身）
#    · 再兜底去掉任何直接引用 check_ldap_status.sh 的行（防止历史手工条目重复）
# ---------------------------------------------------------------------------
CUR_CRON="$(crontab -l 2>/dev/null || true)"

BASE_CRON="$(printf '%s\n' "$CUR_CRON" | awk -v mb="$MARK_BEGIN" -v me="$MARK_END" -v key="$SCRIPT_KEY" '
    $0 == mb { inblk = 1; next }
    $0 == me { inblk = 0; next }
    inblk    { next }
    index($0, key) > 0 { next }
    { print }
')"

# 去掉尾部空行，避免反复安装后空行堆积
BASE_CRON="$(printf '%s\n' "$BASE_CRON" | awk 'NF{p=NR} {a[NR]=$0} END{for(i=1;i<=p;i++) print a[i]}')"

# 统计被清掉的老条目数
OLD_CNT="$(printf '%s\n' "$CUR_CRON" | grep -cF "$SCRIPT_KEY" || true)"
OLD_CNT="${OLD_CNT:-0}"

if [ "$ACTION" = "remove" ]; then
    if [ "$OLD_CNT" -eq 0 ]; then
        warn "crontab 中没有 ${SCRIPT_KEY} 条目，无需卸载"
        exit 0
    fi
    NEW_CRON="$BASE_CRON"
else
    if [ -n "$(printf '%s' "$BASE_CRON" | tr -d '[:space:]')" ]; then
        NEW_CRON="${BASE_CRON}
${MARK_BEGIN}
${CRON_LINE}
${MARK_END}"
    else
        NEW_CRON="${MARK_BEGIN}
${CRON_LINE}
${MARK_END}"
    fi
fi

# ---------------------------------------------------------------------------
# 6. 差异比对：内容未变就不写回（避免无意义地刷新 crontab）
# ---------------------------------------------------------------------------
CMP_OLD="$(printf '%s' "$CUR_CRON" | sed 's/[[:space:]]*$//' | awk 'NF' )"
CMP_NEW="$(printf '%s' "$NEW_CRON" | sed 's/[[:space:]]*$//' | awk 'NF')"

if [ "$ACTION" = "install" ] && [ "$CMP_OLD" = "$CMP_NEW" ]; then
    ok "crontab 已是目标状态，无需改动"
    hr
    printf '%s\n' "$NEW_CRON" | grep -A1 -F "$MARK_BEGIN" | sed 's/^/    /'
    hr
    exit 0
fi

# ---------------------------------------------------------------------------
# 7. 预览 / 写回
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "1" ]; then
    warn "DRY-RUN：以下内容将写入 crontab（当前未修改）"
    hr
    printf '%s\n' "$NEW_CRON" | sed 's/^/    /'
    hr
    exit 0
fi

# 写回前备份一份，出问题可手工恢复
BAK="/tmp/crontab_${CU}_$(date +%Y%m%d%H%M%S).bak"
printf '%s\n' "$CUR_CRON" > "$BAK" 2>/dev/null && info "已备份原 crontab：${BAK}"

if [ -n "$(printf '%s' "$NEW_CRON" | tr -d '[:space:]')" ]; then
    printf '%s\n' "$NEW_CRON" | crontab - 2>/dev/null
else
    printf '' | crontab - 2>/dev/null
fi
WRC=$?
[ "$WRC" -eq 0 ] || { fail "crontab 写入失败（rc=${WRC}），原内容已备份至 ${BAK}"; exit 2; }

# ---------------------------------------------------------------------------
# 8. 校验写回结果
# ---------------------------------------------------------------------------
chk="$(crontab -l 2>/dev/null || true)"
n="$(printf '%s\n' "$chk" | grep -cF "$SCRIPT_KEY" || true)"
n="${n:-0}"

if [ "$ACTION" = "remove" ]; then
    if [ "$n" -eq 0 ]; then
        ok "已卸载：crontab 中不再有 ${SCRIPT_KEY} 条目（清理 ${OLD_CNT} 条）"
        hr
        info "其他 cron 任务未受影响，可用 crontab -l 核对。"
        exit 0
    else
        fail "卸载后仍残留 ${n} 条，请手工检查：crontab -l"
        exit 2
    fi
else
    if [ "$n" -eq 1 ]; then
        ok "已写入，当前恰有 1 条 ${SCRIPT_KEY} 条目"
    else
        fail "写入后检测到 ${n} 条（预期 1 条），请手工检查：crontab -l"
        exit 2
    fi
fi

hr
info "最终 LDAP 巡检条目："
printf '%s\n' "$chk" | grep -A1 -F "$MARK_BEGIN" | sed 's/^/    /'
hr
info "下次触发时间参考（当前 $(date '+%H:%M:%S')）："
printf '%s\n' "$CRON_MINUTES" | tr ',' '\n' | while IFS= read -r mm; do
    [ -z "$mm" ] && continue
    case "$mm" in
        *[!0-9]*) continue ;;
    esac
    now_h="$(date +%H)"; now_m="$(date +%M)"
    now_h=$((10#$now_h)); now_m=$((10#$now_m)); mm=$((10#$mm))
    if [ "$mm" -gt "$now_m" ]; then
        h=$now_h
    else
        h=$(( (now_h + 1) % 24 ))
    fi
    printf "    %02d:%02d\n" "$h" "$mm"
done
hr
info "提示：cron 守护进程会自动重载 crontab，无需重启服务。"
info "      如需验证，可用 ./setup_ldap_cron.sh --show 查看当前条目。"
exit 0

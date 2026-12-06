#!/bin/bash
# =============================================================================
#  generateServerCheck.sh — 生产节点磁盘巡检日报（巡检 → HTML → 邮件）
#
#  执行环境 : 10.11.139.85（pr-k8s01），用户 bservice
#  依赖     : ${BIN_PATH}/checkDiskUsage.sh    （expect 密码登录批量采集 df）
#             ${BIN_PATH}/smtp_send_mail.sh    （纯 bash SMTP 发信）
#             ${BIN_PATH}/config.env           （共享配置：收件人、SMTP、巡检账号；收件人缺失则报错退出）
#             bash 4+ / awk / sed / date / expect / zip（缺失回退 tar.gz）
#
#  说明     : LDAP 服务检测已拆分为独立脚本 check_ldap_status.sh，本脚本只负责磁盘巡检。
#
#  用法
#    ./generateServerCheck.sh                 # 按默认阈值 85% 巡检并发送邮件
#    ./generateServerCheck.sh -T 70           # 自定义告警阈值
#    ./generateServerCheck.sh -u root -p xxx  # 覆盖登录账号（默认 bservice）
#    ./generateServerCheck.sh -m              # 只巡检 + 生成报告，不发邮件
#    ./generateServerCheck.sh -n              # 试运行：只打印将执行的命令
#    ./generateServerCheck.sh --no-debug      # 不再传 -v（不采集 expect 会话，产物更小）
#    ./generateServerCheck.sh --mail-on-alarm # 仅在有告警/异常节点时发信（高频巡检用）
#    ./generateServerCheck.sh -f out.log      # 离线渲染：用已有巡检输出生成报告（调试用）
#    ./generateServerCheck.sh -k 30           # 历史任务目录保留天数（默认 3，config.env KEEP_DAYS 可调）
#    ./generateServerCheck.sh --no-prune      # 不清理历史目录
#    ./generateServerCheck.sh --keep-old      # 不清空同名任务目录
#    ./generateServerCheck.sh -h              # 帮助
#
#  产出（都在 ${EMAIL_BASE}/${TASKNAME} 下，EMAIL_BASE 默认 /home/bservice/email）
#    server_check.html            邮件正文（摘要卡 + 超阈值告警明细 + 异常节点）
#    raw_check_output.log         巡检脚本的完整控制台输出
#    log/disk_result_<ts>.log     checkDiskUsage.sh 的分区明细日志（全量数据）
#    log/expect_debug_<ts>.log    expect 会话记录（-v 时产生，含主机 banner）
#    log/${TASKNAME}.log          本脚本编排日志
#    ${TASKNAME}.zip              附件（含 log/ 全部原始数据）
#
#  判定口径
#    告警：某分区使用率 **大于** 阈值（-T，默认 85）才计入，等于不报
#    异常：登录失败 / 登录成功但无有效磁盘行，逐台记入「异常节点」表
#
#  退出码 : 0 全部正常 | 1 存在告警或异常节点 | 2 前置检查失败或整轮采集失败 | 3 邮件发送失败
# =============================================================================

# 自举：保证跑在「真正的 bash」里（dash / SUSE 的 sh POSIX 模式都会吃掉部分语法）
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
# cron 的 PATH 极精简，这里补全常用路径
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# ---------------------------------------------------------------------------
# 0. 环境变量（全部可用外部环境变量覆盖）
# ---------------------------------------------------------------------------
### 辅助脚本目录（checkDiskUsage.sh / smtp_send_mail.sh 所在）
export BIN_PATH="${BIN_PATH:-/home/bservice/scripts}"

### 共享配置文件：收件人清单、SMTP 参数、巡检账号等集中放在这里，与 WSR 脚本共用
###   查找顺序：显式 CONFIG_ENV > ${BIN_PATH}/config.env > 脚本自身目录/config.env
###   文件不存在或未定义某项时，自动回落到下面脚本内置的默认值。
###   优先级：调用时显式 export / 命令行参数 > config.env > 脚本内置默认值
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

### 任务目录基底
export EMAIL_BASE="${EMAIL_BASE:-/home/bservice/email}"

### 巡检参数
export CHECK_USER="${CHECK_USER:-bservice}"
export CHECK_PASS="${CHECK_PASS:?未设置，请通过环境变量或参数提供}"
export WARN_THRESHOLD="${WARN_THRESHOLD:-85}"   # 与 config.env 保持一致（config 缺失时的兜底）
export CHECK_TIMEOUT="${CHECK_TIMEOUT:-15}"
export CHECK_DEBUG="${CHECK_DEBUG:-1}"      # 1=给 checkDiskUsage.sh 传 -v，采集 expect 会话

### 任务名：巡检是「当下快照」，用时间戳区分，不同于 WSR 的按日期
export TASKNAME="${TASKNAME:-ServerCheck_$(date +%Y%m%d%H%M%S)}"
export LOCAL_DIR="${LOCAL_DIR:-${EMAIL_BASE}/${TASKNAME}}"
export LOG_DIR="${LOCAL_DIR}/log"
export RUN_LOG="${LOG_DIR}/${TASKNAME}.log"
export EMAIL_CONTENT="${LOCAL_DIR}/server_check.html"
export RAW_OUT="${LOCAL_DIR}/raw_check_output.log"
export EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.zip"

### 邮件环境变量（与 WSR 日报同一套 SMTP）
export EMAIL_SERVER_IP="${EMAIL_SERVER_IP:-10.11.200.212}"
export EMAIL_SERVER_PORT="${EMAIL_SERVER_PORT:-25}"
export EMAIL_FROM="${EMAIL_FROM:-MTN@mtn.com.sy}"
export EMAIL_TITLE="${EMAIL_TITLE:-A7 ZAIN CRM Server Disk Check $(date '+%Y-%m-%d')}"
export EMAIL_LOGPATH="${EMAIL_LOGPATH:-${EMAIL_BASE}/log}"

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

### 运行开关
DO_MAIL=1; DRY_RUN=0; PRUNE_OLD=1; CLEAN_DIR=1
MAIL_ON_ALARM=0            # 1=仅在存在告警/异常节点时才发信（高频巡检用，避免邮件轰炸）
KEEP_DAYS="${KEEP_DAYS:-3}"   # 历史任务目录保留天数（config.env / -k 可覆盖）
INPUT_FILE=""               # -f：离线渲染来源
LOCK_FILE="/tmp/.generateServerCheck.lock"

# ---------------------------------------------------------------------------
# 1. 基础函数
# ---------------------------------------------------------------------------
MKLOG=0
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
die()  { err "$*"; echo ""; echo "中止：$*" >&2; exit 2; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

usage() {
    awk 'NR>1 {
        if ($0 ~ /^# ={10,}/) next
        if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next }
        exit
    }' "$0"
    exit 0
}

### 人类可读大小
hsize() {
    local n="${1:-0}" t
    if   [ "$n" -lt 1024 ];    then printf '%s B' "$n"
    elif [ "$n" -lt 1048576 ]; then printf '%s KB' "$(( (n + 512) / 1024 ))"
    else
        t=$(( (n * 10 + 524288) / 1048576 ))
        printf '%s.%s MB' "$((t / 10))" "$((t % 10))"
    fi
}

### HTML 转义（文件名/挂载点里可能出现 & < >）
h_esc() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

### 超长路径截断：k8s 的 NFS/PVC 路径可达 120+ 字符，Outlook 用 Word 引擎渲染
### 不支持 word-break，长串会横向溢出撑破表格，故中段省略；完整值见附件日志
shorten() {
    local s="$1" max="${2:-72}" keep
    if [ "${#s}" -le "$max" ]; then printf '%s' "$s"; return 0; fi
    keep=$(( (max - 3) / 2 ))
    printf '%s … %s' "${s:0:$keep}" "${s: -$keep}"
}

### 使用率进度条（邮件客户端不认 flex，用嵌套 table 保证兼容）
### 配色门限跟随告警阈值：≥90 红、≥阈值 橙、其余蓝 —— 改 -T 时水位条自动跟着变，不会脱节
bar() {
    local v="$1" color warn="${WARN_THRESHOLD:-85}"
    if   [ "$v" -ge 90 ];  then color="#c62828"
    elif [ "$v" -ge "$warn" ]; then color="#e6a23c"
    else                        color="#4a90d9"
    fi
    [ "$v" -gt 100 ] && v=100
    printf '<table cellpadding="0" cellspacing="0" border="0" style="width:96px;background:#eceff1;border-radius:4px;"><tr><td style="width:%s%%;background:%s;height:8px;border-radius:4px;font-size:0;line-height:0;">&nbsp;</td><td style="font-size:0;line-height:0;">&nbsp;</td></tr></table>' "$v" "$color"
}

# ---------------------------------------------------------------------------
# 2. 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -T|--threshold)
            [ $# -ge 2 ] || die "$1 需要一个阈值（0-100）"
            case "$2" in ''|*[!0-9]*) die "阈值必须是整数：$2" ;; esac
            [ "$2" -le 100 ] || die "阈值不能大于 100：$2"
            WARN_THRESHOLD="$2"; export WARN_THRESHOLD; shift 2 ;;
        -u|--user)  [ $# -ge 2 ] || die "$1 需要一个用户名"; CHECK_USER="$2"; export CHECK_USER; shift 2 ;;
        -p|--pass)  [ $# -ge 2 ] || die "$1 需要一个密码";   CHECK_PASS="$2"; export CHECK_PASS; shift 2 ;;
        -t|--timeout)
            [ $# -ge 2 ] || die "$1 需要超时秒数"
            case "$2" in ''|*[!0-9]*) die "超时必须是整数：$2" ;; esac
            CHECK_TIMEOUT="$2"; export CHECK_TIMEOUT; shift 2 ;;
        --no-debug) CHECK_DEBUG=0; export CHECK_DEBUG; shift ;;
        --mail-on-alarm) MAIL_ON_ALARM=1; shift ;;
        -m|--no-mail) DO_MAIL=0; shift ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -f|--file)  [ $# -ge 2 ] || die "$1 需要一个巡检输出文件"; INPUT_FILE="$2"; shift 2 ;;
        -k|--keep-days)
            [ $# -ge 2 ] || die "$1 需要保留天数"
            case "$2" in ''|*[!0-9]*) die "保留天数必须是整数：$2" ;; esac
            KEEP_DAYS="$2"; shift 2 ;;
        --no-prune) PRUNE_OLD=0; shift ;;
        --keep-old) CLEAN_DIR=0; shift ;;
        -h|--help) usage ;;
        *) die "未知参数：$1（用 -h 查看用法）" ;;
    esac
done

# ---------------------------------------------------------------------------
# 3. 单实例锁
# ---------------------------------------------------------------------------
if command -v flock >/dev/null 2>&1 && [ "$DRY_RUN" = "0" ]; then
    exec 9>"$LOCK_FILE" || die "无法创建锁文件：$LOCK_FILE"
    flock -n 9 || die "已有另一个 generateServerCheck.sh 在实例运行（锁：$LOCK_FILE）"
fi

# ---------------------------------------------------------------------------
# 4. 目录准备与清理
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" = "0" ]; then
    if [ -d "$LOCAL_DIR" ] && [ "$CLEAN_DIR" = "1" ]; then
        find "$LOCAL_DIR" -mindepth 1 -delete 2>/dev/null \
            || warn "同名任务目录清空未完全成功，检查属主：$LOCAL_DIR"
    fi
    mkdir -p "$LOCAL_DIR" "$LOG_DIR" "$EMAIL_LOGPATH" 2>/dev/null \
        || die "目录创建失败：$LOCAL_DIR / $LOG_DIR / $EMAIL_LOGPATH"
    [ -w "$LOCAL_DIR" ] && [ -w "$LOG_DIR" ] || die "目录不可写（检查属主）：$LOCAL_DIR"
    : > "$RUN_LOG" 2>/dev/null || die "日志文件不可写：$RUN_LOG"
    MKLOG=1

    info "=========================================================="
    info " A7 ZAIN CRM 生产节点磁盘巡检"
    info " 执行主机   : $(hostname) ($(whoami))"
    info " 任务名     : ${TASKNAME}"
    info " 输出目录   : ${LOCAL_DIR}"
    info " 告警阈值   : ${WARN_THRESHOLD}%（使用率大于该值才告警）"
    info " 登录账号   : ${CHECK_USER}（expect 密码认证，超时 ${CHECK_TIMEOUT}s）"
    info " 日志       : ${RUN_LOG}"
    info " 配置文件   : ${CONFIG_ENV}$( [ "$CONFIG_ENV_LOADED" = "1" ] && echo "（已加载）" || echo "（未找到，使用脚本内置默认值）" )"
    info " 收件人     : ${RECP_CNT} 个"
    info "=========================================================="
fi

# ---------------------------------------------------------------------------
# 5. 前置检查
# ---------------------------------------------------------------------------
find_helper() {
    local name="$1" d self_dir
    self_dir="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
    for d in "$BIN_PATH" "$(dirname "$0")" "$self_dir" /home/bservice/scripts; do
        [ -n "$d" ] && [ -f "${d}/${name}" ] && { printf '%s' "${d}/${name}"; return 0; }
    done
    return 1
}

CHECK_SH="$(find_helper checkDiskUsage.sh)"
SMTP_SH="$(find_helper smtp_send_mail.sh)"

if [ "$DRY_RUN" = "1" ]; then
    hr
    info "DRY-RUN 将要执行："
    info "  1) ${CHECK_SH:-<未找到 checkDiskUsage.sh>} -u ${CHECK_USER} -p ****** -T ${WARN_THRESHOLD} $([ "$CHECK_DEBUG" = "1" ] && echo -v)"
    info "  2) 解析输出 -> 生成 ${EMAIL_CONTENT}"
    info "  3) 打包 -> ${EMAIL_ATTACHMENT}"
    info "  4) $([ "$DO_MAIL" = "1" ] && echo "发信：bash ${SMTP_SH##*/}（${RECP_CNT} 个收件人）" || echo "跳过发信（-m）")"
    exit 0
fi

info "--- 前置检查 ---"
if [ -n "$INPUT_FILE" ]; then
    info "离线渲染模式（-f）：跳过 checkDiskUsage.sh / expect 检查"
else
    [ -n "$CHECK_SH" ] || die "找不到 checkDiskUsage.sh
       已查找：${BIN_PATH} / $(dirname "$0") / /home/bservice/scripts
       请把它放到 ${BIN_PATH} 并 chmod 755，或用 BIN_PATH=/path 指定。"
    [ -r "$CHECK_SH" ] || die "巡检脚本不可读：$CHECK_SH"
    ok "巡检脚本：$CHECK_SH"

    command -v expect >/dev/null 2>&1 || die "本机未安装 expect（checkDiskUsage.sh 依赖它登录被检节点）"
    ok "expect 可用：$(command -v expect)"
fi

if [ "$DO_MAIL" = "1" ]; then
    [ -n "$SMTP_SH" ] || die "找不到发信脚本 smtp_send_mail.sh（已查找：${BIN_PATH} / $(dirname "$0")）"
    ok "发信脚本：$SMTP_SH"
fi

ARCHIVER="zip"
if ! command -v zip >/dev/null 2>&1; then
    ARCHIVER="tar"; warn "未找到 zip，改用 tar.gz 打包"
    EMAIL_ATTACHMENT="${LOCAL_DIR}/${TASKNAME}.tar.gz"
    export EMAIL_ATTACHMENT
fi
hr

# ---------------------------------------------------------------------------
# 6. 执行巡检
# ---------------------------------------------------------------------------
T_ALL0=$(date +%s)
CHECK_RC=0

if [ -n "$INPUT_FILE" ]; then
    info "--- 离线渲染：读取已有巡检输出 ${INPUT_FILE} ---"
    [ -r "$INPUT_FILE" ] || die "输入文件不可读：$INPUT_FILE"
    CHECK_OUT="$(cat "$INPUT_FILE")"
    ok "已加载 $(printf '%s' "$CHECK_OUT" | wc -l | tr -d ' ') 行输出"
else
    info "--- 执行磁盘巡检（阈值 ${WARN_THRESHOLD}%）---"
    CHECK_ARGS=(-u "$CHECK_USER" -p "$CHECK_PASS" -T "$WARN_THRESHOLD" -t "$CHECK_TIMEOUT")
    [ "$CHECK_DEBUG" = "1" ] && CHECK_ARGS+=(-v)
    info "    命令：sh ${CHECK_SH} -u ${CHECK_USER} -p ****** -T ${WARN_THRESHOLD} -t ${CHECK_TIMEOUT}$([ "$CHECK_DEBUG" = "1" ] && echo ' -v')"

    CHECK_OUT="$(sh "$CHECK_SH" "${CHECK_ARGS[@]}" 2>&1)"
    CHECK_RC=$?
    printf '%s\n' "$CHECK_OUT" > "$RAW_OUT" 2>/dev/null || warn "原始输出落盘失败：$RAW_OUT"
    printf '\n===== CHECK %s （rc=%s）=====\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$CHECK_RC" "$CHECK_OUT" >> "$RUN_LOG"

    # 巡检脚本退出码：0 正常 / 1 有告警 / 2 有节点失败
    case "$CHECK_RC" in
        0) ok "巡检完成（无告警）" ;;
        1) warn "巡检完成（存在超阈值分区）" ;;
        2) warn "巡检完成（存在采集失败节点）" ;;
        *) warn "巡检脚本返回异常码 rc=${CHECK_RC}，继续按输出内容出报告" ;;
    esac

    # 收敛 checkDiskUsage.sh 生成的临时文件，避免 /tmp 长期堆积
    DISK_LOG="$(printf '%s\n' "$CHECK_OUT" | sed -n 's/.*｜ 日志 \(\/tmp\/checkDiskUsage_result\.log_[0-9]*\).*/\1/p' | tail -1)"
    if [ -n "$DISK_LOG" ] && [ -f "$DISK_LOG" ]; then
        cp -f "$DISK_LOG" "${LOG_DIR}/disk_result_$(date +%Y%m%d%H%M%S).log" 2>/dev/null \
            && ok "分区明细日志已归档：log/disk_result_*.log" \
            || warn "分区明细日志归档失败：$DISK_LOG"
    fi
    DBG_LOG="$(printf '%s\n' "$CHECK_OUT" | sed -n 's/.*expect 会话记录：\([^（]*\)（.*/\1/p' | tail -1)"
    if [ -n "$DBG_LOG" ] && [ -f "$DBG_LOG" ]; then
        # debug 日志 checkDiskUsage.sh 自己不清理，这里用 mv 收走，避免 /tmp 长期堆积
        mv -f "$DBG_LOG" "${LOG_DIR}/expect_debug_$(date +%Y%m%d%H%M%S).log" 2>/dev/null \
            && ok "expect 会话记录已归档：log/expect_debug_*.log" \
            || warn "expect 会话记录归档失败：$DBG_LOG"
    fi
    # 兜底清理历史遗留（早期版本只写不删）
    find /tmp -maxdepth 1 -name 'checkDiskUsage_debug_*.log' -mtime +7 -delete 2>/dev/null || true
fi

if [ -z "$(printf '%s' "$CHECK_OUT" | tr -d '[:space:]')" ]; then
    die "巡检无任何输出，无法生成报告（检查 ${CHECK_SH} 是否可执行）"
fi

# ---------------------------------------------------------------------------
# 7. 解析巡检输出
# ---------------------------------------------------------------------------
SUMMARY_LINE="$(printf '%s\n' "$CHECK_OUT" | grep -a '节点总数' | tail -1)"
TOTAL_N=0; OK_N=0; FAIL_N=0; ALARM_N=0
if [ -n "$SUMMARY_LINE" ]; then
    TOTAL_N="$(printf '%s' "$SUMMARY_LINE" | sed -n 's/.*节点总数 \([0-9]\{1,\}\).*/\1/p')"
    OK_N="$(printf '%s' "$SUMMARY_LINE"    | sed -n 's/.*成功 \([0-9]\{1,\}\) ｜.*/\1/p')"
    FAIL_N="$(printf '%s' "$SUMMARY_LINE"  | sed -n 's/.*失败 \([0-9]\{1,\}\) ｜.*/\1/p')"
    ALARM_N="$(printf '%s' "$SUMMARY_LINE" | sed -n 's/.*超阈值告警 \([0-9]\{1,\}\).*/\1/p')"
fi
TOTAL_N="${TOTAL_N:-0}"; OK_N="${OK_N:-0}"; FAIL_N="${FAIL_N:-0}"; ALARM_N="${ALARM_N:-0}"

START_TIME="$(printf '%s\n' "$CHECK_OUT" | sed -n 's/.*磁盘检查开始时间：\([0-9-]* [0-9:]*\).*/\1/p' | head -1)"
END_TIME="$(printf '%s\n' "$CHECK_OUT" | sed -n 's/.*磁盘检查结束时间：\([0-9-]* [0-9:]*\).*/\1/p' | head -1)"
START_TIME="${START_TIME:-未知}"; END_TIME="${END_TIME:-未知}"

### 告警明细：Node / Filesystem / Mount / Usage
ALERT_TSV="$(printf '%s\n' "$CHECK_OUT" | grep -a 'DiskThresholdAlarm' | awk -F'｜' '
    {
        node=$2; sub(/^[ \t]*Node：/,"",node)
        fs=$3;   sub(/^[ \t]*Filesystem：/,"",fs)
        mp=$4;   sub(/^[ \t]*Mount：/,"",mp)
        us=$5;   sub(/^[ \t]*Usage：/,"",us); sub(/%[ \t]*$/,"",us)
        if (us ~ /^[0-9]+$/) printf "%s\t%s\t%s\t%s\n", node, fs, mp, us
    }')"

### 异常节点：登录失败 / 无有效磁盘行
FAIL_TSV="$(printf '%s\n' "$CHECK_OUT" | awk '
    /检查失败（/ {
        s=$0
        sub(/^.*>>> 节点 /,"",s)
        p=index(s,"("); if (p==0) next
        host=substr(s,1,p-1)
        rest=substr(s,p+1); q=index(rest,")"); if (q==0) next
        ip=substr(rest,1,q-1)
        d=substr(rest,q+1)
        sub(/^[ \t]*检查失败（/,"",d)
        sub(/）[，,][ \t]*已跳过[ \t]*$/,"",d)
        printf "%s\t%s\t%s\n", host, ip, d
        next
    }
    /无有效磁盘行/ {
        s=$0
        sub(/^.*>>> 节点 /,"",s)
        p=index(s,"("); if (p==0) next
        host=substr(s,1,p-1)
        rest=substr(s,p+1); q=index(rest,")"); if (q==0) next
        ip=substr(rest,1,q-1)
        printf "%s\t%s\t%s\n", host, ip, "登录成功但无有效磁盘行（表头之外为空）"
    }')"

A_CNT=0; F_CNT=0
[ -n "$ALERT_TSV" ] && A_CNT="$(printf '%s\n' "$ALERT_TSV" | grep -c .)"
[ -n "$FAIL_TSV" ]  && F_CNT="$(printf '%s\n' "$FAIL_TSV"  | grep -c .)"

# 告警按使用率降序，最危险的排最前
if [ -n "$ALERT_TSV" ]; then
    ALERT_TSV="$(printf '%s\n' "$ALERT_TSV" | sort -t $'\t' -k4,4nr)"
fi

info "解析结果：节点 ${TOTAL_N} / 成功 ${OK_N} / 采集失败 ${FAIL_N} / 告警分区 ${ALARM_N}（明细 ${A_CNT} 行，异常节点 ${F_CNT} 台）"

### 结构化结果，便于后续对账
{
    printf 'field\tvalue\n'
    printf 'taskname\t%s\n'   "$TASKNAME"
    printf 'start\t%s\n'      "$START_TIME"
    printf 'end\t%s\n'        "$END_TIME"
    printf 'threshold\t%s\n'  "$WARN_THRESHOLD"
    printf 'total\t%s\n'      "$TOTAL_N"
    printf 'ok\t%s\n'         "$OK_N"
    printf 'fail\t%s\n'       "$FAIL_N"
    printf 'alarm\t%s\n'      "$ALARM_N"
} > "${LOCAL_DIR}/status.tsv" 2>/dev/null || true

# ---------------------------------------------------------------------------
# 8. 生成邮件正文（HTML）
# ---------------------------------------------------------------------------
### 告警行
ALERT_ROWS=""
if [ -n "$ALERT_TSV" ]; then
    while IFS=$'\t' read -r node fs mp us; do
        [ -z "$node" ] && continue
        node_h="$(h_esc "$node")"; fs_h="$(h_esc "$(shorten "$fs" 72)")"; mp_h="$(h_esc "$(shorten "$mp" 72)")"
        ALERT_ROWS="${ALERT_ROWS}<tr>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;font-weight:bold;color:#222;white-space:nowrap\">${node_h}</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;color:#555;word-break:break-all;max-width:240px\">${fs_h}</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;color:#555;word-break:break-all;max-width:240px\">${mp_h}</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;text-align:right;white-space:nowrap\"><span style=\"font-weight:bold;color:#c62828\">${us}%</span></td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6\">$(bar "$us")</td>
    </tr>
"
    done <<< "$ALERT_TSV"
else
    ALERT_ROWS="<tr><td colspan=\"5\" style=\"padding:14px 10px;color:#1a7f37;text-align:center\">本次无分区超过 ${WARN_THRESHOLD}% 阈值</td></tr>
"
fi

### 异常节点行
FAIL_ROWS=""
if [ -n "$FAIL_TSV" ]; then
    while IFS=$'\t' read -r host ip desc; do
        [ -z "$host" ] && continue
        FAIL_ROWS="${FAIL_ROWS}<tr>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;font-weight:bold;color:#222;white-space:nowrap\">$(h_esc "$host")</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;color:#555;white-space:nowrap\">$(h_esc "$ip")</td>
      <td style=\"padding:8px 10px;border-bottom:1px solid #e6e6e6;color:#c62828;word-break:break-all\">$(h_esc "$desc")</td>
    </tr>
"
    done <<< "$FAIL_TSV"
fi

### 顶部横幅（磁盘告警 / 采集异常 合并表述）
ALERT_ITEMS=""
[ "${ALARM_N:-0}" -gt 0 ]  && ALERT_ITEMS="${ALERT_ITEMS}超阈值分区 ${ALARM_N} 个、"
[ "$F_CNT" -gt 0 ]         && ALERT_ITEMS="${ALERT_ITEMS}异常节点 ${F_CNT} 台、"

if [ -n "$ALERT_ITEMS" ]; then
    BANNER_BG="#fdf0f0"; BANNER_TX="#a12020"
    BANNER="需要关注：${ALERT_ITEMS%、}"
elif [ "${TOTAL_N:-0}" -gt 0 ]; then
    BANNER_BG="#eef8f1"; BANNER_TX="#1a7f37"
    BANNER="全部 ${OK_N} 台节点巡检正常，无分区超过 ${WARN_THRESHOLD}%"
else
    BANNER_BG="#fdf6e3"; BANNER_TX="#8a6d3b"
    BANNER="未解析到巡检汇总行，请查看附件中的原始输出"
fi

### 采集完整性提示（节点数少于清单或心跳缺失时给出）
CONSISTENCY_NOTE=""
if [ "${TOTAL_N:-0}" -gt 0 ] && [ "$FAIL_N" -gt 0 ]; then
    CONSISTENCY_NOTE="<div>· 本次有 <b style=\"color:#a12020\">${FAIL_N}</b> 台节点采集失败，其磁盘状态未纳入判定，请尽快核查（失败原因见上表与附件日志）。</div>"
fi

cat > "$EMAIL_CONTENT" <<EOF
<!DOCTYPE html>
<html><head><meta charset="UTF-8"><title>${TASKNAME}</title></head>
<body style="margin:0;padding:0;background:#f4f5f7;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f5f7;padding:24px 0;">
<tr><td align="center">
<table role="presentation" width="900" cellpadding="0" cellspacing="0" style="background:#ffffff;border:1px solid #e3e5e8;border-radius:6px;font-family:'Microsoft YaHei',Arial,sans-serif;font-size:13px;color:#333;">

  <tr><td style="background:#12395c;padding:18px 24px;border-radius:6px 6px 0 0;">
    <div style="color:#ffffff;font-size:18px;font-weight:bold;">A7 ZAIN CRM &nbsp;|&nbsp; Server Disk Usage Check</div>
    <div style="color:#bcd0e4;font-size:12px;margin-top:6px;">Production Nodes &nbsp;·&nbsp; Threshold ${WARN_THRESHOLD}% &nbsp;·&nbsp; $(date '+%Y-%m-%d %H:%M')</div>
  </td></tr>

  <tr><td style="padding:18px 24px 6px 24px;">
    <div style="background:${BANNER_BG};color:${BANNER_TX};padding:10px 14px;border-radius:4px;font-weight:bold;">${BANNER}</div>
  </td></tr>

  <tr><td style="padding:12px 24px 0 24px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:separate;border-spacing:8px 0;font-size:12px;">
      <tr>
        <td width="25%" style="background:#f7f9fc;border:1px solid #e6ebf2;border-radius:5px;padding:12px 10px;text-align:center;">
          <div style="color:#12395c;font-size:22px;font-weight:bold;">${TOTAL_N}</div><div style="color:#8a949e;margin-top:4px;">巡检节点</div></td>
        <td width="25%" style="background:#f6fbf7;border:1px solid #e2f0e6;border-radius:5px;padding:12px 10px;text-align:center;">
          <div style="color:#1a7f37;font-size:22px;font-weight:bold;">${OK_N}</div><div style="color:#8a949e;margin-top:4px;">采集成功</div></td>
        <td width="25%" style="background:#fdf6f6;border:1px solid #f5e2e2;border-radius:5px;padding:12px 10px;text-align:center;">
          <div style="color:#c62828;font-size:22px;font-weight:bold;">${FAIL_N}</div><div style="color:#8a949e;margin-top:4px;">采集失败</div></td>
        <td width="25%" style="background:#fdf8ef;border:1px solid #f4e8d3;border-radius:5px;padding:12px 10px;text-align:center;">
          <div style="color:#b26a00;font-size:22px;font-weight:bold;">${ALARM_N}</div><div style="color:#8a949e;margin-top:4px;">超阈值分区</div></td>
      </tr>
    </table>
  </td></tr>

  <tr><td style="padding:14px 24px 0 24px;font-size:12px;color:#555;">
    <div style="padding:3px 0;">巡检区间：<b style="color:#222">${START_TIME} ~ ${END_TIME}</b></div>
    <div style="padding:3px 0;">执行主机：<b style="color:#222">$(hostname) / 登录账号 ${CHECK_USER}</b>　告警口径：<b style="color:#222">使用率 &gt; ${WARN_THRESHOLD}%</b></div>
  </td></tr>

  <tr><td style="padding:16px 24px 0 24px;">
    <div style="font-weight:bold;color:#12395c;font-size:13px;margin-bottom:8px;">一、超阈值分区明细（${ALARM_N} 个）</div>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12.5px;">
      <tr style="background:#f0f3f7;">
        <th align="left"   width="140" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">节点</th>
        <th align="left"   width="225" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">文件系统</th>
        <th align="left"   width="225" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">挂载点</th>
        <th align="right"  width="70"  style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">使用率</th>
        <th align="left"   width="105" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">水位</th>
      </tr>
${ALERT_ROWS}    </table>
    <div style="font-size:11.5px;color:#9aa0a6;padding-top:6px;">注：文件系统 / 挂载点超过 72 字符时中段省略（…），完整路径见附件 log/disk_result_*.log。</div>
  </td></tr>

  <tr><td style="padding:18px 24px 0 24px;">
    <div style="font-weight:bold;color:#12395c;font-size:13px;margin-bottom:8px;">二、异常节点（${F_CNT} 台）</div>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e6e6e6;font-size:12.5px;">
      <tr style="background:#f0f3f7;">
        <th align="left" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">节点</th>
        <th align="left" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">IP</th>
        <th align="left" style="padding:9px 10px;border-bottom:1px solid #d9dee5;color:#12395c;">失败原因</th>
      </tr>
$([ -z "$FAIL_ROWS" ] && printf '<tr><td colspan="3" style="padding:14px 10px;color:#1a7f37;text-align:center">全部节点采集正常</td></tr>\n' || printf '%s' "$FAIL_ROWS")    </table>
  </td></tr>

  <tr><td style="padding:16px 24px 4px 24px;font-size:12px;color:#666;line-height:1.9;">
    <div>· 附件 <b>$(basename "$EMAIL_ATTACHMENT")</b> 内含 <b>log/disk_result_*.log</b>（全部 ${TOTAL_N} 台节点的分区明细，含未告警项）与 <b>raw_check_output.log</b>（巡检脚本原始输出）。</div>
    <div>· 虚拟/容器文件系统（containerd、tmpfs、devtmpfs、loop、udev）已在采集端过滤，不计入判定。</div>
    ${CONSISTENCY_NOTE}
    <div>· 告警口径为「使用率大于 ${WARN_THRESHOLD}%」，等于阈值不告警；如需调整用 <code style="background:#f3f4f6;padding:1px 5px;border-radius:3px;">-T</code> 参数。</div>
  </td></tr>

  <tr><td style="padding:14px 24px 22px 24px;">
    <div style="border-top:1px solid #eceef1;padding-top:12px;font-size:11.5px;color:#9aa0a6;">
      本邮件由 generateServerCheck.sh 自动生成并发送，请勿直接回复。<br>
      Inspur &nbsp;|&nbsp; A7 ZAIN CRM Delivery Team &nbsp;|&nbsp; 任务 ${TASKNAME}
    </div>
  </td></tr>

</table>
</td></tr>
</table>
</body></html>
EOF

if [ -s "$EMAIL_CONTENT" ]; then
    ok "邮件正文已生成：${EMAIL_CONTENT}（$(hsize "$(stat -c%s "$EMAIL_CONTENT" 2>/dev/null || echo 0)")）"
else
    die "邮件正文生成失败：${EMAIL_CONTENT}"
fi

# ---------------------------------------------------------------------------
# 8.1 高频巡检免打扰：无告警、无异常节点时跳过打包与发信
#     （报告与原始日志照常落盘，随时可查；cron 每 15 分钟一跑时避免一天 96 封邮件）
# ---------------------------------------------------------------------------
if [ "$MAIL_ON_ALARM" = "1" ] && [ "$DO_MAIL" = "1" ] \
   && [ "${ALARM_N:-0}" -eq 0 ] && [ "$F_CNT" -eq 0 ]; then
    warn "无超阈值分区、无异常节点：按 --mail-on-alarm 跳过打包与发信（报告已落盘：${LOCAL_DIR}）"
    DO_MAIL=0
    HAS_ATTACH=0
    SKIP_MAIL_NOTE=1
fi

# ---------------------------------------------------------------------------
# 9. 打包附件
# ---------------------------------------------------------------------------
if [ "${SKIP_MAIL_NOTE:-0}" = "1" ]; then
    # 免打扰轮次：不发信就不打包，省 IO
    HAS_ATTACH=0
    unset EMAIL_ATTACHMENT
else
HAS_ATTACH=1
TMP_PKG="$(mktemp "/tmp/${TASKNAME}.XXXXXX")" || die "无法创建临时文件"
rm -f "$TMP_PKG"
if [ "$ARCHIVER" = "zip" ]; then
    ( cd "$LOCAL_DIR" || exit 90
      zip -r -q "$TMP_PKG" . -x "$(basename "$EMAIL_ATTACHMENT")" )
    PKG_RC=$?
else
    tar -czf "$TMP_PKG" -C "$LOCAL_DIR" --exclude="$(basename "$EMAIL_ATTACHMENT")" . 2>/dev/null
    PKG_RC=$?
fi
if [ "$PKG_RC" -ne 0 ] || [ ! -s "$TMP_PKG" ]; then
    rm -f "$TMP_PKG"; HAS_ATTACH=0
    warn "打包失败（rc=${PKG_RC}），本次仅发送正文"
    # 正文里还写着「附件 xxx」，补一条醒目提示，避免收件人以为附件丢了
    unset EMAIL_ATTACHMENT
    if [ -s "$EMAIL_CONTENT" ]; then
        ATTACH_NOTE="<div style=\"margin-top:8px;padding:8px 10px;background:#fdf0f0;color:#a12020;border-radius:4px;\">注意：本次附件打包失败，邮件未附带压缩包。原始采集数据已保留在服务器 <code>${LOCAL_DIR}</code>，请登录执行机自取。</div>"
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
    [ "$ASIZE" -gt 9961472 ] && warn "附件超过 9.5 MB，部分邮件网关会拒收"
    unset ASIZE
fi
unset TMP_PKG PKG_RC
fi

# ---------------------------------------------------------------------------
# 10. 发送邮件
# ---------------------------------------------------------------------------
MAIL_RC=0
if [ "${SKIP_MAIL_NOTE:-0}" = "1" ]; then
    info "按 --mail-on-alarm 跳过发信（本轮无告警、无异常节点）"
elif [ "$DO_MAIL" != "1" ]; then
    warn "已指定 -m，跳过发信"
    [ "$HAS_ATTACH" = "0" ] && unset EMAIL_ATTACHMENT
elif [ "$HAS_ATTACH" = "0" ]; then
    unset EMAIL_ATTACHMENT
fi

if [ "$DO_MAIL" = "1" ]; then
    info "--- 发送邮件 ---"
    SMTP_OUT="$(
        cd "$(dirname "$SMTP_SH")" || exit 90
        bash "./$(basename "$SMTP_SH")" 2>&1
    )"
    MAIL_RC=$?
    printf '\n===== SMTP %s =====\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$SMTP_OUT" >> "$RUN_LOG"
    printf '%s\n' "$SMTP_OUT" | grep -aE '收件人|附件|投递成功|投递失败|全部 .* 被拒|结果:' | sed 's/^/    /' || true
    if [ "$MAIL_RC" -eq 0 ]; then
        ok "邮件发送成功（${RECP_CNT} 个收件人）"
    else
        err "邮件发送失败，rc=${MAIL_RC}（完整输出见 ${RUN_LOG} 的 SMTP 段）"
    fi
    unset SMTP_OUT
fi

# ---------------------------------------------------------------------------
# 11. 清理历史任务目录
# ---------------------------------------------------------------------------
if [ "$PRUNE_OLD" = "1" ]; then
    info "--- 清理 ${KEEP_DAYS} 天前的历史任务目录 ---"
    OLD_DIRS="$(find "$EMAIL_BASE" -mindepth 1 -maxdepth 1 -type d -name 'ServerCheck_*' \
                    -mtime +"$KEEP_DAYS" 2>/dev/null | sort)"
    if [ -z "$OLD_DIRS" ]; then
        info "    无超过 ${KEEP_DAYS} 天的目录，无需清理"
    else
        printf '%s\n' "$OLD_DIRS" | while IFS= read -r d; do
            case "$d" in
                "${EMAIL_BASE%/}"/ServerCheck_*)
                    if [ "$(readlink -f "$d" 2>/dev/null)" = "$(readlink -f "$LOCAL_DIR" 2>/dev/null)" ]; then
                        warn "    跳过当前任务目录：$d"; continue
                    fi
                    D_SZ="$(du -sh "$d" 2>/dev/null | awk '{print $1}')"
                    if rm -rf -- "$d"; then info "    已删除：$d（${D_SZ:-?}）"
                    else warn "    删除失败（权限？）：$d"; fi
                    ;;
                *) warn "    跳过非预期路径：$d" ;;
            esac
        done
    fi
fi

# ---------------------------------------------------------------------------
# 12. 汇总
# ---------------------------------------------------------------------------
T_ALL1=$(date +%s)
hr
info "=============== 任务结束 ==============="
info " 巡检结果 : 节点 ${TOTAL_N} / 成功 ${OK_N} / 失败 ${FAIL_N} / 告警分区 ${ALARM_N}"
info " 报告目录 : ${LOCAL_DIR}"
# 附件 / 邮件状态：按实际执行结果如实呈现，避免发信失败时仍显示「已发送」
if [ "${SKIP_MAIL_NOTE:-0}" = "1" ]; then
    ATTACH_STATE="未生成（本轮未发信）"
elif [ "$HAS_ATTACH" = "1" ]; then
    ATTACH_STATE="$(basename "$EMAIL_ATTACHMENT")"
else
    ATTACH_STATE="未生成（见上方告警）"
fi
if [ "${SKIP_MAIL_NOTE:-0}" = "1" ]; then
    MAIL_STATE="未发送（无告警，--mail-on-alarm）"
elif [ "$DO_MAIL" != "1" ]; then
    MAIL_STATE="未发送（-m）"
elif [ "$MAIL_RC" -eq 0 ]; then
    MAIL_STATE="已发送 -> ${RECP_CNT} 个收件人"
else
    MAIL_STATE="发送失败，rc=${MAIL_RC}（见日志 SMTP 段）"
fi
info " 附件     : ${ATTACH_STATE}"
info " 邮件     : ${MAIL_STATE}"
info " 总耗时   : $((T_ALL1 - T_ALL0)) 秒"
info " 日志     : ${RUN_LOG}"
info "========================================"

[ "$MAIL_RC" -ne 0 ] && exit 3
[ "${TOTAL_N:-0}" -eq 0 ] && exit 2
[ "$F_CNT" -gt 0 ] && exit 1
[ "${ALARM_N:-0}" -gt 0 ] && exit 1
exit 0

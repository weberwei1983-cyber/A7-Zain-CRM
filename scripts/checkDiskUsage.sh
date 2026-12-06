#!/bin/bash
# =============================================================================
# checkDiskUsage.sh —— 批量节点磁盘使用率巡检（expect 密码登录版）
#
# 用法：
#   ./checkDiskUsage.sh -u <用户名> -p <密码> [-T 阈值] [-t 超时秒] [-P 端口]
#
# 示例：
#   ./checkDiskUsage.sh -u root -p 'REPLACE_ME'
#   ./checkDiskUsage.sh -u root -p 'REPLACE_ME' -T 85 -t 10
#
# 说明：
#   1) 41 个节点共用同一套账号密码，通过 -u / -p 传入；
#   2) 密码通过环境变量下传给 expect，不会出现在 expect/ssh 的进程命令行里；
#      但仍会出现在本 shell 的 history 与 ps（本脚本自身）中，如需规避可改为：
#      export DISK_USER=root DISK_PASS='xxx' && ./checkDiskUsage.sh
#   3) 依赖本机已安装 expect（CentOS/RHEL：yum install -y expect）；
#   4) 单节点登录失败只记录并跳过，不影响其余节点。
# =============================================================================

# ---------- 强制以 bash 运行（误用 sh/dash 调用时自动切换，避免语法错误） ----------
if [ -z "${BASH_VERSION:-}" ]; then
    if command -v bash >/dev/null 2>&1; then
        exec bash "$0" "$@"
    fi
    echo "错误：本脚本依赖 bash，当前解释器不支持且未找到 bash，请改用 bash $0 执行" >&2
    exit 1
fi


# ---------- 默认配置 ----------
WARN_THRESHOLD=80          # 磁盘告警阈值（%）
CONN_TIMEOUT=15            # 单节点 expect 登录超时（秒）
SSH_PORT=22                # SSH 端口
LOG_PREFIX="/tmp/checkDiskUsage_result.log"
RUSER="${DISK_USER:-}"     # 优先取 -u，其次取环境变量 DISK_USER
RPASS="${DISK_PASS:-}"     # 优先取 -p，其次取环境变量 DISK_PASS
DEBUG=0                    # -v 开启调试模式（记录完整 expect 交互）

usage() {
    cat <<EOF
用法: $(basename "$0") -u <用户名> -p <密码> [-T 阈值] [-t 超时秒] [-P SSH端口] [-v]

  -u  登录用户名（全部节点共用，必填）
  -p  登录密码（必填，含特殊字符时请用单引号包裹）
  -T  磁盘告警阈值，默认 ${WARN_THRESHOLD}
  -t  单节点登录超时秒数，默认 ${CONN_TIMEOUT}
  -P  SSH 端口，默认 ${SSH_PORT}
  -v  调试模式：记录完整 expect 会话交互，用于排查登录失败
  -h  显示本帮助

示例:
  $(basename "$0") -u root -p 'REPLACE_ME'
  $(basename "$0") -u root -p 'REPLACE_ME' -v      # 登录失败时先这样跑一次
EOF
}

# ---------- 参数解析 ----------
while getopts ":u:p:T:t:P:hv" opt; do
    case "$opt" in
        u) RUSER="$OPTARG" ;;
        p) RPASS="$OPTARG" ;;
        T) WARN_THRESHOLD="$OPTARG" ;;
        t) CONN_TIMEOUT="$OPTARG" ;;
        P) SSH_PORT="$OPTARG" ;;
        v) DEBUG=1 ;;
        h) usage; exit 0 ;;
        :) echo "错误：参数 -$OPTARG 缺少取值" >&2; usage >&2; exit 1 ;;
        \?) echo "错误：未知参数 -$OPTARG" >&2; usage >&2; exit 1 ;;
    esac
done

# ---------- 环境自检 ----------
if [ -z "$RUSER" ] || [ -z "$RPASS" ]; then
    echo "错误：必须通过 -u 指定用户名、-p 指定密码" >&2
    usage >&2
    exit 1
fi

if ! command -v expect >/dev/null 2>&1; then
    echo "错误：未找到 expect 命令，请先安装（CentOS/RHEL: yum install -y expect）" >&2
    exit 1
fi

case "$WARN_THRESHOLD" in
    ''|*[!0-9]*) echo "错误：-T 必须是 0-100 的整数" >&2; exit 1 ;;
esac
if [ "$WARN_THRESHOLD" -gt 100 ]; then
    echo "错误：-T 取值不能大于 100" >&2; exit 1
fi

# ---------- 日志初始化 ----------
LOG_FILE="${LOG_PREFIX}_$(date +%Y%m%d%H%M%S)"
# 清理 7 天前的历史日志
find /tmp -maxdepth 1 -name "checkDiskUsage_result.log_*" -mtime +7 -delete 2>/dev/null

# ---------- 调试模式 ----------
# -v 时把每台节点的完整 expect 会话追加到同一文件，用于判定登录失败的真实原因
DEBUG_LOG=""
if [ "$DEBUG" -eq 1 ]; then
    DEBUG_LOG="/tmp/checkDiskUsage_debug_$(date +%Y%m%d%H%M%S).log"
    : > "$DEBUG_LOG"
    echo "===== 调试模式开启，expect 会话记录：${DEBUG_LOG}（含主机 banner，排查完请删除） =====" | tee -a "$LOG_FILE"
fi

# ---------- 生成 expect 登录脚本（参数全部走环境变量，避免密码进入命令行） ----------
EXP_SCRIPT=$(mktemp /tmp/.checkDiskUsage_expect.XXXXXX.exp)
trap 'rm -f "$EXP_SCRIPT"' 0

cat > "$EXP_SCRIPT" <<'EXP_EOF'
#!/usr/bin/expect -f
# 由 checkDiskUsage.sh 动态生成，请勿手工修改
set host    $env(EXP_HOST)
set port    $env(EXP_PORT)
set ruser   $env(EXP_USER)
set pass    $env(EXP_PASS)
set timeout $env(EXP_TIMEOUT)

log_user 0

# 关键：expect 默认匹配缓冲仅 2000 字节。k8s 节点上 df -P 会输出上百行超长的
# pod/tmpfs/shm 挂载（单行几百字符），缓冲被截断后表头、真实磁盘行乃至结束标记都会丢，
# 表现为「empty」或「EOF_BEFORE_DATA」。放大缓冲只能治标，配合远端预过滤才治本。
set match_max 4194304

# 调试模式（-v）：把完整会话交互追加到文件，便于排查登录失败；不占用 stdout
if {[info exists env(EXP_DEBUG_LOG)]} {
    if {[string length $env(EXP_DEBUG_LOG)] > 0} {
        log_file -a $env(EXP_DEBUG_LOG)
    }
}

# 远端命令：
# 1) 交给 sh 执行 —— 目标账号登录 shell 若是 csh/tcsh，直接写 $? 会语法报错；
# 2) 远端先过滤虚拟/容器文件系统 —— 把输出从几百 KB 压到几 KB，彻底避开缓冲截断；
#    grep 用 -e 逐个模式，避免在 expect 里嵌套引号；
# 3) 标记不带 $?（管道后 $? 是 grep 的退出码，无参考意义），成败由「有无有效数据行」判定。
spawn ssh -p $port \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR \
    -o ConnectTimeout=$timeout \
    -o NumberOfPasswordPrompts=1 \
    -o ServerAliveInterval=5 \
    $ruser@$host "sh -c 'df -P 2>&1 | grep -v -e containerd -e tmpfs -e devtmpfs -e loop -e udev; echo __DSK_END__'"

expect {
    -re {[Aa]re you sure you want to continue connecting} {
        send -- "yes\r"
        exp_continue
    }
    -re {([Pp]assword|[Pp]assphrase).{0,20}:} {
        send -- "$pass\r"
        exp_continue
    }
    -re {([Pp]ermission denied|[Aa]uthentication failed|[Ii]nvalid password|[Tt]oo many authentication failures|[Pp]assword expired|[Aa]ccount locked|[Tt]his account is currently not available)} {
        # 把服务端原始提示一并带回，用于区分「密码错」与「服务端禁止密码登录」
        set tail ""
        if {[info exists expect_out(buffer)]} { set tail $expect_out(buffer) }
        regsub -all {[\r\n]+} $tail " " tail
        set tail [string trim $tail]
        if {[string length $tail] > 160} { set tail "...[string range $tail end-160 end]" }
        puts stderr "AUTH_FAILED|$tail"
        exit 2
    }
    -re {([Cc]onnection refused|[Cc]onnection timed out|[Oo]peration timed out|[Nn]o route to host|[Cc]ould not resolve hostname|[Cc]onnection .{0,40}closed|[Cc]onnection reset|[Bb]roken pipe)} {
        set tail ""
        if {[info exists expect_out(buffer)]} { set tail $expect_out(buffer) }
        regsub -all {[\r\n]+} $tail " " tail
        if {[string length $tail] > 160} { set tail "...[string range $tail end-160 end]" }
        puts stderr "CONNECT_FAILED|$tail"
        exit 4
    }
    -re {__DSK_END__} {
        set out $expect_out(buffer)
        regsub -all {__DSK_END__[0-9]*} $out "" out
        # pty 输出的行尾是 \r\n，必须去掉 \r：否则 \r 会流入告警行，被终端当作回车
        # 把光标拉回行首覆盖打印，表现为「!!! Usage: 84%sholdAlarm｜Node：…」这类错乱
        regsub -all {\r} $out "" out
        puts -nonewline $out
        exit 0
    }
    timeout {
        set tail ""
        if {[info exists expect_out(buffer)]} { set tail $expect_out(buffer) }
        regsub -all {[\r\n]+} $tail " " tail
        if {[string length $tail] > 160} { set tail "...[string range $tail end-160 end]" }
        puts stderr "TIMEOUT_${timeout}s|$tail"
        exit 3
    }
    eof {
        # 会话提前结束：把已收到的内容带回去，这是判断远端 shell 异常的关键线索
        set tail ""
        if {[info exists expect_out(buffer)]} { set tail $expect_out(buffer) }
        regsub -all {[\r\n]+} $tail " | " tail
        set tail [string trim $tail]
        if {[string length $tail] > 220} { set tail "...[string range $tail end-220 end]" }
        puts stderr "EOF_BEFORE_DATA|$tail"
        exit 6
    }
}
EXP_EOF

# ---------- 节点清单 ----------
NODE_LIST=(
"10.11.144.70 pr-web01"
"10.11.144.71 pr-web02"
"10.11.144.72 pr-ignite01"
"10.11.144.73 pr-ignite02"
"10.11.144.74 pr-ignite03"
"10.11.144.80 pr-k8m01"
"10.11.144.81 pr-k8m02"
"10.11.144.82 pr-k8m03"
"10.11.144.85 pr-k8s01"
"10.11.144.86 pr-k8s02"
"10.11.144.87 pr-k8s03"
"10.11.144.88 pr-k8s04"
"10.11.144.89 pr-k8s05"
"10.11.144.90 pr-k8s06"
"10.11.144.91 pr-k8s07"
"10.11.144.92 pr-k8s08"
"10.11.144.93 pr-k8s09"
"10.11.144.94 pr-k8s10"
"10.11.144.95 pr-k8s11"
"10.11.144.96 pr-k8s12"
"10.11.144.97 pr-k8s13"
"10.11.144.98 pr-k8s14"
"10.11.144.99 pr-k8s15"
"10.11.144.100 pr-k8s16"
"10.11.144.101 pr-k8s17"
"10.11.144.102 pr-k8s18"
"10.11.144.103 pr-k8s19"
"10.11.144.104 pr-k8s20"
"10.11.144.107 pr-k8p01"
"10.11.144.108 pr-k8p02"
"10.11.144.109 pr-k8p03"
"10.11.144.111 pr-db-com-a"
"10.11.144.112 pr-db-com-b"
"10.11.144.114 pr-db-csa-a"
"10.11.144.115 pr-db-csa-b"
"10.11.144.117 pr-db-plt-a"
"10.11.144.118 pr-db-plt-b"
"10.11.144.120 pr-db-smc-a"
"10.11.144.121 pr-db-smc-b"
"10.11.144.123 pr-db-his-a"
"10.11.144.124 pr-db-his-b"
)

TOTAL=0; OK=0; FAIL=0; ALARM=0
FAILED_NODES=()

echo "===== 磁盘检查开始时间：$(date '+%Y-%m-%d %H:%M:%S')，登录用户：${RUSER}，Alarm Threshold：${WARN_THRESHOLD}% =====" | tee "$LOG_FILE"
echo "===== 登录方式：expect 密码认证，单节点超时：${CONN_TIMEOUT}s =====" | tee -a "$LOG_FILE"

for node in "${NODE_LIST[@]}"; do
    ip=$(echo "$node" | awk '{print $1}')
    hostname=$(echo "$node" | awk '{print $2}')
    TOTAL=$((TOTAL + 1))

    err_file=$(mktemp /tmp/.checkDiskUsage_err.XXXXXX)

    # 调试日志按节点分节，便于逐台对照
    if [ "$DEBUG" -eq 1 ]; then
        printf '\n########## %s (%s) %s ##########\n' "$hostname" "$ip" "$(date '+%Y-%m-%d %H:%M:%S')" >> "$DEBUG_LOG"
    fi

    disk_data=$(EXP_HOST="$ip" \
                EXP_PORT="$SSH_PORT" \
                EXP_USER="$RUSER" \
                EXP_PASS="$RPASS" \
                EXP_TIMEOUT="$CONN_TIMEOUT" \
                EXP_DEBUG_LOG="$DEBUG_LOG" \
                expect -f "$EXP_SCRIPT" 2>"$err_file")
    rc=$?

    if [ $rc -ne 0 ]; then
        reason=$(tr -d '\r' < "$err_file" | grep -v '^[[:space:]]*$' | tail -n 1)

        # expect 侧把服务端原始提示带在 AUTH_FAILED| 之后，拆出来单独展示
        raw=""
        case "$reason" in
            *\|*) raw="${reason#*|}"; reason="${reason%%|*}" ;;
        esac

        case "$rc" in
            2) desc="认证失败" ;;
            3) desc="登录超时（${CONN_TIMEOUT}s）" ;;
            4) desc="网络不可达/连接被拒" ;;
            5) desc="远端 df 命令返回非零" ;;
            6) desc="会话提前结束，未取到数据" ;;
            *) desc="未知错误" ;;
        esac

        detail=""
        if [ -n "$raw" ]; then
            detail="，服务端回显：${raw}"
        elif [ -n "$reason" ]; then
            detail="，标记：${reason}"
        fi

        err_msg=">>> 节点 $hostname($ip) 检查失败（exit=$rc，${desc}${detail}），已跳过"
        echo "$err_msg" | tee -a "$LOG_FILE" >&2
        FAIL=$((FAIL + 1))
        FAILED_NODES+=("$hostname($ip)[$desc]")

        # 调试模式下把 expect 的完整 stderr 打出来，不做截断
        if [ "$DEBUG" -eq 1 ] && [ -s "$err_file" ]; then
            echo "    [debug] $hostname($ip) stderr:" >&2
            sed 's/^/    [debug] /' "$err_file" >&2
        fi
        rm -f "$err_file"
        continue
    fi
    rm -f "$err_file"

    # 去掉残留回车（兜底：expect 侧已清一次），再保留原始输出用于空数据诊断
    disk_data=$(printf '%s' "$disk_data" | tr -d '\r')
    raw_disk="$disk_data"
    disk_data=$(printf '%s\n' "$disk_data" | grep -vE 'containerd|tmpfs|devtmpfs|loop|udev')

    if ! printf '%s\n' "$disk_data" | tail -n +2 | grep -q '[^[:space:]]'; then
        echo ">>> 节点 $hostname($ip) 登录成功但无有效磁盘行（表头之外为空），已跳过" | tee -a "$LOG_FILE" >&2
        raw_head=$(printf '%s' "$raw_disk" | tr -d '\r' | grep -v '^[[:space:]]*$' | head -n 3 | tr '\n' ' ')
        if [ -n "$raw_head" ]; then
            echo "    [原始输出] ${raw_head}" | tee -a "$LOG_FILE" >&2
        else
            echo "    [原始输出] 远端无任何 stdout（可能是 nologin/false shell 或 ForceCommand）" | tee -a "$LOG_FILE" >&2
        fi
        FAIL=$((FAIL + 1))
        FAILED_NODES+=("$hostname($ip)[empty]")
        continue
    fi

    # 原始数据落日志
    {
        echo "----- Node: $hostname($ip) | $(date '+%Y-%m-%d %H:%M:%S') -----"
        echo "$disk_data"
    } >> "$LOG_FILE"

    # 解析分区，仅超阈值内容输出到控制台（用 awk 解析，避免进程替换等 bash 专属语法）
    alert_out=$(printf '%s\n' "$disk_data" | awk -v th="$WARN_THRESHOLD" -v node="$hostname($ip)" '
        NR > 1 {
            pct = $5
            sub(/%$/, "", pct)
            if (pct ~ /^[0-9]+$/ && pct + 0 > th + 0)
                printf " !!!DiskThresholdAlarm｜Node：%s｜Filesystem：%s｜Mount：%s｜Usage：%s\n", node, $1, $6, $5
        }')

    if [ -n "$alert_out" ]; then
        printf '%s\n' "$alert_out" | tee -a "$LOG_FILE"
        ALARM=$((ALARM + $(printf '%s\n' "$alert_out" | wc -l)))
    fi

    OK=$((OK + 1))
done

printf '\n===== 磁盘检查结束时间：%s =====\n' "$(date '+%Y-%m-%d %H:%M:%S')" | tee -a "$LOG_FILE"
echo "===== 汇总：节点总数 ${TOTAL} ｜ 成功 ${OK} ｜ 失败 ${FAIL} ｜ 超阈值告警 ${ALARM} ｜ 日志 ${LOG_FILE} =====" | tee -a "$LOG_FILE"

if [ ${#FAILED_NODES[@]} -gt 0 ]; then
    echo "----- 失败节点清单 -----" | tee -a "$LOG_FILE"
    printf ' - %s\n' "${FAILED_NODES[@]}" | tee -a "$LOG_FILE"
fi

# 有失败节点或存在超阈值分区时返回非 0，便于监控系统捕获
[ $FAIL -gt 0 ] && exit 2
[ $ALARM -gt 0 ] && exit 1
exit 0

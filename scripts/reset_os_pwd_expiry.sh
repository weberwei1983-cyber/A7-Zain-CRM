#!/bin/bash
# =============================================================================
# reset_os_pwd_expiry.sh   v1.3.1   2026-11-29
#
# 用途：批量重置 OS 账号「密码有效期」计时器到今天，用于清除网管
#       "OS User Password Expires" 告警（Alarm ID 60210003）。
#
# 唯一写操作：sudo -n chage -d <TODAY> <user>
#   * 只改 /etc/shadow 第 3 字段 (last password change) —— 计时器归零重新计数
#   * 不改第 2 字段 (密码哈希)          —— 不动密码
#   * 不改 -M/-m/-W/-I 等策略字段        —— 不降基线
#   * 不读不写 /etc/login.defs、/etc/pam.d/*、pwquality.conf
#   * 绝不使用 chage -d 0 / passwd -e   —— 那是"强制下次登录改密"，性质完全不同
#
# 权限模型（A7 PR 环境实测，2026-11-29）：
#   本环境 root 远程登录被限制，bservice 无法直连其他机器的 root。
#   实际可用链路： pr-k8s01 bservice --ssh(密码)--> 目标机 bservice --sudo -n--> root
#   已实测目标机 bservice 具备免密 sudo（NOPASSWD），sudo chage 可直接生效。
#   → 本脚本以 bservice 登录，所有需 root 的动作统一走 sudo -n；
#     若登录账号本身就是 root，自动不使用 sudo。
#
# 数据来源：CurrentAlarms20261129145718617_major.xlsx
#           列 Location Info（格式 Hostname=xxx, Host Ip=x.x.x.x, User=xxx）
#           筛选 Name="OS User Password Expires" → 124 条 / 41 台 / 4 个账号
#
# 连通方式：一律用清单里的 **Host Ip** 直连，不做任何主机名解析
#           本环境主机名解析不可靠；hostname 只进日志和交叉校验，
#           远端 hostname 与清单不符时只告警，不影响判定与动作
#
# 执行位置：10.11.139.85（pr-k8s01），bservice 用户
#
# 用法：
#   ./reset_os_pwd_expiry.sh --list
#   ./reset_os_pwd_expiry.sh --status                          # 只读：列出全部主机/账号当前有效期与剩余天数
#   ./reset_os_pwd_expiry.sh --status --host CSApp-pr-web01    # 只看单台
#   ./reset_os_pwd_expiry.sh --probe --host CSApp-pr-web01     # 只验 ssh + sudo，不改任何东西
#   ./reset_os_pwd_expiry.sh                                   # 全量 dry-run
#   ./reset_os_pwd_expiry.sh --host CSApp-pr-web01 --apply     # 单机试跑
#   ./reset_os_pwd_expiry.sh --apply                           # 全量
#
#   密码走环境变量，别写命令行（会进 history）：
#     export DISK_PASS='xxxxxx'
#   不提供时使用内置默认值（bservice 默认口令，见下方 DEFAULT_SSH_PASS）；
#   口令含 ! @ 等字符，命令行传入务必用单引号，否则交互式 bash 的 history 展开会报错。
#
# 依赖：bash 4+ / expect / ssh / awk / date / base64
# =============================================================================

# ---------- 强制以 bash（非 POSIX 模式）运行 ----------
# 注意：RHEL 的 /bin/sh 就是 bash 的 POSIX 模式，BASH_VERSION 依然有值，
# 所以不能只判 BASH_VERSION；POSIX 模式下进程替换 <(...) 会被判语法错误。
if [ -z "${BASH_VERSION:-}" ]; then
    if command -v bash >/dev/null 2>&1; then
        exec bash "$0" "$@"
    fi
    echo "错误：本脚本依赖 bash，未找到 bash" >&2
    exit 1
fi
if [ "$(set -o 2>/dev/null | awk '$1=="posix"{print $2}')" = "on" ]; then
    if command -v bash >/dev/null 2>&1; then
        exec bash "$0" "$@"
    fi
fi

set -uo pipefail

readonly VERSION="1.3.1"
readonly RUN_TS="$(date +%Y%m%d_%H%M%S)"
readonly TODAY="$(date +%F)"
readonly SELF="$(basename "$0")"

# ---------- 默认配置 ----------
# A7 PR 环境 bservice 默认口令（用户 2026-11-29 确认）；可用 OS_PWD / DISK_PASS / -p 覆盖
readonly DEFAULT_SSH_PASS='REPLACE_ME'
DO_APPLY=0
PROBE=0
STATUS=0                 # 1 = 只读巡检：列出所有主机上对应账号的当前密码有效期
RPASS="${OS_PWD:-${DISK_PASS:-$DEFAULT_SSH_PASS}}"
USING_DEFAULT_PASS=0
[[ -z "${OS_PWD:-}${DISK_PASS:-}" ]] && USING_DEFAULT_PASS=1
SSH_USER="bservice"      # 本环境 root 远程登录受限，统一用 bservice 登录 + sudo -n
CONN_TIMEOUT=10          # ssh TCP 连接超时
TCP_TIMEOUT=5            # 前置 TCP 22 探测超时
AUTH_TIMEOUT=20          # 等密码提示的超时；超了说明服务端给的提示我们没识别出来
EXEC_TIMEOUT=120         # 认证通过后，等远端执行完的超时
FAILFAST=3               # 连续失败多少台即中止（0 = 不中止）
NO_TCP_CHECK=0           # 1 = 跳过前置 TCP 22 探测
SSH_PORT=22
LOG_DIR="${LOG_DIR:-/var/tmp/os_pwd_reset_${RUN_TS}}"
FILTER_HOST=""
FILTER_USER=""
LIST_ONLY=0

# -----------------------------------------------------------------------------
# 清单：来自 Excel 的 Hostname / Host Ip / User（41 台 / 124 组）
# 连通一律用 IP，主机名不参与寻址
# -----------------------------------------------------------------------------
read -r -d '' INVENTORY <<'EOF' || true
CSApp-pr-db-com-a 10.11.144.111 omcsftp,sysomc,uniagent
CSApp-pr-db-com-b 10.11.144.112 omcsftp,sysomc,uniagent
CSApp-pr-db-csa-a 10.11.144.114 omcsftp,sysomc,uniagent
CSApp-pr-db-csa-b 10.11.144.115 omcsftp,sysomc,uniagent
CSApp-pr-db-his-a 10.11.144.123 omcsftp,sysomc,uniagent
CSApp-pr-db-his-b 10.11.144.124 omcsftp,sysomc,uniagent
CSApp-pr-db-plt-a 10.11.144.117 omcsftp,sysomc,uniagent
CSApp-pr-db-plt-b 10.11.144.118 omcsftp,sysomc,uniagent
CSApp-pr-db-smc-a 10.11.144.120 omcsftp,sysomc,uniagent
CSApp-pr-db-smc-b 10.11.144.121 omcsftp,sysomc,uniagent
CSApp-pr-ignite01 10.11.144.72 omcsftp,sysomc,uniagent
CSApp-pr-ignite02 10.11.144.73 omcsftp,sysomc,uniagent
CSApp-pr-ignite03 10.11.144.74 omcsftp,sysomc,uniagent
CSApp-pr-k8m01 10.11.144.80 cservice,omcsftp,sysomc,uniagent
CSApp-pr-k8m02 10.11.144.81 omcsftp,sysomc,uniagent
CSApp-pr-k8m03 10.11.144.82 omcsftp,sysomc,uniagent
CSApp-pr-k8p01 10.11.144.107 omcsftp,sysomc,uniagent
CSApp-pr-k8p02 10.11.144.108 omcsftp,sysomc,uniagent
CSApp-pr-k8p03 10.11.144.109 omcsftp,sysomc,uniagent
CSApp-pr-k8s01 10.11.144.85 omcsftp,sysomc,uniagent
CSApp-pr-k8s02 10.11.144.86 omcsftp,sysomc,uniagent
CSApp-pr-k8s03 10.11.144.87 omcsftp,sysomc,uniagent
CSApp-pr-k8s04 10.11.144.88 omcsftp,sysomc,uniagent
CSApp-pr-k8s05 10.11.144.89 omcsftp,sysomc,uniagent
CSApp-pr-k8s06 10.11.144.90 omcsftp,sysomc,uniagent
CSApp-pr-k8s07 10.11.144.91 omcsftp,sysomc,uniagent
CSApp-pr-k8s08 10.11.144.92 omcsftp,sysomc,uniagent
CSApp-pr-k8s09 10.11.144.93 omcsftp,sysomc,uniagent
CSApp-pr-k8s10 10.11.144.94 omcsftp,sysomc,uniagent
CSApp-pr-k8s11 10.11.144.95 omcsftp,sysomc,uniagent
CSApp-pr-k8s12 10.11.144.96 omcsftp,sysomc,uniagent
CSApp-pr-k8s13 10.11.144.97 omcsftp,sysomc,uniagent
CSApp-pr-k8s14 10.11.144.98 omcsftp,sysomc,uniagent
CSApp-pr-k8s15 10.11.144.99 omcsftp,sysomc,uniagent
CSApp-pr-k8s16 10.11.144.100 omcsftp,sysomc,uniagent
CSApp-pr-k8s17 10.11.144.101 omcsftp,sysomc,uniagent
CSApp-pr-k8s18 10.11.144.102 omcsftp,sysomc,uniagent
CSApp-pr-k8s19 10.11.144.103 omcsftp,sysomc,uniagent
CSApp-pr-k8s20 10.11.144.104 omcsftp,sysomc,uniagent
CSApp-pr-web01 10.11.144.70 omcsftp,sysomc,uniagent
CSApp-pr-web02 10.11.144.71 omcsftp,sysomc,uniagent
EOF

ALLOWED_USERS=" $(awk '{print $3}' <<<"$INVENTORY" | tr ',' '\n' | sort -u | tr '\n' ' ')"

# -----------------------------------------------------------------------------
usage() {
  cat <<U
$SELF v$VERSION —— 批量重置 OS 账号密码有效期计时器

用法: $SELF [选项]

  -p, --password <pw>     登录密码（bservice 的；建议改用环境变量 OS_PWD / DISK_PASS）
                          不传时使用内置默认值 REPLACE_ME
      --ssh-user <u>      远端登录账号，默认 bservice（root 登录受限时勿改）
      --status            只读巡检：列出清单内全部主机/账号的当前密码有效期与剩余天数
                          （别名 --report / --audit；与 --host/--user 可组合缩小范围）
      --probe             只验证 ssh 认证 + sudo 提权，不读不写任何账号（排查首选）
      --apply             实际执行 chage；缺省为 dry-run
      --dry-run           显式 dry-run（默认行为）
      --host <name|ip>    只处理指定主机，可重复或逗号分隔
      --user <u[,u]>      只处理指定账号（必须在清单白名单内）
      --log-dir <dir>     日志目录，默认 /var/tmp/os_pwd_reset_<时间戳>
      --conn-timeout <s>  ssh 连接超时，默认 $CONN_TIMEOUT
      --auth-timeout <s>  等密码提示的超时，默认 $AUTH_TIMEOUT
      --timeout <s>       认证后远端执行超时，默认 $EXEC_TIMEOUT
      --fail-fast <n>     连续失败 n 台即中止，默认 $FAILFAST；0 = 不中止
      --no-tcp-check      跳过前置 TCP 22 探测（网络探测被策略阻断时用）
      --list              只打印清单后退出
  -h, --help              显示本帮助

示例:
  export DISK_PASS='xxxxxx'
  ./$SELF --status                         # 只读：看 41 台 / 124 个账号还剩多少天
  ./$SELF --status --host CSApp-pr-web01   # 只看单台
  ./$SELF --probe --host CSApp-pr-web01    # 先确认能登进去
  ./$SELF --host CSApp-pr-web01            # dry-run
  ./$SELF --host CSApp-pr-web01 --apply    # 单机试跑
  ./$SELF --apply                          # 全量
U
}

while (($#)); do
  case "$1" in
    -p|--password)     RPASS="${2:-}"; USING_DEFAULT_PASS=0; shift ;;
    --ssh-user)        SSH_USER="${2:-}"; shift ;;
    --probe)           PROBE=1; STATUS=0 ;;
    --status|--report|--audit) STATUS=1; PROBE=0; DO_APPLY=0 ;;
    --apply)           DO_APPLY=1 ;;
    --dry-run)         DO_APPLY=0 ;;
    --host)            FILTER_HOST="${FILTER_HOST} ${2:-}"; shift ;;
    --user)            FILTER_USER="${FILTER_USER} ${2:-}"; shift ;;
    --log-dir)         LOG_DIR="${2:-}"; shift ;;
    --conn-timeout)    CONN_TIMEOUT="${2:-}"; shift ;;
    --auth-timeout)    AUTH_TIMEOUT="${2:-}"; shift ;;
    --timeout)         EXEC_TIMEOUT="${2:-}"; shift ;;
    --fail-fast)       FAILFAST="${2:-}"; shift ;;
    --no-tcp-check)    NO_TCP_CHECK=1 ;;
    --list)            LIST_ONLY=1 ;;
    -h|--help)         usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# --status 是纯只读模式，优先级高于 --apply（即使两个都给也不会写系统）
(( STATUS )) && DO_APPLY=0

if (( LIST_ONLY )); then
  awk '{n=split($3,a,","); printf "%-20s %-15s %d 个账号: %s\n",$1,$2,n,$3; t+=n; c++}
       END{printf "\n合计 %d 台主机 / %d 组「主机+账号」\n", c, t}' <<<"$INVENTORY"
  printf '账号白名单:%s\n' "$ALLOWED_USERS"
  exit 0
fi

command -v expect >/dev/null 2>&1 || { echo "错误：本机缺少 expect（yum install -y expect）" >&2; exit 1; }
command -v ssh    >/dev/null 2>&1 || { echo "错误：本机缺少 ssh 客户端" >&2; exit 1; }
[[ -z "$RPASS" ]] && { echo "错误：登录密码为空（-p / OS_PWD / DISK_PASS）" >&2; exit 1; }

if (( PROBE )); then
  echo ">>> 【probe】只验证 ssh 认证 + sudo 提权，不读不写任何账号"
elif (( STATUS )); then
  echo ">>> 【status】只读巡检：采集全部主机/账号的当前密码有效期，不做任何修改"
elif (( DO_APPLY )); then
  echo ">>> 【实际执行】将以 ${SSH_USER} 登录 + sudo -n 写 /etc/shadow 第 3 字段（chage -d $TODAY）"
else
  echo ">>> 【dry-run】只读取现状，不修改任何系统文件"
fi
(( USING_DEFAULT_PASS )) && echo ">>> 提示：使用内置默认口令（bservice 默认值）；长期使用请 export OS_PWD 覆盖"

mkdir -p "$LOG_DIR" || { echo "错误：无法创建日志目录 $LOG_DIR" >&2; exit 1; }
readonly LOG_FILE="${LOG_DIR}/reset.log"
readonly REPORT="${LOG_DIR}/result.psv"
readonly STATUS_PSV="${LOG_DIR}/status.psv"
readonly RUNNER="${LOG_DIR}/.runner.sh"
readonly EXP_SCRIPT="${LOG_DIR}/.ssh.exp"

info()  { printf '%s | %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; }
ok()    { info "OK   $*"; }
warn()  { info "WARN $*"; }
err()   { info "ERR  $*"; }

# 状态 -> 人话
state_label() {
  case "$1" in
    EXPIRED)   echo "已过期    ← 立即处理" ;;
    CRIT)      echo "告警窗内  ← 需重置" ;;
    WARN)      echo "30天内到期" ;;
    OK)        echo "正常" ;;
    NEVER)     echo "无有效期策略(never)" ;;
    FORCE)     echo "上次改密未设置(0)" ;;
    UNKNOWN)   echo "无法判定" ;;
    MISSING)   echo "账号不存在" ;;
    NO_SHADOW) echo "无 shadow 记录" ;;
    *)         echo "$1" ;;
  esac
}

# -----------------------------------------------------------------------------
# 远端执行体：base64 内联投递，不占用 ssh 的 stdin
#   参数：$1=TODAY $2=APPLY $3=HOSTNAME $4=IP  其余=账号
#   权限模型：ssh 以 bservice 登录 → sudo -n 提权到 root 读 shadow / 执行 chage
#             （已是 root 时自动不加 sudo）
#   输出：HOSTINFO|… 与 RES|host|user|status|…，末尾 __PWDEXP_END__ 作为完成标记
#   判定读 /etc/shadow 字段（3=上次改密天数、5=max、8=账号过期），不解析 chage -l
#   第 2 字段（密码哈希）全程不输出，只取首字符判断锁定状态
# -----------------------------------------------------------------------------
RUNNER_B64=""
write_runner() {
  if (( PROBE )); then
    cat >"$RUNNER" <<'PROBE_EOF'
#!/bin/bash
export LC_ALL=C LANG=C
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

if [ "$(id -u)" = "0" ]; then SUDO=""; SUDO_DESC="none(已是 root)"; else SUDO="sudo -n"; SUDO_DESC="sudo -n"; fi

echo "PROBE|ssh_user=$(id -un 2>/dev/null)|host=$(hostname -s 2>/dev/null)|ip=$(hostname -I 2>/dev/null | awk '{print $1}')|date=$(date '+%F %T')"

SUDO_OUT="$($SUDO id -un 2>&1)"; SUDO_RC=$?
if [ $SUDO_RC -eq 0 ]; then
  SH=$($SUDO test -r /etc/shadow && echo readable || echo NO_ACCESS)
  CH=$($SUDO sh -c 'command -v chage' 2>/dev/null || true)
  echo "PROBE|提权=$SUDO_DESC|生效用户=$SUDO_OUT|shadow=$SH|chage=${CH:-MISSING}"
else
  echo "PROBE|提权=$SUDO_DESC|结果=失败|detail=$(printf '%s' "$SUDO_OUT" | tr '\n|' '  ')"
fi
printf '__PWDEXP_END__\n'
PROBE_EOF
  elif (( STATUS )); then
    cat >"$RUNNER" <<'STATUS_EOF'
#!/bin/bash
export LC_ALL=C LANG=C
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

TODAY="${1:-}"; APPLY="${2:-0}"; HOST="${3:-unknown}"; IP="${4:-unknown}"; shift 4

# 只读模式：无论传什么都只读，不写 shadow
if [ "$(id -u)" = "0" ]; then SUDO=""; else SUDO="sudo -n"; fi
TD=$(( $(date -d "$TODAY 12:00" +%s) / 86400 ))

printf 'HOSTINFO|%s|%s|%s|%s|%s\n' "$HOST" "$IP" "$(hostname -s 2>/dev/null || hostname)" "$(date '+%F %T')" "$(id -un 2>/dev/null)"

SUDO_MSG="$($SUDO true 2>&1)"; SUDO_RC=$?
if [ $SUDO_RC -ne 0 ]; then
  printf 'SUDO_FAIL|%s\n' "$(printf '%s' "$SUDO_MSG" | tr '\n|' '  ')"
  printf '__PWDEXP_END__\n'; exit 0
fi
if ! $SUDO test -r /etc/shadow; then echo 'NOSHADOW'; printf '__PWDEXP_END__\n'; exit 0; fi

for U in "$@"; do
  if ! id -u "$U" >/dev/null 2>&1; then
    printf 'ST|%s|%s|MISSING|||||||账号不存在\n' "$HOST" "$U"; continue
  fi

  # 一次取齐：哈希首字符(判锁) | 字段3上次改密 | 字段5最大有效期 | 字段4最小间隔 | 字段6告警天数 | 字段7失效天数
  L="$($SUDO awk -F: -v u="$U" '$1==u{print substr($2,1,1) "|" $3 "|" $5 "|" $4 "|" $6 "|" $7; exit}' /etc/shadow 2>/dev/null)"
  if [ -z "$L" ]; then
    printf 'ST|%s|%s|NO_SHADOW|||||||无 shadow 记录（可能由 LDAP/SSSD 接管）\n' "$HOST" "$U"; continue
  fi

  IFS='|' read -r H1 LAST MAX MIN WARN INACT <<<"$L"

  NOTE=""
  case "$H1" in
    '!'*) NOTE="密码已锁定; " ;;
    '*'*) NOTE="无密码; " ;;
  esac

  if [ -z "$LAST" ]; then
    STATE="UNKNOWN"; LASTD="?"; EXPD="-"; DAYS="-"
  elif [ "$LAST" = "0" ]; then
    STATE="FORCE"; LASTD="0"; EXPD="-"; DAYS="-"
  elif [ -z "$MAX" ] || [ "$MAX" -le 0 ] 2>/dev/null; then
    STATE="NEVER"; LASTD="$(date -u -d "@$(( LAST * 86400 ))" +%F 2>/dev/null)"; EXPD="never"; DAYS="-"
  else
    ED=$(( LAST + MAX )); DAYS=$(( ED - TD ))
    LASTD="$(date -u -d "@$(( LAST * 86400 ))" +%F 2>/dev/null)"
    EXPD="$(date -u -d "@$(( ED * 86400 ))" +%F 2>/dev/null)"
    W="${WARN:-0}"
    if [ "$W" -le 0 ] 2>/dev/null; then W=7; fi
    if [ "$DAYS" -lt 0 ]; then STATE="EXPIRED"
    elif [ "$DAYS" -le "$W" ]; then STATE="CRIT"
    elif [ "$DAYS" -le 30 ]; then STATE="WARN"
    else STATE="OK"; fi
  fi

  printf 'ST|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
    "$HOST" "$U" "$STATE" "$LASTD" "$EXPD" "$DAYS" "${MAX:--}" "${MIN:--}" "${INACT:--}" "$NOTE"
done

printf '__PWDEXP_END__\n'
STATUS_EOF
  else
    cat >"$RUNNER" <<'RUNNER_EOF'
#!/bin/bash
export LC_ALL=C LANG=C
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

TODAY="${1:-}"; APPLY="${2:-0}"; HOST="${3:-unknown}"; IP="${4:-unknown}"; shift 4

# 提权前缀：已是 root 则不需要；否则用 -n，避免卡在 sudo 密码提示上（stdin 已被占用）
if [ "$(id -u)" = "0" ]; then SUDO=""; else SUDO="sudo -n"; fi

d2d() {
  case "${1:-}" in
    '')      echo "?" ;;
    0)       echo "0(未设置/强制改密)" ;;
    -*)      echo "never" ;;
    *[!0-9]*) echo "?" ;;
    *)       date -u -d "@$(( $1 * 86400 ))" +%F 2>/dev/null || echo "?" ;;
  esac
}
expd() {
  if [ -z "${2:-}" ] || [ "$2" -le 0 ] 2>/dev/null; then
    echo never
  elif [ -z "${1:-}" ] || [ "$1" -le 0 ] 2>/dev/null; then
    echo "-"
  else
    date -u -d "@$(( ( $1 + $2 ) * 86400 ))" +%F 2>/dev/null || echo "?"
  fi
}

# 一次提权调用读完整条记录 → LOCK|LAST|MAX|ACC（不含密码哈希本体）
rd() {
  $SUDO awk -F: -v u="$1" '
    $1==u { h=substr($2,1,1)
            if (h=="!") lk="LOCKED"; else if (h=="*") lk="NOPASS"; else lk=""
            print lk "|" $3 "|" $5 "|" $8; exit }' /etc/shadow 2>/dev/null
}

TD=$(( $(date -d "$TODAY 12:00" +%s) / 86400 ))
RH="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo '?')"
printf 'HOSTINFO|%s|%s|%s|%s|%s\n' "$HOST" "$IP" "$RH" "$(date '+%F %T')" "$(id -un 2>/dev/null)"

# 提权预检：失败就整台明确报出来，不要伪装成「账号不存在」
SUDO_MSG="$($SUDO true 2>&1)"; SUDO_RC=$?
if [ $SUDO_RC -ne 0 ]; then
  printf 'SUDO_FAIL|%s\n' "$(printf '%s' "$SUDO_MSG" | tr '\n|' '  ')"
  for U in "$@"; do
    printf 'RES|%s|%s|SUDO_FAIL|||||%s 提权失败（无 NOPASSWD 或未授权 chage）\n' "$HOST" "$U" "${SUDO:-root}"
  done
  printf '__PWDEXP_END__\n'
  exit 0
fi

CHAGE_BIN="$($SUDO sh -c 'command -v chage' 2>/dev/null)"
if [ -z "$CHAGE_BIN" ]; then echo 'NOCHAGE'; printf '__PWDEXP_END__\n'; exit 0; fi
if ! $SUDO test -r /etc/shadow; then echo 'NOSHADOW'; printf '__PWDEXP_END__\n'; exit 0; fi

for U in "$@"; do
  if ! id -u "$U" >/dev/null 2>&1; then
    printf 'RES|%s|%s|USER_MISSING|||||账号不存在\n' "$HOST" "$U"; continue
  fi

  LINE="$(rd "$U")"
  if [ -z "$LINE" ]; then
    printf 'RES|%s|%s|SHADOW_READ_FAIL|||||无 shadow 记录（可能由 LDAP/SSSD 接管）\n' "$HOST" "$U"; continue
  fi
  IFS='|' read -r H_LOCK B_DAYS B_MAX ACC <<<"$LINE"

  B_LAST="$(d2d "$B_DAYS")"
  B_EXP="$(expd "$B_DAYS" "$B_MAX")"

  NOTE=""
  case "$H_LOCK" in
    LOCKED) NOTE="${NOTE}LOCKED; " ;;
    NOPASS) NOTE="${NOTE}NO_PASSWORD; " ;;
  esac
  if [ -n "$ACC" ] && [ "$ACC" -gt 0 ] 2>/dev/null; then
    NOTE="${NOTE}ACCOUNT_EXPIRES=$(d2d "$ACC"); "
  fi

  if [ "$APPLY" != "1" ]; then
    printf 'RES|%s|%s|DRY_RUN|%s|%s|||would: %schage -d %s %s %s\n' \
      "$HOST" "$U" "$B_LAST" "$B_EXP" "${SUDO:+sudo -n }" "$TODAY" "$U" "$NOTE"
    continue
  fi

  if [ "$B_DAYS" = "$TD" ]; then
    printf 'RES|%s|%s|ALREADY_TODAY|%s|%s|%s|%s|%s\n' \
      "$HOST" "$U" "$B_LAST" "$B_EXP" "$B_LAST" "$B_EXP" "已是今天，跳过 ${NOTE}"
    continue
  fi

  # === 唯一写操作 ===
  ERR="$($SUDO chage -d "$TODAY" "$U" 2>&1)"
  ERR="$(printf '%s' "$ERR" | tr '\n|' '  ')"

  LINE="$(rd "$U")"
  IFS='|' read -r _A_LOCK A_DAYS A_MAX A_ACC <<<"$LINE"
  A_LAST="$(d2d "$A_DAYS")"
  A_EXP="$(expd "$A_DAYS" "$A_MAX")"

  if [ -n "$A_DAYS" ]; then
    DIFF=$(( A_DAYS - TD )); [ "$DIFF" -lt 0 ] && DIFF=$(( -DIFF ))
  else
    DIFF=999
  fi

  if [ "$DIFF" -le 1 ]; then
    printf 'RES|%s|%s|RESET_OK|%s|%s|%s|%s|%s%s\n' \
      "$HOST" "$U" "$B_LAST" "$B_EXP" "$A_LAST" "$A_EXP" "$NOTE" "${ERR:+chage输出: $ERR}"
  else
    printf 'RES|%s|%s|VERIFY_FAIL|%s|%s|%s|%s|期望 %s，实际 %s %s\n' \
      "$HOST" "$U" "$B_LAST" "$B_EXP" "$A_LAST" "$A_EXP" "$TODAY" "$A_LAST" "$ERR"
  fi
done

printf '__PWDEXP_END__\n'
RUNNER_EOF
  fi
  chmod 600 "$RUNNER" 2>/dev/null || true
  RUNNER_B64="$(base64 "$RUNNER" | tr -d '\n')"
}

# -----------------------------------------------------------------------------
# expect 登录器
#   * 分级超时：认证阶段 AUTH_TIMEOUT，认证通过后切 EXEC_TIMEOUT
#   * 任何失败都把服务端原始回显带回 stderr，不再「干等 120 秒零输出」
#   * 匹配不到密码提示立刻 dump 缓冲，直接看出服务端到底问了什么
# -----------------------------------------------------------------------------
write_expect() {
  cat >"$EXP_SCRIPT" <<'EXP_EOF'
#!/usr/bin/expect -f
set host  $env(EXP_HOST)
set ruser $env(EXP_USER)
set pass  $env(EXP_PASS)
set b64   $env(EXP_B64)
set args  $env(EXP_ARGS)
set out   $env(EXP_OUT)

log_user 0
if {[string length $out] > 0} { log_file -noappend "$out" }

# expect 默认匹配缓冲仅 2000 字节，banner 一多就会丢内容
set match_max 4194304
set timeout $env(EXP_AUTH_TMO)
set authed 0

proc dump {tag code} {
    global expect_out
    set t ""
    if {[info exists expect_out(buffer)]} { set t $expect_out(buffer) }
    regsub -all {[\r\n]+} $t " | " t
    set t [string trim $t]
    if {[string length $t] > 500} { set t "[string range $t 0 500] ..." }
    puts stderr "$tag|$t"
    exit $code
}

spawn ssh -t -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR \
    -o ConnectTimeout=$env(EXP_CONN) \
    -o NumberOfPasswordPrompts=1 \
    -o ServerAliveInterval=5 \
    -o GSSAPIAuthentication=no \
    $ruser@$host "sh -c 'printf %s $b64 | base64 -d | bash -s -- $args'"

expect {
    -re {[Aa]re you sure you want to continue connecting} {
        send -- "yes\r"
        exp_continue
    }
    -re {([Pp]assword|[Pp]assphrase|[Pp]asscode).{0,30}:} {
        set authed 1
        set timeout $env(EXP_EXEC_TMO)
        send -- "$pass\r"
        exp_continue
    }
    -re {([Pp]ermission denied|[Aa]uthentication failed|[Ii]nvalid password|[Tt]oo many authentication failures|[Pp]assword expired|[Aa]ccount locked|[Nn]o supported authentication methods|[Tt]his account is currently not available)} {
        dump AUTH_FAILED 2
    }
    -re {([Cc]onnection refused|[Cc]onnection timed out|[Oo]peration timed out|[Nn]o route to host|[Cc]ould not resolve hostname|[Cc]onnection reset|[Cc]onnection .{0,30}closed|[Bb]roken pipe|[Nn]etwork is unreachable|[Hh]ost key verification failed)} {
        dump CONNECT_FAILED 4
    }
    -re {__PWDEXP_END__} {
        set o ""
        if {[info exists expect_out(buffer)]} { set o $expect_out(buffer) }
        regsub -all {__PWDEXP_END__[0-9]*} $o "" o
        regsub -all {\r} $o "" o
        puts -nonewline $o
        exit 0
    }
    timeout {
        if {$authed} { dump EXEC_TIMEOUT 3 } else { dump NO_PASSWORD_PROMPT 7 }
    }
    eof {
        if {$authed} { dump EOF_AFTER_AUTH 6 } else { dump EOF_BEFORE_AUTH 5 }
    }
}
EXP_EOF
  chmod 700 "$EXP_SCRIPT" 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# 远端调用：0=成功；非 0 时按退出码给人话，并把服务端原始回显带出来
# -----------------------------------------------------------------------------
EXP_RC=0
run_remote() {  # $1=ip $2=res文件 $3=err文件 $4=原始会话 $5=远端参数
  local ip="$1" res="$2" ef="$3" raw="$4" aargs="$5"
  EXP_HOST="$ip" EXP_USER="$SSH_USER" EXP_PASS="$RPASS" \
  EXP_B64="$RUNNER_B64" EXP_ARGS="$aargs" EXP_OUT="$raw" \
  EXP_CONN="$CONN_TIMEOUT" EXP_AUTH_TMO="$AUTH_TIMEOUT" EXP_EXEC_TMO="$EXEC_TIMEOUT" \
  LC_ALL=C LANG=C \
  expect -f "$EXP_SCRIPT" >"$res" 2>"$ef"
  EXP_RC=$?
  return $EXP_RC
}

explain_rc() {
  case "$1" in
    0) echo "成功" ;;
    2) echo "认证失败（${SSH_USER} 口令错 / 账号被锁 / sshd 限制该账号登录）" ;;
    3) echo "认证后远端无响应（超过 ${EXEC_TIMEOUT}s）" ;;
    4) echo "网络不可达 / 连接被拒 / 主机密钥校验失败" ;;
    5) echo "连接在认证前被关闭（banner 或 sshd 策略拦截）" ;;
    6) echo "会话在认证后异常结束（远端 shell 或命令执行出错）" ;;
    7) echo "未出现可识别的密码提示（服务端用了意料外的认证交互）" ;;
    *) echo "未分类错误" ;;
  esac
}

# 前置 TCP 探测：先把「网络层不通」和「认证层不通」分开，避免把
# 防火墙丢包误判成密码问题，也不用为此烧掉整个认证超时
tcp_ok() {
  (( NO_TCP_CHECK )) && return 0
  timeout "$TCP_TIMEOUT" bash -c "exec 3<>/dev/tcp/$1/$SSH_PORT" 2>/dev/null
}

# 记录一台主机的失败（含失败计数、明细落表、连续失败中止判定）
fail_host() {  # $1=host $2=ip $3=账号列表 $4=status $5=说明
  N_HOST_FAIL=$(( N_HOST_FAIL + 1 )); CONSEC_FAIL=$(( CONSEC_FAIL + 1 ))
  FAILED_HOSTS+=" $1($2)"
  local nu u; nu=$(wc -w <<<"$3"); N_FAIL=$(( N_FAIL + nu ))
  for u in $3; do
    printf '%s|%s|%s|%s|||||%s|%s\n' "$1" "$2" "$u" "$4" "$5" "$RUN_TS" >>"$REPORT"
  done
  if (( FAILFAST > 0 && CONSEC_FAIL >= FAILFAST )); then
    warn "已连续失败 ${CONSEC_FAIL} 台，判定为环境级故障（凭据 / 网络 / sshd 策略），中止剩余主机"
    warn "建议先跑:  ./$SELF --probe --host $1"
    ABORTED=1
  fi
}

# -----------------------------------------------------------------------------
# 主流程
# -----------------------------------------------------------------------------
write_runner
write_expect
if (( STATUS )); then
  printf 'host|ip|user|state|last_change|expires|days_left|max_days|min_days|inactive|note\n' >"$STATUS_PSV"
  : >"$REPORT"
else
  printf 'host|ip|user|status|last_change_before|expires_before|last_change_after|expires_after|message|run_ts\n' >"$REPORT"
fi

info "==== $SELF v$VERSION  apply=$DO_APPLY probe=$PROBE status=$STATUS today=$TODAY ssh_user=$SSH_USER ===="
info "执行机: $(hostname -s 2>/dev/null || hostname) / 用户: $(id -un)"
info "连通方式: 直连清单 Host Ip（不做主机名解析）；登录 ${SSH_USER} → sudo -n 提权"
info "口令来源: $([[ "$USING_DEFAULT_PASS" == "1" ]] && echo '内置默认值' || echo '外部传入(OS_PWD/DISK_PASS/-p)')"
info "超时: TCP探测 ${TCP_TIMEOUT}s / 连接 ${CONN_TIMEOUT}s / 认证 ${AUTH_TIMEOUT}s / 执行 ${EXEC_TIMEOUT}s | 连续失败 ${FAILFAST} 台中止"
info "日志目录: $LOG_DIR"

TOTAL=0; N_RESET=0; N_SKIP=0; N_FAIL=0; N_DRY=0
N_HOST_OK=0; N_HOST_FAIL=0; CONSEC_FAIL=0; ABORTED=0
FAILED_HOSTS=""
declare -A STCOUNT=()
ST_HOSTS=0

if (( STATUS )); then
  info "---- 密码有效期现状（只读采集）----"
  printf '  %-20s %-15s %-9s %-10s %-10s %5s  %s\n' \
    "HOST" "IP" "USER" "LAST-CHG" "EXPIRES" "DAYS" "STATE" | tee -a "$LOG_FILE" >&2
fi

while read -r HOST IP USERS; do
  [[ -z "${HOST:-}" ]] && continue

  if [[ -n "${FILTER_HOST// /}" ]]; then
    hit=0
    for f in ${FILTER_HOST//,/ }; do
      [[ "$f" == "$HOST" || "$f" == "$IP" ]] && hit=1
    done
    (( hit )) || continue
  fi

  ULIST=""
  IFS=',' read -r -a UARR <<<"$USERS"
  for U in "${UARR[@]}"; do
    [[ -z "$U" ]] && continue
    if [[ -n "${FILTER_USER// /}" ]] && [[ ",${FILTER_USER// /}," != *",${U},"* ]]; then continue; fi
    if [[ "$ALLOWED_USERS" != *" $U "* ]]; then
      warn "$HOST $U 不在清单白名单，拒绝处理"; continue
    fi
    ULIST+=" $U"
    (( PROBE )) || TOTAL=$(( TOTAL + 1 ))
  done
  [[ -z "$ULIST" ]] && continue

  RES="$LOG_DIR/.res_${HOST}.txt"
  EF="$LOG_DIR/.err_${HOST}.txt"
  RAW="$LOG_DIR/raw_${HOST}.log"
  : >"$RES"; : >"$EF"

  # 第一层：网络通不通（5 秒内给答案，不烧认证超时）
  if ! tcp_ok "$IP"; then
    err "$HOST($IP) TCP ${SSH_PORT} 不可达（${TCP_TIMEOUT}s 内连不上）—— 网络/防火墙层问题，与密码无关"
    fail_host "$HOST" "$IP" "$ULIST" "NET_UNREACHABLE" "TCP ${SSH_PORT} 连接失败"
    (( ABORTED )) && break
    continue
  fi

  if run_remote "$IP" "$RES" "$EF" "$RAW" "$TODAY $DO_APPLY $HOST $IP$ULIST"; then
    :
  else
    LINE="$(tr -d '\r' <"$EF" | grep -v '^[[:space:]]*$' | tail -1)"
    TAG="${LINE%%|*}"; MSG=""
    [[ "$LINE" == *"|"* ]] && MSG="${LINE#*|}"
    MSG="${MSG//|/ }"; MSG="${MSG:0:300}"

    err "$HOST($IP) 失败: $(explain_rc "$EXP_RC") [expect rc=$EXP_RC tag=${TAG:-none}]"
    [[ -n "$MSG" ]] && info "     服务端回显: $MSG"
    info "     原始会话: $RAW"

    fail_host "$HOST" "$IP" "$ULIST" "HOST_FAIL" "rc=$EXP_RC ${TAG} ${MSG}"
    rm -f "$RES" "$EF"
    (( ABORTED )) && break
    continue
  fi

  CONSEC_FAIL=0

  if ! grep -q '^HOSTINFO|' "$RES" 2>/dev/null; then
    if grep -q 'NOCHAGE' "$RES" 2>/dev/null; then
      err "$HOST($IP) 远端缺少 chage 命令"
      fail_host "$HOST" "$IP" "$ULIST" "NO_CHAGE" "远端缺少 chage"
    elif grep -q 'NOSHADOW' "$RES" 2>/dev/null; then
      err "$HOST($IP) 远端无法读取 /etc/shadow"
      fail_host "$HOST" "$IP" "$ULIST" "NO_SHADOW" "无法读取 /etc/shadow"
    else
      err "$HOST($IP) 未返回有效结果，原始会话: $RAW"
      fail_host "$HOST" "$IP" "$ULIST" "NO_RESULT" "远端未返回有效结果，见 $RAW"
    fi
    rm -f "$RES" "$EF"
    continue
  fi

  if grep -q '^SUDO_FAIL|' "$RES" 2>/dev/null; then
    SM="$(grep -m1 '^SUDO_FAIL|' "$RES" | tr -d '\r' | cut -d'|' -f2- | tr '|' ' ')"
    err "$HOST($IP) 提权失败：${SSH_USER} 无法免密 sudo（$SM）"
    fail_host "$HOST" "$IP" "$ULIST" "SUDO_FAIL" "sudo -n 不可用: $SM"
    rm -f "$RES" "$EF"
    (( ABORTED )) && break
    continue
  fi

  RLINE="$(grep -m1 '^HOSTINFO|' "$RES" | tr -d '\r')"
  RH="$(cut -d'|' -f4 <<<"$RLINE")"
  RINFO="$(cut -d'|' -f4- <<<"$RLINE")"
  # 清单写 CSApp-pr-xxx，实机 hostname 是 pr-xxx；去掉 CSApp- 前缀 + 忽略大小写后再比，
  # 只有真正指错机器才告警（本环境 hostname 不可靠，一律以 IP 为准）
  if [[ -n "$RH" && "$RH" != "?" ]]; then
    NORM_RH="${RH,,}"; NORM_RH="${NORM_RH#csapp-}"
    NORM_EX="${HOST,,}"; NORM_EX="${NORM_EX#csapp-}"
    if [[ "$NORM_RH" != "$NORM_EX" ]]; then
      warn "$HOST($IP) 远端 hostname=$RH 与清单对不上，以 IP 为准，继续处理"
    fi
  fi

  if (( PROBE )); then
    sed -n 's/^PROBE|/     /p' "$RES" | tee -a "$LOG_FILE" >&2
    if grep -q '结果=失败' "$RES" 2>/dev/null; then
      err "$HOST($IP) ssh 认证通过，但 sudo -n 提权失败（该节点未配 NOPASSWD 或未授权 chage）"
      fail_host "$HOST" "$IP" "$ULIST" "SUDO_FAIL" "probe: sudo -n 不可用"
    else
      ok "$HOST($IP) 连通正常 | $RINFO"
      N_HOST_OK=$(( N_HOST_OK + 1 ))
    fi
    rm -f "$RES" "$EF"
    (( ABORTED )) && break
    continue
  fi

  if (( STATUS )); then
    tr -d '\r' <"$RES" >"${RES}.clean" 2>/dev/null
    while IFS='|' read -r _tag s_host s_user s_state s_last s_exp s_days s_max s_min s_inact s_note; do
      [[ "$_tag" != "ST" ]] && continue
      printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$s_host" "$IP" "$s_user" "$s_state" "$s_last" "$s_exp" "$s_days" \
        "$s_max" "$s_min" "$s_inact" "$s_note" >>"$STATUS_PSV"
      STCOUNT["$s_state"]=$(( ${STCOUNT["$s_state"]:-0} + 1 ))
      # 账号不存在/无 shadow 这类，label 本身就是结论，不再重复挂 note
      case "$s_state" in
        MISSING|NO_SHADOW) STXT="${s_note:-$(state_label "$s_state")}"; SNOTE="" ;;
        *)                 STXT="$(state_label "$s_state")"; SNOTE="${s_note:+ [$s_note]}" ;;
      esac
      printf '  %-20s %-15s %-9s %-10s %-10s %5s  %s%s\n' \
        "$s_host" "$IP" "$s_user" "${s_last:--}" "${s_exp:--}" "${s_days:--}" \
        "$STXT" "$SNOTE" | tee -a "$LOG_FILE" >&2
    done <"${RES}.clean"
    rm -f "${RES}.clean"
    ST_HOSTS=$(( ST_HOSTS + 1 ))
    N_HOST_OK=$(( N_HOST_OK + 1 ))
    rm -f "$RES" "$EF"
    continue
  fi

  N_HOST_OK=$(( N_HOST_OK + 1 ))
  HOSTLINE=""
  # 先去掉 pty 产生的 \r（-t 模式输出为 \r\n），用临时文件而非进程替换，
  # 避免被 sh / POSIX 模式判语法错误
  tr -d '\r' <"$RES" >"${RES}.clean" 2>/dev/null
  while IFS='|' read -r _tag r_host r_user r_status r_lb r_eb r_la r_ea r_msg; do
    [[ "$_tag" != "RES" ]] && continue
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
      "$r_host" "$IP" "$r_user" "$r_status" "$r_lb" "$r_eb" "$r_la" "$r_ea" "$r_msg" "$RUN_TS" >>"$REPORT"
    case "$r_status" in
      RESET_OK)      N_RESET=$(( N_RESET + 1 )); HOSTLINE+=" ${r_user}=OK" ;;
      ALREADY_TODAY) N_SKIP=$(( N_SKIP + 1 ));   HOSTLINE+=" ${r_user}=SKIP" ;;
      DRY_RUN)       N_DRY=$(( N_DRY + 1 ));     HOSTLINE+=" ${r_user}[${r_lb}→${r_eb}]" ;;
      *)             N_FAIL=$(( N_FAIL + 1 ));   HOSTLINE+=" ${r_user}=${r_status}" ;;
    esac
  done <"${RES}.clean"
  rm -f "${RES}.clean"

  ok "$HOST($IP) ->$HOSTLINE"
  rm -f "$RES" "$EF"
done <<<"$INVENTORY"

DETAIL=$(( $(wc -l <"$REPORT" 2>/dev/null || echo 1) - 1 ))
CALC=$(( N_RESET + N_SKIP + N_FAIL + N_DRY ))

if (( STATUS )); then
  ST_TOTAL=0
  for k in "${!STCOUNT[@]}"; do ST_TOTAL=$(( ST_TOTAL + ${STCOUNT[$k]} )); done
  NEED=$(( ${STCOUNT[EXPIRED]:-0} + ${STCOUNT[CRIT]:-0} ))

  printf '\n' >&2
  info "================ 密码有效期现状汇总（只读，未做任何修改） ================"
  info "采集范围: 主机 $ST_HOSTS 台（成功 $N_HOST_OK / 失败 $N_HOST_FAIL）/ 账号 $ST_TOTAL 个"
  for k in EXPIRED CRIT WARN OK NEVER FORCE UNKNOWN MISSING NO_SHADOW; do
    v="${STCOUNT[$k]:-0}"
    if (( v > 0 )); then
      printf '  %s：%d 个\n' "$(state_label "$k")" "$v" | tee -a "$LOG_FILE" >&2
    fi
  done
  info "----------------------------------------------------------------------"
  if (( NEED > 0 )); then
    info "需要处理: $NEED 个（已过期 ${STCOUNT[EXPIRED]:-0} + 告警窗内 ${STCOUNT[CRIT]:-0}）"
    info "→ 处置命令: ./$SELF --apply            （全量重置计时器，不动密码、不降基线）"
  else
    info "无需处理：没有账号落入告警窗或已过期"
  fi
  info "明细: $STATUS_PSV"
else
  if (( PROBE )); then
    info "==== probe 完成: 主机 连通=$N_HOST_OK 失败=$N_HOST_FAIL ===="
  else
    info "==== 完成: 主机 成功=$N_HOST_OK 失败=$N_HOST_FAIL | 组合 共=$TOTAL 重置=$N_RESET 跳过=$N_SKIP 失败=$N_FAIL dry-run=$N_DRY ===="
  fi
  if (( ! PROBE )) && (( ! ABORTED )) && (( DETAIL != CALC )); then
    warn "计数自检不一致：明细行=$DETAIL 统计和=$CALC，请人工核对"
  fi
  info "明细: $REPORT"
fi

info "日志: $LOG_FILE"
[[ -n "$FAILED_HOSTS" ]] && warn "失败主机:$FAILED_HOSTS"
(( ABORTED )) && warn "执行已中止，剩余主机未处理"

rm -f "$RUNNER" "$EXP_SCRIPT"

if (( N_FAIL > 0 || N_HOST_FAIL > 0 || ABORTED )); then exit 1; fi
exit 0

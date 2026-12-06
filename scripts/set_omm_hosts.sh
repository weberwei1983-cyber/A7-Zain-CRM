#!/bin/bash
# ==============================================================================
#  set_omm_hosts.sh — Zain CRM DB 集群主机名映射写入 (/etc/hosts)
# ------------------------------------------------------------------------------
#  用途 : 把 10 台 DB 服务器的「IP <-> 主机名」写入各节点 /etc/hosts，
#         之后可直接 ssh pr-db-csa-b，不再依赖 DNS。
#
#  特性 : 标记区块（# >>> omm-ssh-trust >>>），可重复执行不会重复追加；
#         写入前自动备份原文件；写完后用 getent 实测解析结果。
#
#  用法 :
#    ./set_omm_hosts.sh              # 写本机 /etc/hosts 并校验
#    ./set_omm_hosts.sh --all        # 从当前机器推送到全部 10 台
#    ./set_omm_hosts.sh --print      # 只打印区块内容（可手工粘贴）
#    ./set_omm_hosts.sh --check      # 只校验本机解析结果
#    ./set_omm_hosts.sh --text       # 输出纯 "IP 主机名" 清单
#
#  环境变量 :
#    SSH_USER=omm  SSH_PASS=REPLACE_ME  SSH_PORT=22
# ==============================================================================

set -o pipefail

SSH_USER="${SSH_USER:-omm}"
SSH_PASS="${SSH_PASS:?未设置，请通过环境变量或参数提供}"
SSH_PORT="${SSH_PORT:-22}"

MARK_BEGIN="# >>> omm-ssh-trust >>>"
MARK_END="# <<< omm-ssh-trust <<<"

# 主机清单： "主机名 IP"
HOSTS_LIST=(
  "pr-db-com-a  10.11.139.111"
  "pr-db-com-b  10.11.139.112"
  "pr-db-csa-a  10.11.139.114"
  "pr-db-csa-b  10.11.139.115"
  "pr-db-plt-a  10.11.139.117"
  "pr-db-plt-b  10.11.139.118"
  "pr-db-smc-a  10.11.139.120"
  "pr-db-smc-b  10.11.139.121"
  "pr-db-his-a  10.11.139.123"
  "pr-db-his-b  10.11.139.124"
)

if [ -t 1 ]; then
  C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_C=$'\e[36m'; C_D=$'\e[2m'; C_0=$'\e[0m'
else
  C_R=''; C_G=''; C_Y=''; C_C=''; C_D=''; C_0=''
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/set_omm_hosts.XXXXXX" 2>/dev/null || echo /tmp)"
RUNNER="$WORK_DIR/runner.exp"

build_block() {
  printf '%s\n' "$MARK_BEGIN"
  local e
  for e in "${HOSTS_LIST[@]}"; do
    set -- $e
    printf '%-15s %s\n' "$2" "$1"
  done
  printf '%s\n' "$MARK_END"
}

join_names() {
  local e n=""
  for e in "${HOSTS_LIST[@]}"; do set -- $e; n="$n $1"; done
  printf '%s' "${n# }"
}

usage() {
  sed -n '2,20p' "$0" | sed -e 's/^# \{0,1\}//'
}

# ------------------------------ 本机写入 --------------------------------------
write_local() {
  local tmp
  tmp="$WORK_DIR/block"
  build_block > "$tmp"

  echo "${C_C}[1/3]${C_0} 备份 /etc/hosts"
  local bak="/tmp/hosts.bak.$(date +%Y%m%d%H%M%S)"
  if sudo cp -a /etc/hosts "$bak" 2>/dev/null; then
    echo "      -> $bak"
  else
    echo "      ${C_R}备份失败（需要 sudo 权限）${C_0}"; return 1
  fi

  echo "${C_C}[2/3]${C_0} 写入映射区块"
  sudo sed -i "/${MARK_BEGIN}/,/${MARK_END}/d" /etc/hosts || return 1
  sudo sh -c "cat '$tmp' >> /etc/hosts" || return 1
  sudo chmod 644 /etc/hosts 2>/dev/null || true

  echo "${C_C}[3/3]${C_0} 校验解析"
  check_local
}

check_local() {
  local e name ok=0 bad=0 badlist=""
  for e in "${HOSTS_LIST[@]}"; do
    set -- $e
    name=$1
    if getent hosts "$name" >/dev/null 2>&1; then
      ok=$((ok+1))
    else
      bad=$((bad+1)); badlist="$badlist $name"
    fi
  done
  printf '      解析成功 %s / %s\n' "$ok" "${#HOSTS_LIST[@]}"
  if [ "$bad" -eq 0 ]; then
    echo "      ${C_G}全部主机名均可解析${C_0}"
    return 0
  fi
  echo "      ${C_R}未解析:$badlist${C_0}"
  return 1
}

# ------------------------------ 批量推送 --------------------------------------
build_runner() {
  cat > "$RUNNER" <<'EXPECT_EOF'
set timeout $env(EXP_TIMEOUT)
set host  $env(EXP_HOST)
set cmd   $env(EXP_CMD)
set user  $env(EXP_USER)
set pass  $env(EXP_PASS)
set port  $env(EXP_PORT)
set logf  $env(EXP_LOG)

log_user 0
if { $logf ne "/dev/null" } { log_file -noappend $logf }

spawn -noecho ssh -p $port \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR \
    -o ConnectTimeout=15 \
    -o NumberOfPasswordPrompts=1 \
    -o PreferredAuthentications=password,keyboard-interactive \
    -o PubkeyAuthentication=no \
    "$user@$host" $cmd

expect {
    -re "(?i)password:" { send -- "$pass\r"; exp_continue }
    -re "(?i)\(yes/no"  { send -- "yes\r";  exp_continue }
    timeout             { catch { exec kill [exp_pid] }; exit 124 }
    eof                 { }
}

catch wait result
if { [llength $result] >= 4 } { exit [lindex $result 3] }
exit 1
EXPECT_EOF
  chmod 700 "$RUNNER" 2>/dev/null || true
}

run_remote() {
  local ip="$1" body="$2" logf="$3"
  local b64
  b64=$(printf '%s\n' "$body" | base64 | tr -d '\n')
  EXP_HOST="$ip" \
  EXP_CMD="echo $b64 | base64 -d | bash" \
  EXP_USER="$SSH_USER" \
  EXP_PASS="$SSH_PASS" \
  EXP_PORT="$SSH_PORT" \
  EXP_LOG="$logf" \
  EXP_TIMEOUT=60 \
  expect -f "$RUNNER"
}

push_all() {
  command -v expect >/dev/null 2>&1 || {
    echo "${C_R}缺少 expect${C_0}，请先 yum install -y expect"; exit 1
  }
  build_runner

  local b64block names body
  b64block=$(build_block | base64 | tr -d '\n')
  names=$(join_names)

  body=$(cat <<'EOS'
set -u
BLOCK=/tmp/.omm_hosts.$$
printf '%s' '__B64__' | base64 -d > "$BLOCK" || exit 13
cp -a /etc/hosts "/tmp/hosts.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
if printf '%s\n' '__SUDOPASS__' | sudo -S -p '' sh -c \
     "sed -i '/# >>> omm-ssh-trust >>>/,/# <<< omm-ssh-trust <<</d' /etc/hosts; cat $BLOCK >> /etc/hosts; chmod 644 /etc/hosts" 2>/dev/null; then
    rm -f "$BLOCK"
else
    rm -f "$BLOCK"; echo "SUDO_FAILED=1"; exit 21
fi
ok=0; bad=0; badnames=""
for h in __NAMES__; do
    if getent hosts "$h" >/dev/null 2>&1; then
        ok=$((ok+1))
    else
        bad=$((bad+1)); badnames="$badnames $h"
    fi
done
echo "RESOLVE=${ok}/${bad}"
if [ "$bad" -ne 0 ]; then echo "UNRESOLVED=$badnames"; exit 22; fi
exit 0
EOS
)
  body=${body//__B64__/$b64block}
  body=${body//__SUDOPASS__/$SSH_PASS}
  body=${body//__NAMES__/$names}

  local e name ip logf okn=0 bads=""
  echo ""
  echo "目标: ${#HOSTS_LIST[@]} 台    用户: $SSH_USER    端口: $SSH_PORT"
  echo ""
  for e in "${HOSTS_LIST[@]}"; do
    set -- $e
    name=$1; ip=$2
    logf="$WORK_DIR/h_${ip}.log"
    printf '  -> %-14s %-15s ' "$name" "$ip"
    if run_remote "$ip" "$body" "$logf"; then
      r=$(sed -n 's/^RESOLVE=//p' "$logf" | tail -1)
      printf '%sOK%s  解析=%s\n' "$C_G" "$C_0" "${r:-?}"
      okn=$((okn+1))
    else
      rc=$?
      if [ "$rc" -eq 21 ]; then
        printf '%sWARN%s omm 无 sudo 权限或密码不符\n' "$C_Y" "$C_0"
      elif [ "$rc" -eq 22 ]; then
        u=$(sed -n 's/^UNRESOLVED=//p' "$logf" | tail -1)
        printf '%sWARN%s 已写入但未解析:%s\n' "$C_Y" "$C_0" "${u:-?}"
      else
        printf '%sFAIL%s rc=%s\n' "$C_R" "$C_0" "$rc"
      fi
      bads="$bads $name"
    fi
  done

  echo ""
  echo "------------------------------"
  echo " 成功: $okn / ${#HOSTS_LIST[@]} 台"
  [ -n "$bads" ] && echo " 异常:$bads"
  echo "------------------------------"
  [ "$okn" -eq "${#HOSTS_LIST[@]}" ]
}

# ------------------------------ 入口 ------------------------------------------
MODE="local"
case "${1:-}" in
  --all|-a)   MODE="all" ;;
  --print|-p) MODE="print" ;;
  --check|-c) MODE="check" ;;
  --text|-t)  MODE="text" ;;
  --help|-h)  usage; exit 0 ;;
  "")         MODE="local" ;;
  *) echo "未知参数: $1"; usage; exit 2 ;;
esac

case "$MODE" in
  print)
    build_block
    ;;
  text)
    for e in "${HOSTS_LIST[@]}"; do set -- $e; printf '%s %s\n' "$2" "$1"; done
    ;;
  check)
    check_local
    ;;
  local)
    if [ "$(id -u)" -eq 0 ]; then
      echo "${C_Y}[提示]${C_0} 当前为 root，直接写本机 /etc/hosts"
    fi
    write_local
    ;;
  all)
    push_all
    ;;
esac

exit $?

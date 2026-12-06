#!/bin/bash
# =============================================================================
#  trust_bservice_to_nodes.sh
#  bservice@10.11.139.85  ->  5 个 GaussDB 节点（omm 用户）的免密互信建立与验证
#
#  执行位置 : 10.11.139.85，用 bservice 登录后执行（不要用 root/sudo 跑，
#             否则生成的是 root 的密钥，export_wsr.sh 里 ssh 仍会要密码）
#
#  用法
#    ./trust_bservice_to_nodes.sh                 # 建互信 + 验证（推荐）
#    ./trust_bservice_to_nodes.sh --check          # 只验证，不改任何东西
#    ./trust_bservice_to_nodes.sh --password       # 用同一個密码批量推送（需 sshpass）
#    ./trust_bservice_to_nodes.sh --user bservice  # 目标不是 omm 时改这里
#    ./trust_bservice_to_nodes.sh --port 2222      # 非 22 端口
#    ./trust_bservice_to_nodes.sh 10.11.139.111 10.11.139.114   # 只处理指定节点
#
#  默认节点 : 10.11.139.111 10.11.139.114 10.11.139.118
#             10.11.139.120 10.11.139.123
#
#  退出码   : 0 全部就绪 | 1 有节点未就绪
# =============================================================================

# 自举：关联数组 declare -A 是 bash 特性，用 sh 调用会出问题，这里强制换 bash
if [ -z "${BASH_VERSION:-}" ] || [ -o posix ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec env -u POSIXLY_CORRECT "$RB" "$0" "$@"
fi

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

REMOTE_USER="${REMOTE_USER:-omm}"
SSH_PORT="${SSH_PORT:-22}"
KEY_PATH="${KEY_PATH:-$HOME/.ssh/id_rsa}"
CHECK_ONLY=0
USE_SSHPASS=0

DEFAULT_NODES=(10.11.139.111 10.11.139.114 10.11.139.118 10.11.139.120 10.11.139.123)
NODES=()

# ---------------------------------------------------------------------------
# 日志
# ---------------------------------------------------------------------------
log()  { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
ok()   { printf '[%s] [OK]   %s\n' "$(date '+%H:%M:%S')" "$*"; }
warn() { printf '[%s] [WARN] %s\n' "$(date '+%H:%M:%S')" "$*"; }
err()  { printf '[%s] [FAIL] %s\n' "$(date '+%H:%M:%S')" "$*"; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }
die()  { err "$*"; exit 2; }

SSH_OPTS=(-o ConnectTimeout=8 -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR)

# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        --check)    CHECK_ONLY=1; shift ;;
        --password) USE_SSHPASS=1; shift ;;
        --user)     [ $# -ge 2 ] || die "--user 需要一个用户名"; REMOTE_USER="$2"; shift 2 ;;
        --port)     [ $# -ge 2 ] || die "--port 需要一个端口号"; SSH_PORT="$2"; shift 2 ;;
        -h|--help)  awk 'NR>1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next } else { exit } }' "$0"; exit 0 ;;
        -*)         die "未知参数：$1（用 -h 查看用法）" ;;
        *)          NODES+=("$1"); shift ;;
    esac
done
[ ${#NODES[@]} -eq 0 ] && NODES=("${DEFAULT_NODES[@]}")

# ---------------------------------------------------------------------------
# 0. 身份自检：必须是以 bservice 身份跑
# ---------------------------------------------------------------------------
log "=========== 免密互信建立 ==========="
log "本机身份   : $(whoami)@$(hostname)  ($(hostname -I 2>/dev/null | awk '{print $1}'))"
log "目标       : ${REMOTE_USER}@<node>:${SSH_PORT}"
log "密钥       : ${KEY_PATH}"
log "待处理节点 : ${#NODES[@]} 个 -> ${NODES[*]}"

if [ "$(id -u)" = "0" ]; then
    die "当前是 root。请切到 bservice 再跑：su - bservice -c '$0'
       （export_wsr.sh 是以 bservice 身份 ssh 的，root 的密钥对它无效）"
fi
if [ "$(whoami)" != "bservice" ]; then
    warn "当前用户不是 bservice，后续密钥属于 $(whoami)，确认这就是跑 WSR 脚本的账号"
fi

# ---------------------------------------------------------------------------
# 1. 生成密钥（已有则复用，绝不覆盖）
# ---------------------------------------------------------------------------
hr
log "--- 步骤 1：准备密钥 ---"
if [ "$CHECK_ONLY" = "1" ] && [ ! -f "$KEY_PATH" ]; then
    warn "check 模式：本机还没有私钥 ${KEY_PATH}，只做连通性探测，不生成任何密钥"
else
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh" || die "无法创建 $HOME/.ssh"

if [ -f "$KEY_PATH" ]; then
    ok "私钥已存在，直接复用：${KEY_PATH}"
else
    log "未找到私钥，生成 RSA 4096（无口令，自动化必须无口令）..."
    ssh-keygen -t rsa -b 4096 -N "" -C "$(whoami)@$(hostname)-to-gaussdb" -f "$KEY_PATH" >/dev/null 2>&1 \
        || die "ssh-keygen 失败（检查 ~/.ssh 写权限）"
    ok "私钥已生成：${KEY_PATH}"
fi
[ -f "${KEY_PATH}.pub" ] || ssh-keygen -y -f "$KEY_PATH" > "${KEY_PATH}.pub" 2>/dev/null
[ -s "${KEY_PATH}.pub" ] || die "公钥文件缺失或为空：${KEY_PATH}.pub"
chmod 600 "$KEY_PATH"; chmod 644 "${KEY_PATH}.pub"
log "公钥指纹   : $(ssh-keygen -lf "${KEY_PATH}.pub" 2>/dev/null | awk '{print $2, $4}')"
fi

# ---------------------------------------------------------------------------
# 2. 探测当前连通状态（已有的跳过，不重复推送）
# ---------------------------------------------------------------------------
hr
log "--- 步骤 2：探测现状 ---"
declare -A STATE
for ip in "${NODES[@]}"; do
    if ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${REMOTE_USER}@${ip}" true >/dev/null 2>&1; then
        STATE["$ip"]="READY"
        ok "$ip 已免密（跳过）"
    else
        STATE["$ip"]="NEED"
        log "$ip 尚未免密，待处理"
    fi
done

if [ "$CHECK_ONLY" = "1" ]; then
    hr
    log "--check 模式，不做任何变更"
    RDY=0; BAD=0
    for ip in "${NODES[@]}"; do
        if [ "${STATE[$ip]}" = "READY" ]; then RDY=$((RDY+1)); else BAD=$((BAD+1)); fi
    done
    log "就绪 ${RDY} / 未就绪 ${BAD} / 共 ${#NODES[@]}"
    [ "$BAD" -eq 0 ] && exit 0 || exit 1
fi

# ---------------------------------------------------------------------------
# 3. 推送公钥
# ---------------------------------------------------------------------------
hr
log "--- 步骤 3：推送公钥 ---"

# 统一密码模式：读一次密码，用 sshpass 批量推送
if [ "$USE_SSHPASS" = "1" ]; then
    command -v sshpass >/dev/null 2>&1 \
        || die "未安装 sshpass。可改用交互模式（去掉 --password），或先装 sshpass"
    printf '请输入 %s@<node> 的统一密码（输入不回显）: ' "$REMOTE_USER"
    read -rs SSHPASS_PW; echo
    [ -n "$SSHPASS_PW" ] || die "密码为空"
    export SSHPASS="$SSHPASS_PW"
    unset SSHPASS_PW
fi

for ip in "${NODES[@]}"; do
    [ "${STATE[$ip]}" = "READY" ] && continue

    log ">>> ${ip} 推送公钥"

    if command -v ssh-copy-id >/dev/null 2>&1; then
        if [ "$USE_SSHPASS" = "1" ]; then
            sshpass -e ssh-copy-id -o StrictHostKeyChecking=no \
                -i "${KEY_PATH}.pub" -p "$SSH_PORT" "${REMOTE_USER}@${ip}" >/dev/null 2>&1
        else
            # 交互：会提示输入一次目标机密码
            ssh-copy-id -o StrictHostKeyChecking=no \
                -i "${KEY_PATH}.pub" -p "$SSH_PORT" "${REMOTE_USER}@${ip}"
        fi
        RC=$?
    else
        warn "本机没有 ssh-copy-id，改用 cat >> authorized_keys 手工方式"
        PUB_LINE="$(cat "${KEY_PATH}.pub")"
        if [ "$USE_SSHPASS" = "1" ]; then
            sshpass -e ssh -o StrictHostKeyChecking=no -p "$SSH_PORT" "${REMOTE_USER}@${ip}" \
                "umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys;
                 grep -qF '${PUB_LINE}' ~/.ssh/authorized_keys || printf '%s\n' '${PUB_LINE}' >> ~/.ssh/authorized_keys;
                 chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys"
        else
            ssh -o StrictHostKeyChecking=no -p "$SSH_PORT" "${REMOTE_USER}@${ip}" \
                "umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys;
                 grep -qF '${PUB_LINE}' ~/.ssh/authorized_keys || printf '%s\n' '${PUB_LINE}' >> ~/.ssh/authorized_keys;
                 chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys"
        fi
        RC=$?
    fi

    if [ "$RC" -eq 0 ]; then
        ok "${ip} 公钥已推送"
    else
        err "${ip} 推送失败（rc=${RC}）"
        warn "    常见原因：密码错 / sshd 关了密码登录 / 目标机磁盘满 / 家目录不可写"
    fi
done

[ "$USE_SSHPASS" = "1" ] && unset SSHPASS

# ---------------------------------------------------------------------------
# 4. 验证（关键：BatchMode=yes，绝不能有密码提示）
# ---------------------------------------------------------------------------
hr
log "--- 步骤 4：验证免密（BatchMode=yes，任何密码提示都算失败）---"
RDY=0; BAD_LIST=""
for ip in "${NODES[@]}"; do
    OUT="$(ssh "${SSH_OPTS[@]}" -p "$SSH_PORT" "${REMOTE_USER}@${ip}" \
           'printf "ok %s %s" "$(hostname)" "$(command -v zsql >/dev/null 2>&1 && echo zsql-found || echo zsql-MISSING)"' 2>&1)"
    if [ $? -eq 0 ]; then
        ok "${ip}  免密可用  ->  ${OUT}"
        RDY=$((RDY+1))
    else
        err "${ip}  仍不可用  ->  ${OUT%%$'\n'*}"
        BAD_LIST="${BAD_LIST}${ip} "
    fi
done

# ---------------------------------------------------------------------------
# 5. 汇总
# ---------------------------------------------------------------------------
hr
log "=========== 结果 ==========="
log "目标用户 : ${REMOTE_USER}@ 5 节点 : ${SSH_PORT}"
log "就绪     : ${RDY} / ${#NODES[@]}"
[ -n "$BAD_LIST" ] && log "未就绪   : ${BAD_LIST}"

if [ "$RDY" -eq "${#NODES[@]}" ]; then
    ok "全部就绪。下一步验证 WSR 导出链路："
    log "    cd /home/bservice/scripts"
    log "    ./export_wsr.sh --list ${NODES[0]} 5        # 能列出快照 = 链路通"
    exit 0
else
    err "存在未就绪节点，按下面顺序排查："
    log "    1) 手工试：ssh -v ${REMOTE_USER}@${BAD_LIST%% *}"
    log "    2) 目标机权限：ls -ld ~ ~/.ssh ~/.ssh/authorized_keys   （须为 700/700/600，家目录不能 group/other 可写）"
    log "    3) 目标机 sshd：grep -Ei 'PasswordAuthentication|PubkeyAuthentication|AuthorizedKeysFile' /etc/ssh/sshd_config"
    log "    4) 若 sshd 已禁用密码登录：只能由管理员在目标机手工追加 ${KEY_PATH}.pub 的内容"
    log "    5) SELinux（RHEL/CentOS 才会有）：restorecon -R -v ~/.ssh"
    exit 1
fi

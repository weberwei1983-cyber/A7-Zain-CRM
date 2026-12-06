#!/bin/bash
# ==============================================================================
#  diag_ssh_trust.sh —— omm 互信链路诊断（只读，不修改任何配置）
# ------------------------------------------------------------------------------
#  用途：定位 omm_ssh_trust.sh 中「连接成功但会话零输出」的原因。
#        重点验证远端登录 shell（tcsh）对复合管道命令的解析行为。
#
#  用法：chmod +x diag_ssh_trust.sh && ./diag_ssh_trust.sh
#        全部输出直接贴回即可。
# ==============================================================================

TARGET="${TARGET:-10.11.139.111}"      # 选一台已有免密的节点做实验
TARGET_NAME="${TARGET_NAME:-pr-db-com-a}"
SSH_USER="${SSH_USER:-omm}"
SSH_PASS="${SSH_PASS:?未设置，请通过环境变量或参数提供}"

SSHOPT="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10"

hr() { printf '\n=============== %s ===============\n' "$1"; }

hr "1. 环境信息"
echo "主机名      : $(hostname -s 2>/dev/null || hostname)"
echo "登录用户    : $(id -un)"
echo "ssh 版本    : $(ssh -V 2>&1)"
echo "expect 版本 : $(expect -v 2>&1 || echo '未安装')"
echo "系统        : $(cat /etc/redhat-release 2>/dev/null || cat /etc/os-release 2>/dev/null | head -1)"
echo "omm 的 shell: $(getent passwd "$SSH_USER" | cut -d: -f7)"
echo "本机 IP     : $(hostname -I 2>/dev/null)"

hr "2. 上一次脚本运行的临时目录"
D=$(ls -td /tmp/omm_ssh_trust.* 2>/dev/null | head -1)
if [ -n "$D" ]; then
    echo "目录: $D"
    ls -la "$D" 2>/dev/null
else
    echo "未找到 /tmp/omm_ssh_trust.* 目录"
fi

hr "3. 会话日志内容（决定性的证据）"
if [ -n "$D" ]; then
    for f in "$D"/init_*.log; do
        [ -f "$f" ] || continue
        sz=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
        echo "--- $f  ($sz 字节) ---"
        cat "$f" 2>/dev/null | head -30
        echo "--- 结束 ---"
        break
    done
fi

hr "4. 生成的 expect runner（检查 spawn 行）"
if [ -n "$D" ] && [ -f "$D/expect_runner.exp" ]; then
    grep -n 'spawn\|EXP_CMD\|log_file\|string length' "$D/expect_runner.exp" 2>/dev/null
else
    echo "未找到 expect_runner.exp"
fi

hr "5. 手工 ssh 简单命令（基线）"
echo "命令: ssh $SSHOPT ${SSH_USER}@${TARGET} hostname"
ssh $SSHOPT -o BatchMode=yes "${SSH_USER}@${TARGET}" hostname 2>&1
echo "rc=$?"

hr "6. 手工 ssh 复合管道命令（关键！验证 tcsh 解析）"
echo "命令: ssh ... 'echo aGVsbG8gZnJvbSByZW1vdGU= | base64 -d'"
echo "期望输出: hello from remote"
ssh $SSHOPT -o BatchMode=yes "${SSH_USER}@${TARGET}" 'echo aGVsbG8gZnJvbSByZW1vdGU= | base64 -d' 2>&1
echo "rc=$?"

hr "7. 手工 ssh 显式 bash 执行同一管道"
echo "命令: ssh ... '/bin/bash -c \"echo ... | base64 -d\"'"
ssh $SSHOPT -o BatchMode=yes "${SSH_USER}@${TARGET}" '/bin/bash -c "echo aGVsbG8gZnJvbSByZW1vdGU= | base64 -d"' 2>&1
echo "rc=$?"

hr "8. expect 最小复现（与脚本同款 ssh 参数）"
expect -c "
set timeout 20
log_user 1
spawn ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 ${SSH_USER}@${TARGET} \"echo aGVsbG8gZnJvbSByZW1vdGU= | base64 -d\"
expect {
    -re \"(?i)password\" { send \"${SSH_PASS}\r\"; exp_continue }
    eof { puts \"\n>>> EOF（会话正常结束）\" }
    timeout { puts \"\n>>> TIMEOUT（20 秒无响应）\" }
}
" 2>&1
echo "rc=$?"

hr "9. expect 直接执行 shell 脚本（不经过管道）"
expect -c "
set timeout 20
log_user 1
spawn ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 ${SSH_USER}@${TARGET} hostname
expect {
    -re \"(?i)password\" { send \"${SSH_PASS}\r\"; exp_continue }
    eof { puts \"\n>>> EOF\" }
    timeout { puts \"\n>>> TIMEOUT\" }
}
" 2>&1
echo "rc=$?"

hr "诊断结束"
echo "请把以上 1-9 节完整输出贴回。"

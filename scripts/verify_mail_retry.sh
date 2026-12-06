#!/usr/bin/env bash
# =============================================================================
#  verify_mail_retry.sh — generateWSRReport.sh 发信重试逻辑自检
#
#  用途：部署新版 generateWSRReport.sh 后，30 秒内确认「失败重试」这段控制流
#        在目标机器上真的按预期工作，且不会碰任何真实报告/真实 SMTP。
#
#  做法：从被测脚本里按标记**原样抽出**第 9 节（发信段），配一个假 SMTP 桩
#        （按预设 rc 序列返回），跑 6 个场景比对「尝试次数 / 最终 rc」。
#        → 测的是脚本里的真实代码，不是另抄一份。
#
#  安全性：全程在 mktemp 临时目录里跑，不读不写 /home/bservice/email，
#          不连接真实 SMTP（EMAIL_SERVER_IP 置空，端口探测自动跳过）。
#
#  用法：
#    ./verify_mail_retry.sh                          # 测同目录的 generateWSRReport.sh
#    ./verify_mail_retry.sh /home/bservice/scripts/generateWSRReport.sh
#
#  退出码：0 全部通过 | 1 有失败项 | 2 被测脚本缺少重试代码（未部署新版）
# =============================================================================
set -uo pipefail

SRC="${1:-$(dirname "$0")/generateWSRReport.sh}"
[ -r "$SRC" ] || { echo "错误：读不到被测脚本：$SRC" >&2; exit 2; }

# --- 确认被测脚本里确实有重试代码 ---------------------------------------------
if ! grep -q 'mail_retryable' "$SRC"; then
    echo "错误：$SRC 里没有发信重试逻辑（mail_retryable 未定义）" >&2
    echo "      说明这个文件还是旧版，请先部署新版再自检。" >&2
    exit 2
fi

T="$(mktemp -d /tmp/verify_mail_retry.XXXXXX)" || { echo "无法创建临时目录" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT

# --- 按标记抽出第 9 节（发信段） -----------------------------------------------
awk '/^# 单次发信：跑一次/{f=1} f{print} /^unset SMTP_LAST_OUT/{if(f)exit}' "$SRC" > "$T/sec9.sh"
if [ ! -s "$T/sec9.sh" ]; then
    echo "错误：没能从 $SRC 抽出第 9 节代码（标记行是否被改动？）" >&2
    exit 2
fi
echo "被测脚本 : $SRC"
echo "抽出代码 : $(wc -l < "$T/sec9.sh" | tr -d ' ') 行"
echo

# --- 假 SMTP 桩：按 rc 序列逐次返回 -------------------------------------------
mkdir -p "$T/bin"
cat > "$T/bin/smtp_send_mail.sh" <<'EOS'
#!/usr/bin/env bash
T="$(cd "$(dirname "$0")/.." && pwd)"
rc="$(head -1 "$T/seq.txt" 2>/dev/null)"
sed -i '1d' "$T/seq.txt" 2>/dev/null
[ -z "$rc" ] && rc=3
printf '%s\n' "$rc" >> "$T/attempts.txt"
echo "[INFO] 收件人(13) : a@x.com;b@y.com"
echo "[INFO] 附件        : /tmp/fake.zip (4.5M)"
echo "[INFO] 结果: 接受 13 / 13，被拒 0"
exit "$rc"
EOS
chmod +x "$T/bin/smtp_send_mail.sh"

# --- 跑一个场景，回显「尝试次数|最终rc|摘要」 ---------------------------------
run_case() { # $1=rc序列  $2=最大重试次数
    printf '%s' "$1" | tr ',' '\n' > "$T/seq.txt"
    : > "$T/attempts.txt"
    : > "$T/run.log"
    (
        set +u
        DO_MAIL=1; DRY_RUN=0
        SMTP_SH="$T/bin/smtp_send_mail.sh"
        WSR_LOG_FILE="$T/run.log"
        LOCAL_DIR="/tmp/fake_task_dir"
        RECP_CNT=13
        EMAIL_SERVER_IP=""            # 置空 -> probe_smtp_port 直接跳过
        EMAIL_SERVER_PORT=25
        MAIL_RETRY_MAX="$2"
        MAIL_RETRY_INTERVAL=1         # 1 秒，测试才跑得快
        LOG_DIR="$T"
        log()  { :; }                 # 静音，只看结果
        info() { :; }
        ok()   { :; }
        warn() { :; }
        err()  { :; }
        die()  { return 2; }
        # shellcheck disable=SC1090
        . "$T/sec9.sh" >/dev/null 2>&1
        printf '%s|%s|%s' "$(wc -l < "$T/attempts.txt" | tr -d ' ')" "${MAIL_RC}" "${MAIL_NOTE:-}"
    )
}

PASS=0; FAIL=0
check() { # $1=用例名 $2=rc序列 $3=最大重试 $4=期望尝试次数 $5=期望最终rc
    local got tries rc note
    got="$(run_case "$2" "$3")"
    tries="${got%%|*}"; rc="${got#*|}"; note="${rc#*|}"; rc="${rc%%|*}"
    if [ "$tries" = "$4" ] && [ "$rc" = "$5" ]; then
        printf '  [PASS] %-28s 尝试 %s 次, rc=%s  %s\n' "$1" "$tries" "$rc" "$note"
        PASS=$((PASS + 1))
    else
        printf '  [FAIL] %-28s 尝试 %s 次(期望 %s), rc=%s(期望 %s)  %s\n' \
               "$1" "$tries" "$4" "$rc" "$5" "$note"
        FAIL=$((FAIL + 1))
    fi
}

echo "--- 场景验证 ---"
check "首发即成功"              "0"         "5" "1" "0"
check "第3次尝试成功"           "3,3,0"     "5" "3" "0"
check "连失败2次后成功(rc=2)"   "2,2,0"     "5" "3" "0"
check "一直失败(上限2次)"       "3,3,3,3,3" "2" "3" "3"
check "不可重试(rc=1)立即返回"  "1,0,0"     "5" "1" "1"
check "关闭重试(max=0)"         "3,3,3"     "0" "1" "3"
check "全部收件人被拒(rc=4)"    "4,4,4"     "2" "3" "4"
echo

echo "--- 结果：通过 ${PASS} / 失败 ${FAIL} ---"
[ "$FAIL" -eq 0 ] || exit 1
echo "发信重试逻辑自检通过。默认策略：失败后 300 秒重试，最多 5 次（共 6 次尝试）。"
exit 0

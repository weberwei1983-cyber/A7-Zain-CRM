#!/bin/bash
# =============================================================================
#  setup_k8s_report_cron.sh — 登记「K8s 错误日志日报」定时任务
#
#  执行位置 : pr-k8s01 (10.11.139.85)，用户 bservice
#  作用     : 在 crontab 中幂等添加/更新一条 generatePRk8sLog.sh 定时任务
#
#  用法
#    ./setup_k8s_report_cron.sh --print      # 只打印一行 crontab 配置，手工粘贴（推荐）
#    ./setup_k8s_report_cron.sh              # 直接安装/更新（默认每天 08:40）
#    ./setup_k8s_report_cron.sh --show       # 只看当前登记情况
#    ./setup_k8s_report_cron.sh --remove     # 移除
#    ./setup_k8s_report_cron.sh -H 9 -M 15   # 改成 09:15
#    ./setup_k8s_report_cron.sh -t 24h       # 采集时间窗（默认 24h）
#
#  为什么默认 -t 24h 而不是脚本内置的 6h：
#    每天只跑一次，6h 只能覆盖 02:40~08:40，中间 18 小时是监控盲区。
#
#  退出码 : 0 成功 | 1 环境问题 | 2 参数错误
# =============================================================================
if [ -z "${BASH_VERSION:-}" ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec "$RB" "$0" "$@"
fi
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

SCRIPT="${SCRIPT:-/home/bservice/scripts/generatePRk8sLog.sh}"
HOUR=8
MIN=40
SINCE="24h"
ACTION="install"
TAG="# k8s-err-daily-report"

### 日报收件人：与《A7 ZAIN CRM WSR 每日自动分析并发信》同一批（13 人）。
### ⚠️ 分号在 crontab 的 command 里是 shell 分隔符，必须用单引号整串包住，否则命令会被截断。
### 脚本自身的默认收件人是 config.env 的 RECP_LIST（weberwei1983@163.com），
### 这里用 -r 覆盖成 13 人，两边互不影响。
RECIPIENTS='duxuan@inspur.com;wangjianye01@inspur.com;liuzhibing01@inspur.com;lisong08@inspur.com;wangjsh06@inspur.com;gongyz@inspur.com;weiyi@inspur.com;yangjianming@inspur.com;yangguang02@inspur.com;jiangzy-ici@inspurworld.com.cn;li.p@inspur.com;yaosh@inspur.com;huang.xl@inspur.com'

usage() { awk 'NR>1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next } else { exit } }' "$0"; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        --show)    ACTION="show"; shift ;;
        --print)   ACTION="print"; shift ;;
        --remove)  ACTION="remove"; shift ;;
        -H|--hour) [ $# -ge 2 ] || exit 2; HOUR="$2"; shift 2 ;;
        -M|--min)  [ $# -ge 2 ] || exit 2; MIN="$2"; shift 2 ;;
        -t|--since) [ $# -ge 2 ] || exit 2; SINCE="$2"; shift 2 ;;
        -s|--script) [ $# -ge 2 ] || exit 2; SCRIPT="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) echo "未知参数：$1" >&2; exit 2 ;;
    esac
done

case "$HOUR" in ''|*[!0-9]*) echo "小时必须是 0-23 的数字" >&2; exit 2 ;; esac
case "$MIN"  in ''|*[!0-9]*) echo "分钟必须是 0-59 的数字" >&2; exit 2 ;; esac
[ "$HOUR" -le 23 ] && [ "$MIN" -le 59 ] || { echo "时间越界" >&2; exit 2; }

### --print 只输出一行文本，不依赖 crontab（本机也能生成，方便拷到服务器）
if [ "$ACTION" = "print" ]; then
    printf '%d %d * * * %s -t %s -r '\''%s'\'' >/dev/null 2>&1 %s\n' \
        "$MIN" "$HOUR" "$SCRIPT" "$SINCE" "$RECIPIENTS" "$TAG"
    exit 0
fi

command -v crontab >/dev/null 2>&1 || { echo "错误：系统无 crontab 命令" >&2; exit 1; }

CUR="$(crontab -l 2>/dev/null || true)"

show_current() {
    if printf '%s\n' "$CUR" | grep -q "generatePRk8sLog.sh"; then
        echo "当前已登记："
        printf '%s\n' "$CUR" | grep "generatePRk8sLog.sh" | sed 's/^/  /'
    else
        echo "当前未登记 generatePRk8sLog.sh 定时任务。"
    fi
}

case "$ACTION" in
    show)
        show_current
        exit 0 ;;
    remove)
        printf '%s\n' "$CUR" | grep -v "generatePRk8sLog.sh" | grep -vF "$TAG" > /tmp/.cron.$$ \
            && crontab /tmp/.cron.$$ && rm -f /tmp/.cron.$$
        echo "已移除 generatePRk8sLog.sh 定时任务。"
        show_current
        exit 0 ;;
esac

# --- install ---
[ -r "$SCRIPT" ] || { echo "错误：脚本不存在或不可读：$SCRIPT" >&2
                      echo "      先把 generatePRk8sLog.sh 传到该路径，或用 -s 指定。" >&2; exit 1; }

# 去掉旧的同名任务，再追加新的（幂等）
NEW="$(printf '%s\n' "$CUR" | grep -v "generatePRk8sLog.sh" | grep -vF "$TAG")"
LINE="$(printf '%d %d * * * %s -t %s -r '\''%s'\'' >/dev/null 2>&1 %s' \
        "$MIN" "$HOUR" "$SCRIPT" "$SINCE" "$RECIPIENTS" "$TAG")"
{
    [ -n "$NEW" ] && printf '%s\n' "$NEW"
    printf '%s\n' "$LINE"
} > /tmp/.cron.$$

if ! crontab /tmp/.cron.$$; then
    rm -f /tmp/.cron.$$
    echo "错误：写入 crontab 失败" >&2
    exit 1
fi
rm -f /tmp/.cron.$$

echo "已登记定时任务（每天 $(printf '%02d:%02d' "$HOUR" "$MIN")，采集窗口 ${SINCE}）："
echo "  $LINE"
echo
echo "说明："
echo "  · 收件人 = cron 里 -r 指定的 13 人（与《A7 ZAIN CRM WSR 每日自动分析并发信》同一批）"
echo "  · 手工执行不带 -r 时，默认发 config.env 的 RECP_LIST（weberwei1983@163.com）"
echo "  · 报告会作为 config.env 中 K8S_REPLY_TO_MSGID 指向的邮件的回复发出"
echo "  · 查看执行日志：ls -t /home/bservice/email/generatePRk8sLog_* | head -3"
exit 0

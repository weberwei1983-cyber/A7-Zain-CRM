#!/usr/bin/env bash
# =============================================================================
# check_email_server.sh  —  检查到现场 SMTP 邮件服务器的连通性/可达性
#
# 对应环境变量:
#   EMAIL_SMTP_SENDMODE = 1
#   EMAIL_SMTP_SERVER   = 10.11.200.212
#   EMAIL_SENDER        = MTN@mtn.com.sy
#   EMAIL_INTERVAL      = (空)
#
# 用法:
#   chmod +x check_email_server.sh
#   ./check_email_server.sh
#   SMTP_HOST=10.11.200.212 SMTP_PORTS="25 587" ./check_email_server.sh
#   RCPT_TO=test@mtn.com.sy ./check_email_server.sh      # 再加一步收件人可接受性探测
#
# 退出码: 0=至少一个端口可连且 SMTP 有正常应答; 1=全部不可达
# =============================================================================
set -uo pipefail

SMTP_HOST="${SMTP_HOST:-${EMAIL_SMTP_SERVER:-10.11.200.212}}"
SENDER="${SENDER:-${EMAIL_SENDER:-MTN@mtn.com.sy}}"
SENDER_DOMAIN="${SENDER#*@}"
SMTP_PORTS="${SMTP_PORTS:-25 587 465 2525}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-5}"
RCPT_TO="${RCPT_TO:-}"

ok()   { printf '\033[32m[OK]\033[0m   %s\n' "$*"; }
fail() { printf '\033[31m[FAIL]\033[0m %s\n' "$*"; }
info() { printf '\033[36m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*"; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

info "目标服务器 : $SMTP_HOST"
info "发件人     : $SENDER  (域: $SENDER_DOMAIN)"
info "检测端口   : $SMTP_PORTS"
info "本机       : $(hostname 2>/dev/null) / $(uname -sr)"
hr

# ---------------------------------------------------------------------------
# 1. ICMP (仅参考)
# ---------------------------------------------------------------------------
if command -v ping >/dev/null 2>&1; then
    if ping -c 2 -W 2 "$SMTP_HOST" >/dev/null 2>&1; then
        ok "ping 通 (ICMP echo reply)"
    else
        warn "ping 不通 —— 很多生产邮件服务器禁 ICMP，不代表 SMTP 不可用"
    fi
else
    warn "系统无 ping 命令，跳过 ICMP"
fi

# ---------------------------------------------------------------------------
# 2. TCP 端口探测
# ---------------------------------------------------------------------------
probe_tcp() {
    local host="$1" port="$2"
    if command -v nc >/dev/null 2>&1; then
        nc -z -w "$CONNECT_TIMEOUT" "$host" "$port" >/dev/null 2>&1
    elif command -v timeout >/dev/null 2>&1; then
        timeout "$CONNECT_TIMEOUT" bash -c "exec 3<>/dev/tcp/$host/$port" 2>/dev/null
    else
        (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null
    fi
}

OPEN_PORTS=()
for p in $SMTP_PORTS; do
    if probe_tcp "$SMTP_HOST" "$p"; then
        ok "TCP $SMTP_HOST:$p 可连接"
        OPEN_PORTS+=("$p")
    else
        fail "TCP $SMTP_HOST:$p 不可达 (防火墙 / 服务未监听 / 端口不对)"
    fi
done

if [ "${#OPEN_PORTS[@]}" -eq 0 ]; then
    hr
    fail "所有端口均不可达 —— 先解决网络层：防火墙策略、安全组、路由、是否同一网段"
    exit 1
fi
hr

# ---------------------------------------------------------------------------
# 3. SMTP 协议握手 (banner + EHLO)
# ---------------------------------------------------------------------------
MYNAME="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo localhost)"

smtp_dialog() {
    local host="$1" port="$2"
    if [ "$port" = "465" ]; then
        # 465 = implicit TLS，必须先用 openssl 建立 TLS 再说话
        if ! command -v openssl >/dev/null 2>&1; then
            warn "无 openssl，跳过 465 的 TLS 握手"
            return 1
        fi
        printf 'EHLO %s\r\nQUIT\r\n' "$MYNAME" | \
            timeout 12 openssl s_client -quiet -connect "$host:$port" -servername "$SENDER_DOMAIN" 2>/dev/null
        return $?
    fi
    # 25 / 587 / 2525 明文起手
    timeout 12 bash -c '
        host="$1"; port="$2"; myname="$3"
        exec 3<>/dev/tcp/"$host"/"$port" || exit 1
        if IFS= read -r -t 6 banner <&3; then printf "%s\n" "$banner"; fi
        printf "EHLO %s\r\n" "$myname" >&3
        while IFS= read -r -t 6 line <&3; do
            printf "%s\n" "$line"
            case "$line" in 250\ *) break;; esac
        done
        printf "QUIT\r\n" >&3
    ' _ "$host" "$port" "$MYNAME" 2>&1
}

SMTP_OK=0
PRIMARY_PORT=""
for p in "${OPEN_PORTS[@]}"; do
    info ">>> SMTP 握手 $SMTP_HOST:$p"
    REPLY="$(smtp_dialog "$SMTP_HOST" "$p")"
    if [ -n "$REPLY" ]; then
        printf '%s\n' "$REPLY" | sed 's/^/       /'
        if printf '%s' "$REPLY" | grep -qE '^(220|250)'; then
            ok "端口 $p 有合法 SMTP 应答 (banner/EHLO 正常)"
            SMTP_OK=1
            [ -z "$PRIMARY_PORT" ] && PRIMARY_PORT="$p"
        else
            warn "端口 $p 能连但应答异常，注意检查是否被中间设备拦截"
        fi
    else
        fail "端口 $p 无任何 SMTP 应答 (连上了但不说话 / TLS 版本不匹配)"
    fi
    hr
done

# ---------------------------------------------------------------------------
# 4. 可选：验证发件域/收件人是否被接受 (不真正发送 DATA)
# ---------------------------------------------------------------------------
if [ -n "$RCPT_TO" ] && [ -n "$PRIMARY_PORT" ]; then
    info ">>> 探测 MAIL FROM / RCPT TO (不发送正文)"
    timeout 15 bash -c '
        host="$1"; port="$2"; myname="$3"; sender="$4"; rcpt="$5"
        if [ "$port" = "465" ]; then
            printf "EHLO %s\r\nMAIL FROM:<%s>\r\nRCPT TO:<%s>\r\nQUIT\r\n" "$myname" "$sender" "$rcpt" \
              | timeout 12 openssl s_client -quiet -connect "$host:$port" 2>/dev/null
        else
            exec 3<>/dev/tcp/"$host"/"$port" || exit 1
            IFS= read -r -t 6 _ <&3
            printf "EHLO %s\r\n" "$myname" >&3
            while IFS= read -r -t 6 line <&3; do
                case "$line" in 250\ *) break;; esac
            done
            printf "MAIL FROM:<%s>\r\n" "$sender" >&3
            IFS= read -r -t 6 r1 <&3; printf "MAIL FROM -> %s\n" "$r1"
            printf "RCPT TO:<%s>\r\n" "$rcpt" >&3
            IFS= read -r -t 6 r2 <&3; printf "RCPT TO   -> %s\n" "$r2"
            printf "QUIT\r\n" >&3
        fi
    ' _ "$SMTP_HOST" "$PRIMARY_PORT" "$MYNAME" "$SENDER" "$RCPT_TO" 2>&1 | sed 's/^/       /'
    hr
fi

# ---------------------------------------------------------------------------
# 5. 可选强化：如果本机有 python3 + smtplib，做一次最真实的登录/发信探测
# ---------------------------------------------------------------------------
if command -v python3 >/dev/null 2>&1; then
    info ">>> python3 smtplib 二次验证 (仅 NOOP + 可选 STARTTLS)"
    python3 - "$SMTP_HOST" "$PRIMARY_PORT" "$SENDER_DOMAIN" <<'PY' 2>&1 | sed 's/^/       /'
import smtplib, ssl, sys
host, port, domain = sys.argv[1], int(sys.argv[2]), sys.argv[3]
try:
    if port == 465:
        s = smtplib.SMTP_SSL(host, port, timeout=10,
                             context=ssl._create_unverified_context())
    else:
        s = smtplib.SMTP(host, port, timeout=10)
    code, msg = s.noop()
    print("NOOP      ->", code, msg.decode(errors="replace"))
    print("EHLO 能力 ->", s.ehlo(domain)[0])
    if port in (587, 25):
        try:
            s.starttls(context=ssl._create_unverified_context())
            print("STARTTLS  -> OK")
        except Exception as e:
            print("STARTTLS  -> 不支持/失败:", e)
    s.quit()
    print("结论: SMTP 服务可用")
except Exception as e:
    print("结论: 失败 ->", type(e).__name__, e)
    sys.exit(1)
PY
    hr
fi

# ---------------------------------------------------------------------------
# 6. 结论
# ---------------------------------------------------------------------------
if [ "$SMTP_OK" -eq 1 ]; then
    ok "连通性检查通过：$SMTP_HOST 的 SMTP 服务可访问"
    info "建议配置: EMAIL_SMTP_SERVER=$SMTP_HOST  EMAIL_SENDER=$SENDER"
    exit 0
else
    fail "端口可连但 SMTP 协议层未通过，请抓包或联系邮件服务器管理员"
    exit 1
fi

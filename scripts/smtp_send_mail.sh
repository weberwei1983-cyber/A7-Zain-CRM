#!/usr/bin/env bash
# =============================================================================
# smtp_send_mail.sh  —  通用 SMTP 发信工具（纯 bash，无 python/curl 依赖）
#
# 特性:
#   * 多收件人（RECP_TO 用分号分隔）
#   * 正文支持 .txt / .html（按扩展名自动选择 Content-Type，UTF-8）
#   * 附件可选（不设置或文件为空则不发附件）
#   * 全程日志落盘（EMAIL_LOGPATH，按天分文件），同时打印到屏幕
#   * 兼容 sh / dash 调用：自动 re-exec 到 bash 以启用 /dev/tcp
#
# 使用:
#   mkdir -p /home/omm/email/log
#   export EMAIL_SERVER_IP=10.11.200.212
#   export EMAIL_SERVER_PORT=25
#   export EMAIL_FROM=MTN@mtn.com.sy
#   export RECP_TO="weiyi@inspur.com;weberwei1983@163.com;187041622@qq.com"
#   export EMAIL_TITLE="welcome join to new CSapp system"
#   export EMAIL_CONTENT=/home/omm/email/email1.html
#   export EMAIL_ATTACHMENT=/home/omm/email/email1.zip
#   export EMAIL_LOGPATH=/home/omm/email/log
#   sh smtp_send_mail.sh
#
# 可选环境变量:
#   EMAIL_CONTENT_TYPE    强制正文类型: text/plain | text/html（默认按扩展名）
#   EMAIL_TIMEOUT         每步等待服务器响应秒数（默认 60）
#   EHLO_NAME             EHLO 时使用的本机名（默认 hostname）
#   EMAIL_LOG_KEEP=1      保留生成的 .eml 报文副本（排障用）
#
# 退出码: 0 成功(至少一个收件人被接受且 DATA 成功)
#         1 参数/环境错误   2 连接失败   3 SMTP 协议失败   4 收件人全部被拒
# =============================================================================

# --- 统一用 bash 运行（sh/dash 下没有 /dev/tcp） ------------------------------
if [ -z "${SMTP_MAIL_BASH_REEXEC:-}" ]; then
    if command -v bash >/dev/null 2>&1; then
        export SMTP_MAIL_BASH_REEXEC=1
        exec bash "$0" "$@"
    fi
fi

set -uo pipefail

# --- 配置（兼容旧变量名） ----------------------------------------------------
SMTP_HOST="${EMAIL_SERVER_IP:-${SMTP_HOST:-}}"
SMTP_PORT="${EMAIL_SERVER_PORT:-${SMTP_PORT:-25}}"
MAIL_FROM="${EMAIL_FROM:-${MAIL_FROM:-}}"
RECP_TO="${RECP_TO:-${MAIL_TO:-}}"
SUBJECT="${EMAIL_TITLE:-${SUBJECT:-}}"
CONTENT_FILE="${EMAIL_CONTENT:-}"
ATTACH="${EMAIL_ATTACHMENT:-}"
LOGPATH="${EMAIL_LOGPATH:-}"
REPLY_TMO="${EMAIL_TIMEOUT:-60}"
EHLO_NAME="${EHLO_NAME:-$(hostname 2>/dev/null || echo localhost)}"
LOG_KEEP="${EMAIL_LOG_KEEP:-0}"
### 回复线程（可选）：指向被回复邮件的 Message-ID，留空则为独立新邮件
IN_REPLY_TO="${EMAIL_IN_REPLY_TO:-}"
REFERENCES="${EMAIL_REFERENCES:-}"
TS="$(date '+%Y%m%d_%H%M%S')"

# --- 日志 --------------------------------------------------------------------
LOGFILE=""
if [ -n "$LOGPATH" ]; then
    if mkdir -p "$LOGPATH" 2>/dev/null; then
        LOGFILE="${LOGPATH%/}/smtp_send_mail_$(date '+%Y%m%d').log"
        : >> "$LOGFILE" 2>/dev/null || { echo "[WARN] 日志文件不可写: $LOGFILE" >&2; LOGFILE=""; }
    else
        echo "[WARN] 无法创建日志目录: $LOGPATH，改输出到屏幕" >&2
    fi
fi

log() {
    _lvl="$1"; shift
    _line="$(date '+%Y-%m-%d %H:%M:%S') [${_lvl}] $*"
    printf '%s\n' "$_line"
    [ -n "$LOGFILE" ] && printf '%s\n' "$_line" >> "$LOGFILE"
}
log_info() { log INFO "$@"; }
log_ok()   { log OK   "$@"; }
log_warn() { log WARN "$@"; }
log_err()  { log FAIL "$@"; }

die() { log_err "$1"; exit "${2:-1}"; }

# --- 参数校验 ----------------------------------------------------------------
log_info "================= 开始发送 ================="
[ -n "$SMTP_HOST" ] || die "EMAIL_SERVER_IP 未设置" 1
[ -n "$MAIL_FROM" ] || die "EMAIL_FROM 未设置" 1
[ -n "$RECP_TO" ]   || die "RECP_TO 未设置" 1
[ -n "$SUBJECT" ] || SUBJECT="(no subject)"
case "$SMTP_PORT" in ''|*[!0-9]*) die "EMAIL_SERVER_PORT 非法: $SMTP_PORT" 1 ;; esac
for c in base64 sed cat tr; do
    command -v "$c" >/dev/null 2>&1 || die "缺少依赖命令: $c" 1
done

# --- 收件人解析（分号分隔，去空、去重） --------------------------------------
TMPD="$(mktemp -d /tmp/smtp_mail.XXXXXX)" || die "无法创建临时目录" 1
trap '[ "$LOG_KEEP" = "1" ] || rm -rf "$TMPD"' EXIT

RCVFILE="$TMPD/receivers.txt"
printf '%s' "$RECP_TO" | tr ';' '\n' | tr -d ' \t\r' | sed '/^$/d' | awk '!seen[$0]++' > "$RCVFILE"
RCV_TOTAL=$(wc -l < "$RCVFILE" | tr -d ' ')
[ "$RCV_TOTAL" -gt 0 ] || die "RECP_TO 解析后为空（检查分号分隔格式）" 1
TO_HDR="$(tr '\n' ',' < "$RCVFILE" | sed 's/,$//' | sed 's/,/, /g')"

# --- 正文 --------------------------------------------------------------------
BODY_TYPE="text/plain"
if [ -n "$CONTENT_FILE" ]; then
    [ -r "$CONTENT_FILE" ] || die "EMAIL_CONTENT 文件不可读: $CONTENT_FILE" 1
    case "$(printf '%s' "${CONTENT_FILE##*.}" | tr 'A-Z' 'a-z')" in
        html|htm) BODY_TYPE="text/html" ;;
        *)        BODY_TYPE="text/plain" ;;
    esac
    [ -n "${EMAIL_CONTENT_TYPE:-}" ] && BODY_TYPE="$EMAIL_CONTENT_TYPE"
    cat "$CONTENT_FILE" > "$TMPD/body.src"
    BODY_DESC="文件 $CONTENT_FILE ($BODY_TYPE)"
else
    [ -n "${BODY:-}" ] || BODY="(this mail has no body)"
    printf '%s' "$BODY" > "$TMPD/body.src"
    BODY_DESC="环境变量 BODY ($BODY_TYPE)"
fi

# --- 附件 --------------------------------------------------------------------
HAS_ATTACH=0
FNAME=""; CTYPE=""
if [ -n "$ATTACH" ]; then
    [ -f "$ATTACH" ] || die "EMAIL_ATTACHMENT 文件不存在: $ATTACH" 1
    [ -r "$ATTACH" ] || die "EMAIL_ATTACHMENT 文件不可读: $ATTACH" 1
    if [ -s "$ATTACH" ]; then
        HAS_ATTACH=1
        FNAME="$(basename "$ATTACH")"
        case "$(printf '%s' "$FNAME" | tr 'A-Z' 'a-z')" in
            *.zip)           CTYPE="application/zip" ;;
            *.tar.gz|*.tgz)  CTYPE="application/gzip" ;;
            *.gz)            CTYPE="application/gzip" ;;
            *.pdf)           CTYPE="application/pdf" ;;
            *.txt|*.log)     CTYPE="text/plain" ;;
            *.csv)           CTYPE="text/csv" ;;
            *.html|*.htm)    CTYPE="text/html" ;;
            *.xls*)          CTYPE="application/vnd.ms-excel" ;;
            *.doc*)          CTYPE="application/msword" ;;
            *)               CTYPE="application/octet-stream" ;;
        esac
    else
        log_warn "EMAIL_ATTACHMENT 是空文件，本次不带附件"
    fi
fi

log_info "SMTP 服务器 : ${SMTP_HOST}:${SMTP_PORT}"
log_info "发件人      : ${MAIL_FROM}"
log_info "收件人(${RCV_TOTAL}) : ${TO_HDR}"
log_info "邮件标题    : ${SUBJECT}"
log_info "正文        : ${BODY_DESC}"
if [ "$HAS_ATTACH" = "1" ]; then
    log_info "附件        : ${ATTACH} ($(ls -lh "$ATTACH" | awk '{print $5}'))"
else
    log_info "附件        : 无"
fi
log_info "日志文件    : ${LOGFILE:-（未启用）}"

# --- 编码工具 ----------------------------------------------------------------
B64_W=0
printf 'x' | base64 -w 0 >/dev/null 2>&1 && B64_W=1

b64_crlf() {   # $1=源文件  输出每行 76 字符、CRLF 结尾的 base64
    if [ "$B64_W" = "1" ]; then
        base64 -w 76 "$1"
    else
        base64 "$1" | fold -w 76
    fi | sed 's/$/\r/'
}

enc_text() {   # 纯可打印 ASCII 原样返回，否则 RFC2047 base64 编码
    if [ -z "$(printf '%s' "$1" | LC_ALL=C tr -d ' -~')" ]; then
        printf '%s' "$1"
    else
        printf '=?UTF-8?B?%s?=' "$(printf '%s' "$1" | base64 | tr -d '\n')"
    fi
}

log_info "编码正文与附件 ..."
b64_crlf "$TMPD/body.src" > "$TMPD/body.b64"
if [ "$HAS_ATTACH" = "1" ]; then
    b64_crlf "$ATTACH" > "$TMPD/att.b64"
    log_ok "附件编码完成: $(ls -lh "$TMPD/att.b64" | awk '{print $5}') (base64)"
fi

# --- 组装 MIME ---------------------------------------------------------------
BOUNDARY="----=_MAIL_${TS}_$$"
SUBJ_HDR="$(enc_text "$SUBJECT")"
MIME="$TMPD/message.eml"

{
    printf 'From: %s\r\n'                "$MAIL_FROM"
    printf 'To: %s\r\n'                  "$TO_HDR"
    printf 'Subject: %s\r\n'             "$SUBJ_HDR"
    printf 'Date: %s\r\n'                "$(date '+%a, %d %b %Y %H:%M:%S %z')"
    printf 'Message-ID: <%s.%s@%s>\r\n'  "$(date +%s)" "$$" "${MAIL_FROM#*@}"
    # 回复线程：调用方用 EMAIL_IN_REPLY_TO 指定被回复邮件的 Message-ID，
    # 收件端（163 / Outlook / Foxmail）据此把本邮件折叠进原会话。
    [ -n "${EMAIL_IN_REPLY_TO:-}" ] && printf 'In-Reply-To: %s\r\n' "$EMAIL_IN_REPLY_TO"
    [ -n "${EMAIL_REFERENCES:-}" ]  && printf 'References: %s\r\n'  "$EMAIL_REFERENCES"
    printf 'X-Mailer: smtp_send_mail.sh\r\n'
    printf 'MIME-Version: 1.0\r\n'
    if [ "$HAS_ATTACH" = "1" ]; then
        printf 'Content-Type: multipart/mixed; boundary="%s"\r\n' "$BOUNDARY"
        printf '\r\n'
        printf 'This is a multi-part message in MIME format.\r\n'
        printf '\r\n--%s\r\n' "$BOUNDARY"
    fi
    printf 'Content-Type: %s; charset=UTF-8\r\n' "$BODY_TYPE"
    printf 'Content-Transfer-Encoding: base64\r\n'
    printf '\r\n'
    cat "$TMPD/body.b64"
    if [ "$HAS_ATTACH" = "1" ]; then
        printf '\r\n--%s\r\n' "$BOUNDARY"
        printf 'Content-Type: %s; name="%s"\r\n' "$CTYPE" "$(enc_text "$FNAME")"
        printf 'Content-Transfer-Encoding: base64\r\n'
        printf 'Content-Disposition: attachment; filename="%s"\r\n' "$(enc_text "$FNAME")"
        printf '\r\n'
        cat "$TMPD/att.b64"
        printf '\r\n--%s--\r\n' "$BOUNDARY"
    else
        printf '\r\n'
    fi
} > "$MIME"

MSIZE=$(wc -c < "$MIME" | tr -d ' ')
log_info "整封邮件大小: $(awk -v s="$MSIZE" 'BEGIN{printf "%.2f MB", s/1048576}') (${MSIZE} bytes)"
[ "$MSIZE" -gt 9961472 ] && log_warn "邮件接近常见 10MB 上限，可能被服务器拒收（550/552）"

# --- SMTP 会话 ---------------------------------------------------------------
RESP_ALL=""; LAST_CODE=""; RESP_FIRST=""

read_resp() {
    local line code ch4
    RESP_ALL=""; LAST_CODE=""; RESP_FIRST=""
    while IFS= read -r -t "$REPLY_TMO" line <&3; do
        line="${line%$'\r'}"
        [ -z "$RESP_FIRST" ] && RESP_FIRST="$line"
        RESP_ALL="${RESP_ALL}${line}"$'\n'
        code="${line:0:3}"
        ch4="${line:3:1}"
        LAST_CODE="$code"
        [ "$ch4" = "-" ] && continue
        break
    done
    [ -n "$LAST_CODE" ]
}
send_cmd() { printf '%s\r\n' "$1" >&3; }

log_info "连接 ${SMTP_HOST}:${SMTP_PORT}（若长时间无响应，多为防火墙 DROP，可 Ctrl+C 中断）..."
if ! exec 3<>"/dev/tcp/${SMTP_HOST}/${SMTP_PORT}" 2>/dev/null; then
    log_err "TCP 连接失败（/dev/tcp 不可用或端口拒绝）"
    exit 2
fi

RCV_OK=0; RCV_BAD=0

if ! read_resp; then
    log_err "连接后未收到任何响应（端口假通 / 中间设备半开连接）"
    exec 3<&- 2>/dev/null; exec 3>&- 2>/dev/null
    exit 3
fi
log_ok "服务端欢迎语: ${RESP_FIRST}"
if [ "$LAST_CODE" != "220" ]; then
    log_err "非 220 响应，服务端拒绝连接"
    exec 3<&- 2>/dev/null; exec 3>&- 2>/dev/null
    exit 3
fi

send_cmd "EHLO ${EHLO_NAME}"; read_resp
log_info "EHLO ${EHLO_NAME} -> ${LAST_CODE}"
if [ "$LAST_CODE" != "250" ]; then
    send_cmd "HELO ${EHLO_NAME}"; read_resp
    log_warn "EHLO 未成功(${LAST_CODE})，回退 HELO -> ${LAST_CODE}"
fi

send_cmd "MAIL FROM:<${MAIL_FROM}>"; read_resp
log_info "MAIL FROM:<${MAIL_FROM}> -> ${LAST_CODE}"
if [ "$LAST_CODE" != "250" ]; then
    log_err "发件人被拒: ${RESP_FIRST}"
    send_cmd "QUIT"; read_resp >/dev/null 2>&1
    exec 3<&- 2>/dev/null; exec 3>&- 2>/dev/null
    exit 3
fi

while IFS= read -r rcpt; do
    [ -n "$rcpt" ] || continue
    send_cmd "RCPT TO:<${rcpt}>"; read_resp
    case "$LAST_CODE" in
        250|251)
            log_ok "RCPT TO:<${rcpt}> -> ${LAST_CODE}"
            RCV_OK=$((RCV_OK + 1))
            ;;
        *)
            log_err "RCPT TO:<${rcpt}> -> ${LAST_CODE} ${RESP_FIRST}"
            RCV_BAD=$((RCV_BAD + 1))
            case "$RESP_FIRST" in
                *550*|*553*|*554*) log_warn "   ^ 多为中继未授权该域（需管理员放开 relay 白名单）" ;;
                *452*|*552*)       log_warn "   ^ 邮箱满或超过服务器单封大小限制" ;;
                *)                 log_warn "   ^ 收件人地址不存在或被策略拦截" ;;
            esac
            ;;
    esac
done < "$RCVFILE"

if [ "$RCV_OK" -eq 0 ]; then
    log_err "全部 ${RCV_TOTAL} 个收件人被拒，终止发送"
    send_cmd "QUIT"; read_resp >/dev/null 2>&1
    exec 3<&- 2>/dev/null; exec 3>&- 2>/dev/null
    exit 4
fi

send_cmd "DATA"; read_resp
if [ "$LAST_CODE" != "354" ]; then
    log_err "DATA 被拒: ${RESP_FIRST}"
    send_cmd "QUIT"; read_resp >/dev/null 2>&1
    exec 3<&- 2>/dev/null; exec 3>&- 2>/dev/null
    exit 3
fi

log_info "DATA -> 354，开始传输 ${MSIZE} 字节 ..."
START_TS=$(date +%s)
if cat "$MIME" >&3; then
    printf '.\r\n' >&3
    if read_resp; then
        COST=$(( $(date +%s) - START_TS ))
        if [ "$LAST_CODE" = "250" ]; then
            log_ok "投递成功: ${RESP_FIRST} (${COST}s)"
            RC=0
        else
            log_err "投递失败: ${RESP_FIRST}"
            RC=3
        fi
    else
        log_err "等待 DATA 结果超时"
        RC=3
    fi
else
    log_err "写入 socket 失败（连接可能被中断）"
    RC=3
fi

send_cmd "QUIT"; read_resp >/dev/null 2>&1
exec 3<&- 2>/dev/null; exec 3>&- 2>/dev/null

if [ "$LOG_KEEP" = "1" ] && [ -n "$LOGPATH" ]; then
    if cp -f "$MIME" "${LOGPATH%/}/message_${TS}.eml" 2>/dev/null; then
        log_info "报文副本: ${LOGPATH%/}/message_${TS}.eml"
    fi
fi

log_info "结果: 接受 ${RCV_OK} / ${RCV_TOTAL}，被拒 ${RCV_BAD}"
if [ "${RC:-3}" -eq 0 ]; then
    log_ok "================= 发送完成 ================="
else
    log_err "================= 发送失败 ================="
fi
exit "${RC:-3}"

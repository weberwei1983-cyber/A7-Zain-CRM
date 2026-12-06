#!/usr/bin/env bash
# =============================================================================
# check_ldaps.sh — LDAPS(636) 服务可用性三层递进检测
#
#   第 1 层 TCP   : 636 端口能否建立连接（区分网络不通 / 端口未监听）
#   第 2 层 TLS   : TLS 握手、协议版本、证书链 / 有效期 / 主机名(IP SAN)
#   第 3 层 LDAP  : 自行构造 LDAPv3 BindRequest(BER)，解析 BindResponse resultCode
#
# 依赖：仅 Linux 基础工具 —— bash4+ / openssl / od / timeout / sed / date
#       不需要 ldapsearch（无需安装 openldap-clients）
#
# 用法:
#   ./check_ldaps.sh                                  # 默认 10.10.89.6:636，匿名探测
#   ./check_ldaps.sh -H 10.10.89.6 -p 636
#   ./check_ldaps.sh -D 'cn=admin,dc=corp,dc=com' -W  # 交互输入密码
#   ./check_ldaps.sh -D 'cn=admin,dc=corp,dc=com' --pw-env LDAP_PW
#   ./check_ldaps.sh --ca /etc/pki/ca-trust/corp-ca.crt   # 严格校验用内网 CA
#   ./check_ldaps.sh --insecure                        # 跳过证书校验（自签环境）
#   ./check_ldaps.sh --no-bind                         # 只测 TCP + TLS
#   ./check_ldaps.sh --sni ldap.corp.com               # 证书按域名校验时指定
#   ./check_ldaps.sh --diag                            # 诊断模式：连通性成因分析
#   ./check_ldaps.sh --diag --diag-ports "636 389 22 80"   # 自定义对比端口
#
# 环境变量覆盖：LDAP_HOST LDAP_PORT LDAP_BIND_DN LDAP_BIND_PW CA_FILE
#               TLS_VERIFY(1/0) CONNECT_TIMEOUT BIND_TIMEOUT WARN_DAYS
#
# 退出码:
#   0 全通   1 TCP 不可达   2 TLS 失败   3 LDAP Bind 失败   4 用法/依赖错误
# =============================================================================
set -uo pipefail

# ---------------------------- 默认参数 ---------------------------------------
HOST="${LDAP_HOST:-10.10.89.6}"
PORT="${LDAP_PORT:-636}"
BIND_DN="${LDAP_BIND_DN:-}"
BIND_PW="${LDAP_BIND_PW:-}"
PW_ENV=""
PROMPT_PW=0
CA_FILE="${CA_FILE:-}"
TLS_VERIFY="${TLS_VERIFY:-1}"          # 1=严格校验  0=跳过
SNI=""
WARN_DAYS="${WARN_DAYS:-30}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-5}"
BIND_TIMEOUT="${BIND_TIMEOUT:-3}"
DO_BIND=1

# 诊断模式参数
DIAG=0
DIAG_PORTS="${DIAG_PORTS:-389 22 80 443}"
DIAG_TIMEOUT="${DIAG_TIMEOUT:-3}"
declare -A PORT_STATE=()
declare -A PORT_MS=()

# ---------------------------- 输出封装 ---------------------------------------
if [ -t 1 ]; then
    C_R='\033[0m'; C_G='\033[32m'; C_Y='\033[33m'; C_E='\033[31m'; C_C='\033[36m'
else
    C_R=''; C_G=''; C_Y=''; C_E=''; C_C=''      # 非终端（cron/重定向）不加颜色
fi
ok()   { printf "${C_G}[ OK ]${C_R}   %s\n" "$*"; }
fail() { printf "${C_E}[FAIL]${C_R}   %s\n" "$*"; }
warn() { printf "${C_Y}[WARN]${C_R}   %s\n" "$*"; }
info() { printf "${C_C}[INFO]${C_R}   %s\n" "$*"; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

usage() { awk 'NR<=2{next} /^# =====/{exit} {sub(/^# ?/,""); print}' "$0"; exit 0; }

# ---------------------------- 参数解析 ---------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        -H|--host)     HOST="${2:-}"; shift 2 ;;
        -p|--port)     PORT="${2:-}"; shift 2 ;;
        -D|--bind-dn)  BIND_DN="${2:-}"; shift 2 ;;
        -W|--prompt)   PROMPT_PW=1; shift ;;
        --pw)          BIND_PW="${2:-}"; shift 2 ;;
        --pw-env)      PW_ENV="${2:-}"; shift 2 ;;
        --ca)          CA_FILE="${2:-}"; shift 2 ;;
        --insecure)    TLS_VERIFY=0; shift ;;
        --sni)         SNI="${2:-}"; shift 2 ;;
        --warn-days)   WARN_DAYS="${2:-}"; shift 2 ;;
        --timeout)     CONNECT_TIMEOUT="${2:-}"; shift 2 ;;
        --no-bind)     DO_BIND=0; shift ;;
        --diag)        DIAG=1; shift ;;
        --diag-ports)  DIAG_PORTS="${2:-}"; shift 2 ;;
        --diag-timeout) DIAG_TIMEOUT="${2:-}"; shift 2 ;;
        -h|--help)     usage ;;
        *) printf '未知参数: %s （-h 查看用法）\n' "$1" >&2; exit 4 ;;
    esac
done

[ -n "$PW_ENV" ] && BIND_PW="${!PW_ENV:-}"
if [ "$PROMPT_PW" = "1" ]; then
    IFS= read -rs -p "LDAP 密码($BIND_DN): " BIND_PW; printf '\n'
fi

# ---------------------------- 依赖检查 ---------------------------------------
for c in openssl od timeout date sed; do
    command -v "$c" >/dev/null 2>&1 || { fail "缺少依赖命令: $c"; exit 4; }
done
[ "$DIAG" = "1" ] && [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] && \
    { fail "--diag 需要 bash 4+（关联数组），当前版本 ${BASH_VERSION}"; exit 4; }
[ -n "$CA_FILE" ] && [ ! -r "$CA_FILE" ] && { fail "CA 文件不可读: $CA_FILE"; exit 4; }
[ "$TLS_VERIFY" = "1" ] && [ -z "$CA_FILE" ] && \
    warn "严格校验未指定 --ca：若对端为自签/内网 CA 证书，第 2 层必然失败（可加 --ca 或 --insecure）"

# ---------------------------- 工具函数 ---------------------------------------
# 毫秒时间戳（兼容不支持 %3N 的 date）
if printf '%s' "$(date +%s%3N 2>/dev/null)" | grep -qE '^[0-9]+$'; then
    ms_now() { date +%s%3N; }
else
    ms_now() { echo $(( $(date +%s) * 1000 )); }
fi
is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
has_ssl_opt() { openssl s_client -help 2>&1 | grep -q -e "$1"; }

# 十六进制串 -> 二进制（写 stdout，可含 NUL 字节）
hex2bin() {
    local h="$1"
    while [ -n "$h" ]; do printf "\\x${h:0:2}"; h="${h:2}"; done
}
# 字符串的十六进制表示（按字节，兼容 UTF-8 DN）
str_hex() { printf '%s' "$1" | od -An -tx1 -v | tr -d ' \n'; }
str_len() { printf '%s' "$1" | wc -c | tr -d ' '; }

# BER 长度字段编码
ber_len() {
    local n="$1"
    if   [ "$n" -lt 128 ]; then printf '%02x' "$n"
    elif [ "$n" -lt 256 ]; then printf '81%02x' "$n"
    else                        printf '82%04x' "$n"
    fi
}

# 解析 LDAPMessage 中的 BindResponse.resultCode，输出十进制值（失败输出空）
# 兼容 BER 长度字段的短格式(1B)与长格式(0x81~0x84 + n 字节)
parse_bind_rc() {
    printf '%s' "$1" | awk '
    function hex2dec(h,   i,v,d) {
        v=0
        for (i=1; i<=length(h); i++) { d=index("0123456789abcdef", substr(h,i,1))-1; v=v*16+d }
        return v
    }
    {
        h=tolower($0); pos=1
        if (substr(h,1,2)!="30") { print ""; exit }
        pos=3
        b=hex2dec(substr(h,pos,2)); pos+=2
        if (b>=128) { nb=b-128; pos+=nb*2 }

        if (substr(h,pos,2)!="02") { print ""; exit }
        pos+=2
        mb=hex2dec(substr(h,pos,2)); pos+=2
        if (mb>=128) { nb=mb-128; mb=hex2dec(substr(h,pos,nb*2)); pos+=nb*2 }
        pos+=mb*2

        if (substr(h,pos,2)!="61") { print ""; exit }
        pos+=2
        bl=hex2dec(substr(h,pos,2)); pos+=2
        if (bl>=128) { nb=bl-128; pos+=nb*2 }

        if (substr(h,pos,4)!="0a01") { print ""; exit }
        print hex2dec(substr(h,pos+4,2))
    }'
}

# 构造 LDAPv3 BindRequest 报文（返回 hex）
#   LDAPMessage ::= SEQ { messageID INTEGER(1), [APPLICATION 0] BindRequest }
#   BindRequest ::= SEQ { version INTEGER(3), name OCTET STRING, [0] simple OCTET STRING }
build_bind_pdu() {
    local dn="$1" pw="$2" dn_field pw_field bind_c outer_c
    dn_field="04$(ber_len "$(str_len "$dn")")$(str_hex "$dn")"
    pw_field="80$(ber_len "$(str_len "$pw")")$(str_hex "$pw")"
    bind_c="020103${dn_field}${pw_field}"
    outer_c="02010160$(ber_len $(( ${#bind_c} / 2 )))${bind_c}"
    printf '30%s%s' "$(ber_len $(( ${#outer_c} / 2 )))" "$outer_c"
}

# TLS 参数组装（第 2、3 层共用）
build_tls_args() {
    TLS_ARGS=(-connect "$HOST:$PORT")
    [ -n "$SNI" ] && TLS_ARGS+=(-servername "$SNI")
    if [ "$TLS_VERIFY" = "1" ]; then
        TLS_ARGS+=(-verify_return_error)
        [ -n "$CA_FILE" ] && TLS_ARGS+=(-CAfile "$CA_FILE")
        if is_ipv4 "$HOST"; then
            has_ssl_opt '-verify_ip' && TLS_ARGS+=(-verify_ip "$HOST")
        else
            has_ssl_opt '-verify_hostname' && TLS_ARGS+=(-verify_hostname "$HOST")
        fi
    fi
}

rc_text() {
    case "$1" in
        0)  echo "success 成功" ;;
        1)  echo "operationsError 操作错误" ;;
        2)  echo "protocolError 协议错误" ;;
        8)  echo "strongerAuthRequired 需更强认证" ;;
        48) echo "inappropriateAuthentication 不接受该认证方式" ;;
        49) echo "invalidCredentials 凭据无效" ;;
        50) echo "insufficientAccessRights 权限不足" ;;
        51) echo "busy 服务繁忙" ;;
        52) echo "unavailable 服务不可用" ;;
        53) echo "unwillingToPerform 服务端拒绝（常见于禁止匿名绑定）" ;;
        65) echo "objectClassViolation" ;;
        *)  echo "other 其他错误" ;;
    esac
}

# =============================================================================
# 诊断模式：连通性成因分析
# =============================================================================
# 探单个端口，输出 "状态 耗时ms"
#   状态: open | refused(RST立即回) | timeout(SYN被丢弃) | noroute(ICMP不可达) | unknown
probe_port() {
    local host="$1" port="$2" to="$3" s e rc out dur
    s=$(ms_now)

    if command -v nc >/dev/null 2>&1; then
        out=$(timeout "$to" nc -zv -w "$to" "$host" "$port" 2>&1); rc=$?
        e=$(ms_now); dur=$((e - s))
        if   [ "$rc" = "0" ]; then echo "open $dur"
        elif printf '%s' "$out" | grep -qi 'refused';          then echo "refused $dur"
        elif printf '%s' "$out" | grep -qiE 'timed? ?out';     then echo "timeout $dur"
        elif printf '%s' "$out" | grep -qi 'no route';         then echo "noroute $dur"
        else echo "unknown $dur"; fi
        return
    fi

    # 无 nc 时用 openssl 的 connect errno 精确判别（111=拒绝 113=不可达 110=超时）
    if command -v openssl >/dev/null 2>&1; then
        out=$(timeout "$to" openssl s_client -connect "${host}:${port}" </dev/null 2>&1); rc=$?
        e=$(ms_now); dur=$((e - s))
        if   printf '%s' "$out" | grep -q 'errno=111'; then echo "refused $dur"; return; fi
        if   printf '%s' "$out" | grep -q 'errno=113'; then echo "noroute $dur"; return; fi
        if   printf '%s' "$out" | grep -q 'errno=110'; then echo "timeout $dur"; return; fi
        if   [ "$rc" = "124" ];                        then echo "timeout $dur"; return; fi
        if   printf '%s' "$out" | grep -qi 'CONNECTED'; then echo "open $dur";    return; fi
        if [ "$dur" -lt 800 ]; then echo "refused $dur"; else echo "timeout $dur"; fi
        return
    fi

    timeout "$to" bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; rc=$?
    e=$(ms_now); dur=$((e - s))
    if   [ "$rc" = "0" ];   then echo "open $dur"
    elif [ "$rc" = "124" ]; then echo "timeout $dur"
    elif [ "$rc" = "1" ];   then
        if [ "$dur" -lt 800 ]; then echo "refused $dur"; else echo "noroute $dur"; fi
    else echo "unknown $dur"; fi
}

stage_diag() {
    local icmp="unknown" ports p st ms tgt others_open=0
    hr
    info "诊断模式：连通性成因分析"
    hr

    # ---- 1. ICMP ----
    if command -v ping >/dev/null 2>&1; then
        if ping -c 2 -W 2 "$HOST" >/dev/null 2>&1; then
            icmp="up"; ok "ICMP  可达（ping 通）"
        else
            icmp="down"; warn "ICMP  不通 —— 部分生产设备禁 ICMP，不能据此判定主机不可达"
        fi
    else
        warn "ICMP  本机无 ping 命令，跳过"
    fi

    # ---- 2. 路由出口 ----
    if command -v ip >/dev/null 2>&1; then
        info "路由  ${HOST} 出口 → $(ip route get "$HOST" 2>&1 | head -1)"
    elif command -v route >/dev/null 2>&1; then
        info "路由  默认网关 → $(route -n 2>/dev/null | awk '$1=="0.0.0.0"{print $2; exit}')"
    fi

    # ---- 3. 多端口对比探测 ----
    ports=$(printf '%s\n' $PORT $DIAG_PORTS | awk 'NF && !s[$0]++')
    info "探测  $(echo $ports | tr ' ' ',')（单端口超时 ${DIAG_TIMEOUT}s）"
    printf '      %-6s %-10s %s\n' "PORT" "STATE" "LATENCY"
    for p in $ports; do
        read -r st ms <<< "$(probe_port "$HOST" "$p" "$DIAG_TIMEOUT")"
        PORT_STATE[$p]="$st"; PORT_MS[$p]="$ms"
        case "$st" in
            open)    printf "      %-6s ${C_G}%-10s${C_R} %sms\n" "$p" "open" "$ms" ;;
            refused) printf "      %-6s ${C_Y}%-10s${C_R} %sms\n" "$p" "refused" "$ms" ;;
            timeout) printf "      %-6s ${C_E}%-10s${C_R} %sms\n" "$p" "timeout" "$ms" ;;
            noroute) printf "      %-6s ${C_E}%-10s${C_R} %sms\n" "$p" "unreach" "$ms" ;;
            *)       printf "      %-6s %-10s %sms\n" "$p" "unknown" "$ms" ;;
        esac
    done

    # ---- 4. 网段探针（区分"整段不可达"与"单机策略"）----
    local netseg="" seg_up=0 seg_down=0 alt tp=""
    if is_ipv4 "$HOST" && command -v ping >/dev/null 2>&1; then
        netseg=$(printf '%s' "$HOST" | awk -F. '{print $1"."$2"."$3}')
        for alt in "${netseg}.1" "${netseg}.254"; do
            [ "$alt" = "$HOST" ] && continue
            if ping -c 1 -W 1 "$alt" >/dev/null 2>&1; then
                seg_up=$((seg_up + 1)); info "网段探针 ${alt} 可达"
            else
                seg_down=$((seg_down + 1)); info "网段探针 ${alt} 无响应"
            fi
        done
        [ "$icmp" = "down" ] && info "注：本机到该网段 ICMP 已被拦截，探针结果仅作参考"
    fi

    # ---- 5. 路径追踪（目标端口不可用时才有意义）----
    tgt="${PORT_STATE[$PORT]:-unknown}"
    if [ "$tgt" != "open" ]; then
        if command -v traceroute >/dev/null 2>&1; then
            info "路径追踪（traceroute，前 8 跳）:"
            tp=$(timeout 12 traceroute -n -w 2 -q 1 -m 8 "$HOST" 2>&1 | head -9)
        elif command -v tracepath >/dev/null 2>&1; then
            info "路径追踪（tracepath，前 8 跳）:"
            tp=$(timeout 12 tracepath -n -m 8 "$HOST" 2>&1 | head -9)
        fi
        if [ -n "$tp" ]; then
            printf '%s\n' "$tp" | sed 's/^/        /'
        else
            warn "路径追踪无输出 —— 本机无 traceroute/tracepath，或探测报文被策略拦截（ICMP/UDP 常见）"
        fi
    fi

    # ---- 6. 成因判定 ----
    for p in $ports; do
        [ "$p" = "$PORT" ] && continue
        [ "${PORT_STATE[$p]:-unknown}" = "open" ] && others_open=$((others_open + 1))
    done

    hr
    case "$tgt" in
        open)
            ok "判定：TCP ${PORT} 可连接 —— 网络与端口层正常"
            ;;
        refused)
            fail "判定：主机可达，但 ${PORT} 无进程监听（RST 立即返回 ${PORT_MS[$PORT]}ms）"
            info "成因：LDAP 服务未启动，或仅绑定 127.0.0.1 / 未暴露到该网卡"
            info "下一步：在 ${HOST} 上执行  ss -lntp | grep ${PORT}  确认监听地址是 0.0.0.0 而非 127.0.0.1" ;;
        timeout|noroute)
            if [ "$others_open" -gt 0 ]; then
                fail "判定：主机存活（${others_open} 个其他端口开放），但 ${PORT} 被静默丢弃"
                info "成因排序：① 云安全组/iptables DROP 规则  ② K8s NetworkPolicy 默认拒绝（Calico/Cilium 静默丢弃）  ③ 中间设备策略"
                info "下一步：iptables -L -n | grep ${PORT}；核对安全组入站规则；确认 NetworkPolicy 是否放行该端口"
            elif [ "$icmp" = "up" ]; then
                fail "判定：ICMP 通但所有探测端口均超时 —— 主机级防火墙全量 DROP"
                info "下一步：检查本机 iptables/firewalld 默认策略与 OUTPUT 链"
            else
                fail "判定：主机不可达 —— 路由不通或网段隔离（SYN 无任何响应）"
                if [ -n "$netseg" ] && [ "$seg_down" -gt 0 ] && [ "$seg_up" = "0" ]; then
                    info "补充：${netseg}.0/24 的 .1/.254 亦无响应 —— 倾向整段不可达，而非单机端口策略"
                fi
                info "成因排序：① 跨 VPC/子网无路由  ② 需 VPN 或跳板机  ③ 云 ACL/安全组拦截"
                info "下一步：确认 ${HOST} 的实际归属网段；找网络组核实本机网段到该网段的路由与放行策略"
            fi ;;
        *)
            warn "判定：无法确定 ${PORT} 状态，建议抓包确认"
            info "可执行：tcpdump -nn -i any host ${HOST} and port ${PORT}" ;;
    esac
    hr
}

# ---------------------------- 基线信息 ---------------------------------------
hr
info "目标 LDAPS   : ldaps://${HOST}:${PORT}"
info "TLS 校验模式 : $([ "$TLS_VERIFY" = 1 ] && echo "严格校验${CA_FILE:+（CA: $CA_FILE）}" || echo "跳过校验(--insecure)")"
info "Bind 认证    : $([ "$DO_BIND" = 0 ] && echo "跳过" || { [ -n "$BIND_DN" ] && echo "DN = $BIND_DN" || echo "匿名探测"; })"
info "超时设置     : 连接 ${CONNECT_TIMEOUT}s / bind ${BIND_TIMEOUT}s"
info "执行主机     : $(hostname 2>/dev/null) / $(uname -sr)"
hr

build_tls_args
RESULT=0

# =============================================================================
# 第 1 层：TCP 连接
# =============================================================================
stage_tcp() {
    local t0 t1 rc
    t0=$(ms_now)
    if timeout "$CONNECT_TIMEOUT" bash -c "exec 3<>/dev/tcp/${HOST}/${PORT}" 2>/dev/null; then
        rc=0
    elif command -v nc >/dev/null 2>&1; then
        nc -z -w "$CONNECT_TIMEOUT" "$HOST" "$PORT" >/dev/null 2>&1; rc=$?
    else
        rc=1
    fi
    t1=$(ms_now)
    if [ "$rc" = "0" ]; then
        ok "TCP  ${HOST}:${PORT} 可连接 ($((t1 - t0)) ms)"
        return 0
    fi
    fail "TCP  ${HOST}:${PORT} 不可连接 ($((t1 - t0)) ms)"
    info "排查方向：① 防火墙/安全组是否放通 636；② LDAP 服务是否监听 0.0.0.0(ss -lntp | grep 636)；③ 路由/VPN"
    return 1
}

# =============================================================================
# 第 2 层：TLS 握手 + 证书
# =============================================================================
stage_tls() {
    local t0 t1 out proto cipher vrc pem
    t0=$(ms_now)
    out=$(timeout "$CONNECT_TIMEOUT" openssl s_client "${TLS_ARGS[@]}" -showcerts </dev/null 2>&1)
    t1=$(ms_now)

    if ! printf '%s' "$out" | grep -q 'CONNECTED\|BEGIN CERTIFICATE'; then
        fail "TLS  握手失败 ($((t1 - t0)) ms)"
        printf '%s\n' "$out" | grep -iE 'connect|error|handshake|routines' | head -5 | sed 's/^/       /'
        info "排查方向：① 该端口是否为明文 LDAP(389) 误连；② 证书/加密套件不兼容；③ 防火墙做了 TLS 中间拦截"
        return 2
    fi

    proto=$(printf '%s\n'  "$out" | sed -n 's/^ *Protocol *: *//p'      | tail -1 | tr -d '\r')
    # OpenSSL 3.x: "New, TLSv1.3, Cipher is XXX"；旧版: "    Cipher    : XXX"
    cipher=$(printf '%s\n' "$out" | sed -n 's/.*Cipher *is *//p'         | head -1 | tr -d '\r')
    [ -z "$cipher" ] && cipher=$(printf '%s\n' "$out" | sed -n 's/^ *Cipher *: *//p' | head -1 | tr -d '\r')
    vrc=$(printf '%s\n'    "$out" | sed -n 's/^ *Verify return code: *//p' | tail -1 | tr -d '\r')

    ok "TLS  握手成功 ($((t1 - t0)) ms)  协议=${proto:-unknown}  套件=${cipher:-unknown}"

    # ---- 证书详情 ----
    pem=$(printf '%s\n' "$out" | awk '/BEGIN CERTIFICATE/{f=1} f{print} /END CERTIFICATE/{if(f) exit}')
    if [ -n "$pem" ]; then
        local subj iss end end_epoch days san chain_n
        subj=$(printf '%s\n' "$pem" | openssl x509 -noout -subject 2>/dev/null \
               | sed 's/^subject= *//; s/[[:space:]]*$//' | tr -d '\r')
        iss=$(printf  '%s\n' "$pem" | openssl x509 -noout -issuer  2>/dev/null \
               | sed 's/^issuer= *//; s/[[:space:]]*$//'  | tr -d '\r')
        end=$(printf  '%s\n' "$pem" | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
        san=$(printf  '%s\n' "$pem" | openssl x509 -noout -text 2>/dev/null \
               | awk '/X509v3 Subject Alternative Name/{getline; gsub(/^[ \t]+|[ \t]+$/,""); print; exit}')
        chain_n=$(printf '%s\n' "$out" | grep -c 'BEGIN CERTIFICATE')

        if [ -z "$subj" ]; then
            warn "证书主体 : (为空) —— 该证书未设置 Subject，只能依赖 SAN 做身份校验"
        else
            info "证书主体 : ${subj}"
        fi
        info "签发者   : ${iss:-N/A}"
        if [ -n "$san" ]; then
            info "SAN      : ${san}"
        else
            warn "SAN      : 无 Subject Alternative Name 扩展 —— IP 直连(10.10.89.6)将无法通过身份校验"
        fi
        if [ "${chain_n:-0}" -le 1 ]; then
            warn "证书链   : 仅 1 张，服务端未下发中间/根证书（error 20 的常见诱因）"
        else
            info "证书链   : 共 ${chain_n} 张（叶子 + 中间/根）"
        fi
        if [ -n "$end" ]; then
            end_epoch=$(date -d "$end" +%s 2>/dev/null || echo 0)
            days=$(( (end_epoch - $(date +%s)) / 86400 ))
            if [ "$days" -lt 0 ]; then
                fail "证书已于 ${end} 过期（${days} 天）"
                RESULT=2
            elif [ "$days" -lt "$WARN_DAYS" ]; then
                warn "证书将于 ${end} 到期，剩余 ${days} 天"
            else
                ok "证书有效期至 ${end}（剩余 ${days} 天）"
            fi
        fi
    else
        warn "未从会话中取到对端证书"
    fi

    # ---- 校验结果 ----
    if [ "$TLS_VERIFY" = "1" ]; then
        if printf '%s' "${vrc:-}" | grep -q '^0 '; then
            ok "证书链校验通过（${vrc}）"
        else
            fail "证书校验未通过：${vrc:-无返回码}"
            printf '%s\n' "$out" | grep -iE 'verify error|verify failure' | head -3 | sed 's/^/       /'
            case "${vrc:-}" in
                20*) info "error 20 → 本机信任库中没有签发该证书的根 CA。处理：向客户 IT 索取根证书，用 --ca 指定" ;;
                18*) info "error 18 → 自签证书。处理：导入该证书作信任锚，或临时 --insecure（仅排查用）" ;;
                64*) info "error 64 → IP 与证书身份不匹配。处理：证书 SAN 需含 IP:${HOST}，或改用 --sni 域名校验" ;;
                21*|19*) info "error ${vrc%% *} → 中间证书缺失。处理：向服务端管理员补发完整链，或把中间证书加入 --ca" ;;
                *)   info "若为内网 CA，请用 --ca <CA证书路径>；IP 直连还需证书含 IP SAN，否则只能 --insecure" ;;
            esac
            return 2
        fi
    else
        if printf '%s' "${vrc:-}" | grep -q '^0 '; then
            ok "证书链校验通过（${vrc}）"
        else
            warn "已跳过证书校验，对端返回：${vrc:-N/A}（生产环境建议补齐 CA）"
        fi
    fi
    return 0
}

# =============================================================================
# 第 3 层：LDAP Bind
# =============================================================================
stage_bind() {
    local pdu t0 t1 resp rc rc_dec
    pdu=$(build_bind_pdu "$BIND_DN" "$BIND_PW")
    t0=$(ms_now)
    resp=$( hex2bin "$pdu" \
            | timeout "$BIND_TIMEOUT" openssl s_client "${TLS_ARGS[@]}" -quiet 2>/dev/null \
            | od -An -tx1 -v | tr -d ' \n' )
    t1=$(ms_now)

    if [ -z "$resp" ]; then
        fail "LDAP 连接建立但无 BindResponse 返回 ($((t1 - t0)) ms)"
        info "排查方向：① 对端是否只接受 StartTLS 而非 LDAPS；② 连接被中间设备重置；③ 服务端负载过高未响应"
        return 3
    fi

    rc_dec=$(parse_bind_rc "$resp")
    if [ -z "$rc_dec" ]; then
        fail "无法解析 BindResponse（原始响应 hex：${resp}）"
        return 3
    fi
    rc=$(printf '%02x' "$rc_dec")

    if [ -z "$BIND_DN" ]; then
        # 匿名探测：只要有合法 BindResponse，即证明 LDAP 协议栈可用
        case "$rc_dec" in
            0)  ok "LDAP 匿名 Bind 成功  resultCode=0" ;;
            48|50|53)
                ok "LDAP 服务协议层正常  resultCode=${rc_dec} — $(rc_text "$rc_dec")"
                info "该返回码表示服务端拒绝匿名绑定，属正常安全策略；如需验证凭据请加 -D/-W" ;;
            *)  fail "LDAP 返回异常 resultCode=${rc_dec} — $(rc_text "$rc_dec")"
                return 3 ;;
        esac
    else
        case "$rc_dec" in
            0)  ok "LDAP Bind 认证成功  DN=${BIND_DN}" ;;
            49) fail "凭据被拒绝 resultCode=49 (invalidCredentials) — 服务可用，DN/密码有误"
                return 3 ;;
            *)  fail "LDAP Bind 失败 resultCode=${rc_dec} — $(rc_text "$rc_dec")"
                return 3 ;;
        esac
    fi
    return 0
}

# =============================================================================
# 主流程
# =============================================================================
if [ "$DIAG" = "1" ]; then stage_diag; fi

if ! stage_tcp; then RESULT=1; fi

if [ "$RESULT" = "0" ]; then
    if ! stage_tls; then RESULT=2; fi
fi

if [ "$RESULT" = "0" ] && [ "$DO_BIND" = "1" ]; then
    if ! stage_bind; then RESULT=3; fi
fi

hr
case "$RESULT" in
    0) ok "结论：ldaps://${HOST}:${PORT} 服务可用（$([ "$DO_BIND" = 1 ] && echo "TCP + TLS + Bind 三层通过" || echo "TCP + TLS 两层通过")）" ;;
    1) fail "结论：第 1 层 TCP 不通，LDAP 服务不可达" ;;
    2) fail "结论：第 2 层 TLS/证书 异常，LDAPS 无法建立安全通道" ;;
    3) fail "结论：第 3 层 LDAP 认证异常，协议可达但 bind 未通过" ;;
esac
hr
exit "$RESULT"

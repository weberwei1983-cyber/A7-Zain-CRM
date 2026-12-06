#!/bin/bash
# =============================================================================
#  GaussDB T 通用 DDL 导出脚本（SSH 远程导出 + scp 回传）
#
#  用法：
#     export_ddl.sh <别名> <数据库IP> [schema列表] [选项]
#
#  选项：
#     -o, --outdir <目录>      本机保存目录，默认 $BASE/export_ddl<yyyyMMddHH24MISS>
#                              相对路径按当前工作目录解析
#     -k, --keep               本机目录已存在时保留原内容，不清空重建
#     -u, --ssh-user <用户>    ssh 登录用户，默认 omm
#     -p, --ssh-port <端口>    ssh 端口，默认 22
#         --remote-dir <目录>  目标机工作目录，默认 /home/omm/export_ddl
#         --keep-remote        回传成功后保留目标机工作目录（默认删除）
#     --local              本机即数据库服务器，直接在本地执行 zsql（不经 ssh）
#         --sys-data           选中 SYS 时同时导出表数据为 CSV（默认开启）
#         --no-sys-data        选中 SYS 时只导 DDL，不导数据
#         --sys-maxrows <N>    单表最多导出 N 行数据，0=不限（默认 20000）
#     -h, --help               显示本帮助
#
#  SYS 模式（schema 列表里包含 SYS 时自动生效）：
#     · DDL ：不用 EXP USERS=SYS（那会把视图/同义词/存储过程全拉出来，上千个对象），
#             改为按表分批 EXP TABLES=SYS.T1,SYS.T2,... CONTENT=METADATA_ONLY
#     · 数据：逐表 SELECT 生成标准 CSV（字段全用双引号包裹，内部 " 转义为 ""，NULL 输出空字段）
#             产物 $OUT/SYS_csv/<表名>.csv + _manifest.tsv + _README.txt
#     · 默认跳过敏感/超大系统表（SYS_CSV_EXCLUDE），例如 USER$ 含口令散列、LINK$ 含连接串
#
#  环境变量：
#     BASE          本机保存根目录，默认 = 本脚本所在目录
#     OUTDIR        等同 -o（优先级低于命令行）
#     SSH_USER      ssh 用户，默认 omm
#     SSH_PORT      ssh 端口，默认 22
#     REMOTE_DIR    目标机工作目录，默认 /home/omm/export_ddl
#     ZSQL_REMOTE   目标机 zsql（命令名或绝对路径），默认 zsql
#     DB_LOGIN      zsql 登录串，默认 "/ as SYSDBA"
#                   （SYS 只允许本地登录 GS-01000，故走 os 认证而非 user/pass@host）
#     DDL_STANDBY_HOSTS  追加的备用目标机（空格分隔），按序在主 host 之后尝试
#     DDL_DEBUG     1 = 打印登录自测的原始输出（排障用）
#     SYS_DATA          1/0，是否导 SYS 表数据（同 --sys-data/--no-sys-data）
#     SYS_CSV_MAXROWS   单表行数上限，默认 20000；0 = 不限
#     SYS_CSV_EXCLUDE   跳过的表（空格分隔，"SYS.T1 SYS.T2" 或 "T1 T2"）
#     SYS_DDL_BATCH     每次 EXP TABLES= 提交的表数，默认 40
#     SYS_CSV_MAXMB     全部 CSV 体积上限（MB），超过即停止后续表，默认 512
#
#  工作方式（与 export_wsr.sh 同一套模式）：
#     1. 脚本运行在「执行机 / 跳板机」，本机不需要装 zsql
#     2. ssh 免密登录数据库服务器（BatchMode=yes，无互信立即报错，不挂起）
#     3. 用 bash -lc 探测目标机 zsql 绝对路径（加载 GaussDB 环境变量）
#     4. 在目标机以 / as SYSDBA 执行 EXP ... METADATA_ONLY FILETYPE=TXT
#     5. 逐个 schema 校验远端产物字节数与对象数，scp 回传并逐文件比对字节数
#     6. 默认删除目标机工作目录，加 --keep-remote 保留
#
#  输出目录规则：
#     本机：未指定 -o/OUTDIR 时 = $BASE/export_ddl<yyyyMMddHH24MISS>
#           目录不存在 → 自动创建；已存在 → 导出成功后才清空重建（失败不动旧数据）
#           -k/--keep 跳过清空；安全护栏拒绝清理 /、$HOME、脚本目录、BASE 及层级 < 2 的浅路径
#     远端：REMOTE_DIR 固定目录，导出前逐文件覆盖，导出后按 --keep-remote 决定去留
#           删除前校验：路径不含引号/空格、层级 >= 3、非 /home、/home/omm 等保护区
#
#  示例：
#     ./export_ddl.sh com 10.11.139.111
#     ./export_ddl.sh com 10.11.139.111 "IBS_COM"              # 只导一个 schema
#     ./export_ddl.sh com 10.11.139.111 -o /home/bservice/export_ddl/com
#     SSH_USER=omm ./export_ddl.sh smc 10.11.139.120 --keep-remote
#     ./export_ddl.sh com 10.11.139.111 --local                # 在数据库机上直接跑
#
#  目标节点选择（2026-11-21 定版：b 节点优先）：
#     · 候选链 = 「本库 b 节点 → 调用方指定节点 → DDL_STANDBY_HOSTS」
#       b 节点永远排第一；b 不通（ssh 互信 / zsql 缺失 / 登录自测任一失败）自动回退 a 节点
#     · 每个候选都做三连检（ssh 互信 → zsql 存在 → 登录自测），第一个三项全过的胜出，
#       任一环节失败自动切下一个，不会中途 exit
#     · 传入 a 节点名、a 节点 IP、b 节点名或 b 节点 IP 都能正确识别所属库（见 node_pair）
#
#  前提：
#     · 执行机到目标机已建立免密互信：ssh-copy-id omm@<ip>
#     · 目标机 zsql 可用（omm 的登录 shell PATH 或 ZSQL_REMOTE 指定绝对路径）
#
#  退出码：0 成功 | 1 用法 | 2 ssh/远端环境不通 | 3 远端登录自测失败 | 4 schema 发现失败
#          5 参数位置/形态错误 | 6 本机目录异常 | 8 存在导出/回传失败项
# =============================================================================
# USAGE_END

if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -uo pipefail
set +H

# ---------------------------- 配置区（环境变量可覆盖）------------------------
SSH_USER="${SSH_USER:-omm}"
SSH_PORT="${SSH_PORT:-22}"
REMOTE_DIR="${REMOTE_DIR:-/home/omm/export_ddl}"
ZSQL_REMOTE="${ZSQL_REMOTE:-zsql}"
DB_LOGIN="${DB_LOGIN:-/ as SYSDBA}"

MODE="ssh"
CLEAN_REMOTE=1          # 默认回传成功后删除远端工作目录；--keep-remote 置 0
KEEP=0
DIE_RC=1

# ---- SYS 模式（schema 列表里含 SYS 时生效）----
SYS_DATA="${SYS_DATA:-1}"                        # 1=连数据一起导成 CSV
SYS_CSV_MAXROWS="${SYS_CSV_MAXROWS:-20000}"      # 单表行数上限，0=不限
SYS_CSV_MAXMB="${SYS_CSV_MAXMB:-512}"            # CSV 总体积上限（MB），超出即停
SYS_DDL_BATCH="${SYS_DDL_BATCH:-40}"             # 每次 EXP TABLES= 的表数
# 默认跳过的敏感/超大系统表：
#   USER$ 含口令散列、LINK$ 含远端连接串、SOURCE$/DEPENDENCY$ 体积巨大且无分析价值、AUD$ 审计流水
SYS_CSV_EXCLUDE="${SYS_CSV_EXCLUDE-USER\$ LINK\$ SOURCE\$ AUD\$ ARGUMENT\$ DEPENDENCY\$}"

# StrictHostKeyChecking=no 兼容 OpenSSH 5.x~7.x（accept-new 需 7.6+）
SSH_OPTS="-o ConnectTimeout=15 -o StrictHostKeyChecking=no -o BatchMode=yes -o LogLevel=ERROR"

# ---------------------------- 脚本自身位置 -----------------------------------
SELF="${BASH_SOURCE[0]:-$0}"
while [ -L "$SELF" ]; do
    _link="$(readlink "$SELF")"
    case "$_link" in
        /*) SELF="$_link" ;;
        *)  SELF="$(cd -P "$(dirname "$SELF")" && pwd)/$_link" ;;
    esac
done
SCRIPT_DIR="$(cd -P "$(dirname "$SELF")" && pwd)"
BASE="${BASE:-$SCRIPT_DIR}"

LOG_FILE=""

# ---------------------------- 基础函数 ---------------------------------------
usage() {
    awk 'NR==1{next} /^# USAGE_END$/{exit} {sub(/^# ?/,""); print}' "$0"
    exit "${1:-1}"
}

log() {
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    printf '%s\n' "$line"
    [ -n "$LOG_FILE" ] && printf '%s\n' "$line" >> "$LOG_FILE"
    return 0
}

log_block() {
    local indent="${1:-    }" line
    while IFS= read -r line; do
        printf '%s%s\n' "$indent" "$line"
        [ -n "$LOG_FILE" ] && printf '%s%s\n' "$indent" "$line" >> "$LOG_FILE"
    done
    return 0
}

die() { log "ERROR: $*"; exit "${DIE_RC:-1}"; }

schemas_of() {
    case "$1" in
        com)      echo "IBS_COM IBS_FLOWABLE MTN_COM" ;;
        csa)      echo "ECAF ECAF_AUTH IBS_CSA MTN_CSA" ;;
        platform) echo "DM IM_PLATFORM IM_RMW MTN_PLT" ;;
        smc)      echo "BILL CRM_MAIN IBS_SMC IBS_UPC INGP_AUTH MTN_SMC NACOS XXL_JOB" ;;
        order)    echo "IBS_COM IBS_FLOWABLE MTN_COM" ;;
        *)        echo "" ;;                 # 未登记的别名：自动发现
    esac
}

# 退出清理：回写运行日志 + 删除临时文件（Git Bash 下 mktemp 给的是 Windows 路径，需先转 Unix 路径）
on_exit() {
    if [ -n "${LOG_FILE:-}" ] && [ -f "$LOG_FILE" ]; then
        cp -f "$LOG_FILE" "${OUT}/_run.log" 2>/dev/null || true
        rm -f "$LOG_FILE" 2>/dev/null || true
    fi
    [ -n "${SIZE_MAP:-}" ] && rm -f "$SIZE_MAP" 2>/dev/null
    [ -n "${OK_LIST:-}" ]  && rm -f "$OK_LIST"  2>/dev/null
    [ -n "${SYS_STAGE:-}" ] && rm -rf "$SYS_STAGE" 2>/dev/null
    return 0
}

# mktemp 兼容：Windows/Cygwin 下转成 Unix 路径，避免被当相对路径
mktemp_u() {
    local f
    f="$(mktemp)" || return 1
    if command -v cygpath >/dev/null 2>&1; then
        f="$(cygpath -u "$f" 2>/dev/null || printf '%s' "$f")"
    fi
    printf '%s' "$f"
}

# 临时目录（SYS 模式暂存 CSV，回传阶段之后再并入输出目录）
mktemp_u_dir() {
    local d
    d="$(mktemp -d)" || return 1
    if command -v cygpath >/dev/null 2>&1; then
        d="$(cygpath -u "$d" 2>/dev/null || printf '%s' "$d")"
    fi
    printf '%s' "$d"
}

# ~ 展开 / Windows 盘符转换 / 相对转绝对 / 折叠 ./ 与重复斜杠 / 去尾斜杠
norm_dir() {
    local d="$1"
    case "$d" in
        "~")   d="$HOME" ;;
        "~/"*) d="$HOME/${d#\~/}" ;;
    esac
    if command -v cygpath >/dev/null 2>&1; then
        case "$d" in
            [A-Za-z]:[\\/]*|[\\/][\\/]*) d="$(cygpath -u "$d" 2>/dev/null || printf '%s' "$d")" ;;
        esac
    fi
    case "$d" in
        /*) ;;
        *)  d="$(pwd)/$d" ;;
    esac
    d=$(printf '%s\n' "$d" | sed -e 's#//*#/#g' -e ':a' -e 's#/\./#/#g' -e 'ta')
    while [ "${d%/}" != "$d" ] && [ "${#d}" -gt 1 ]; do d="${d%/}"; done
    printf '%s' "$d"
}

# ---------------------------- 远端执行封装 -----------------------------------
# 非登录 shell：执行一般命令（mkdir/rm/grep/wc/scp 落点检查）
rsh() {
    if [ "$MODE" = "local" ]; then
        bash -c "$1"
    else
        ssh $SSH_OPTS -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" "$1"
    fi
}

# 登录 shell：用于探测 PATH 里的 zsql（GaussDB 环境变量只在 login shell 生效）
rlogin() {
    local q
    q="$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
    if [ "$MODE" = "local" ]; then
        bash -lc "$q"
    else
        ssh $SSH_OPTS -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" "bash -lc '${q}'"
    fi
}

# zsql 会话：stdin 透传 SQL，登录串用 DB_LOGIN（默认 / as SYSDBA）
# 用探测到的绝对路径直接执行，不经 bash -lc 包一层：
#   · 包 bash -lc 会让 stdin 归 bash 所有，SQL 可能读不到 / 会话挂起
#   · 与 export_wsr.sh 生产验证过的做法保持一致
# 若 zsql 依赖 GSDB_HOME/LD_LIBRARY_PATH，请在 SSH_USER 的 ~/.bashrc 里 export，
# 或把整条命令写进 DB_LOGIN 之外的包装脚本，用 ZSQL_REMOTE 指向该脚本。
zsql_do() {
    if [ "$MODE" = "local" ]; then
        "$REMOTE_ZSQL" "$DB_LOGIN"
    else
        ssh $SSH_OPTS -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" "${REMOTE_ZSQL} '${DB_LOGIN}'"
    fi
}

# scp 回传（local 模式用 cp）
rcopy() {
    local src="$1" dst="$2"
    if [ "$MODE" = "local" ]; then
        cp -f "$src" "$dst"
    else
        scp $SSH_OPTS -P "$SSH_PORT" "${SSH_USER}@${DB_IP}:${src}" "$dst" >/dev/null 2>&1
    fi
}

# =============================================================================
#  SYS 模式
#  触发：schema 列表里含 SYS
#   · DDL ：按表分批 EXP TABLES=SYS.T1,SYS.T2 CONTENT=METADATA_ONLY
#           （不用 EXP USERS=SYS：那会把视图/同义词/存储过程全拉出来，上千个对象）
#   · 数据：逐表 SELECT 拼标准 CSV，字段全部双引号包裹，NULL 输出空字段
# =============================================================================

# 生成 SELECT 的 awk 程序（单独存文件，规避 bash 与 SQL 的引号嵌套问题）
sys_awk_proj() {
    cat > "$1" <<'AWK'
# $1=列名 $2=类型；输出一条 SELECT，字段做 CSV 转义
{
    name = $1; type = toupper($2)
    if (NR > 1) printf ","
    if (type ~ /LOB|LONG|RAW|BINARY|IMAGE|BYTEA|BLOB|CLOB/) {
        printf "'\"\"'"          # LOB/二进制：输出空字段占位，保证列数对齐
    } else {
        printf "CASE WHEN \"%s\" IS NULL THEN '' ELSE '\"'", name
        printf " || REPLACE(REPLACE(REPLACE(\"%s\", '\"', '\"\"'), CHR(10), ' '), CHR(13), ' ') || '\"'", name
        printf " END"
    }
}
END { printf " FROM \"SYS\".\"%s\"", tbl; if (maxr + 0 > 0) printf " WHERE ROWNUM <= %d", maxr; printf ";\n" }
AWK
}

# 从 zsql 输出里抽出 CSV 行（丢弃横幅/表头/统计行，zsql 折行则拼接）
sys_awk_csv() {
    cat > "$1" <<'AWK'
/^"/ { if (buf != "") print buf; buf = $0; next }
/^[[:space:]]*[0-9]+ rows? fetched\./ { next }
/^[[:space:]]*SQL>[[:space:]]*$/      { next }
/^[[:space:]]*$/                      { next }
/GS-[0-9][0-9][0-9][0-9][0-9]|ORA-[0-9]/ { next }
{ if (buf != "") buf = buf $0 }        # 续行：zsql 按列宽折行，拼回同一行
END { if (buf != "") print buf }
AWK
}

# SYS 下的表名（一行一个，不带表头噪声）
sys_table_names() {
    echo "SELECT '@T@' || table_name FROM ADM_TABLES WHERE owner='SYS' ORDER BY 1;" \
        | zsql_do 2>&1 | tr -d '\r' \
        | grep '^@T@' | sed 's/^@T@//; s/[[:space:]]*$//' | awk '!seen[$0]++'
}

# 全部 SYS 表的列元数据：@C@表名|列序|列名|类型
sys_all_columns() {
    echo "SELECT '@C@' || table_name || '|' || column_id || '|' || column_name || '|' || data_type
  FROM ADM_TAB_COLUMNS WHERE owner='SYS' ORDER BY table_name, column_id;" \
        | zsql_do 2>&1 | tr -d '\r' \
        | grep '^@C@' | sed 's/^@C@//; s/[[:space:]]*$//'
}

# 导一张表的数据为 CSV：$1=表名 $2=列元数据文件 $3=输出文件
# 返回 0=成功 1=失败（错误信息放 SYS_LAST_ERR）
sys_csv_table() {
    local t="$1" colf="$2" outf="$3"
    local sqlf rawf hdr
    SYS_LAST_ERR=""

    if [ ! -s "$colf" ]; then
        SYS_LAST_ERR="没有列元数据"
        return 1
    fi

    # 表头
    awk -F'|' 'BEGIN{ORS=""} { if (NR>1) printf ","; printf "\"%s\"", $1 } END{printf "\n"}' \
        "$colf" > "$outf"

    sqlf="$(mktemp_u)"; rawf="$(mktemp_u)"
    awk -v tbl="$t" -v maxr="$SYS_CSV_MAXROWS" -f "$SYS_AWK_PROJ" "$colf" > "$sqlf"
    zsql_do < "$sqlf" 2>&1 | tr -d '\r' > "$rawf"

    if grep -qE 'GS-[0-9]{5}|ORA-[0-9]{5}' "$rawf"; then
        SYS_LAST_ERR="$(grep -oE '(GS|ORA)-[0-9]{5}[^\r]*' "$rawf" | head -1 | cut -c1-140)"
        rm -f "$sqlf" "$rawf"
        return 1
    fi

    awk -f "$SYS_AWK_CSV" "$rawf" >> "$outf"
    rm -f "$sqlf" "$rawf"
    return 0
}

# SYS 总流程：DDL 分批 + 数据 CSV
export_sys() {
    local RPATH="${REMOTE_DIR}/SYS" RLOG="${REMOTE_DIR}/SYS.log"
    local tblf partf part=0 n=0 list="" t
    local ok_csv=0 skip_csv=0 fail_csv=0 csv_mb=0 t_rc t_rows hdr

    rsh "rm -f '${RPATH}' '${RLOG}' ${REMOTE_DIR}/SYS.part.*" >/dev/null 2>&1 || true

    # awk 程序落临时文件，避免 bash / SQL 引号互相打架
    SYS_AWK_PROJ="$(mktemp_u)"; sys_awk_proj "$SYS_AWK_PROJ"
    SYS_AWK_CSV="$(mktemp_u)";  sys_awk_csv  "$SYS_AWK_CSV"

    log "--- [SYS] 枚举系统表 ---"
    tblf="$(mktemp_u)"
    sys_table_names > "$tblf"
    TB_CNT="$(wc -l < "$tblf" | tr -d ' ')"
    if [ "${TB_CNT:-0}" -eq 0 ]; then
        log "    [失败] 未能从 ADM_TABLES 取到 SYS 的表清单"
        printf '%s\n' "SYS 0 0 0" >> "$SIZE_MAP"
        FAIL=$((FAIL+1)); rm -f "$tblf"; return
    fi
    log "    SYS 表数量：${TB_CNT}"

    # ---------- 1) DDL：分批 EXP TABLES= ----------
    log "--- [SYS] 导出表 DDL（每批 ${SYS_DDL_BATCH} 张）---"
    while IFS= read -r t; do
        [ -z "$t" ] && continue
        list="${list}${list:+,}SYS.${t}"
        n=$((n+1))
        if [ $((n % SYS_DDL_BATCH)) -eq 0 ]; then
            part=$((part+1))
            printf 'EXP TABLES=%s CONTENT=METADATA_ONLY FILETYPE=TXT SKIP_COMMENTS=N LOG="%s.p%d" FILE="%s.p%d";\n' \
                "$list" "$RLOG" "$part" "$RPATH" "$part" | zsql_do > /dev/null 2>&1
            log "      批次 ${part}（${n} 张）完成"
            list=""
        fi
    done < "$tblf"
    if [ -n "$list" ]; then
        part=$((part+1))
        printf 'EXP TABLES=%s CONTENT=METADATA_ONLY FILETYPE=TXT SKIP_COMMENTS=N LOG="%s.p%d" FILE="%s.p%d";\n' \
            "$list" "$RLOG" "$part" "$RPATH" "$part" | zsql_do > /dev/null 2>&1
        log "      批次 ${part}（尾批）完成"
    fi

    # 合批产物
    if [ "$part" -gt 0 ]; then
        rsh "cat '${RPATH}'.p* > '${RPATH}' 2>/dev/null; rm -f '${RPATH}'.p*" >/dev/null 2>&1
    fi
    RSIZE="$(rsh "wc -c < '${RPATH}' 2>/dev/null" | tr -d ' \r' | head -1)"
    RSIZE="${RSIZE//[!0-9]/}"
    if [ -z "$RSIZE" ] || [ "$RSIZE" -le 0 ]; then
        log "    [失败] SYS DDL 未生成（TABLES= 语法可能不被支持）"
        printf '%s\n' "SYS 0 0 0" >> "$SIZE_MAP"
        FAIL=$((FAIL+1))
        RSIZE=0
    else
        RTB="$(rsh "grep -c 'CREATE TABLE' '${RPATH}' 2>/dev/null" | tr -d ' \r' | head -1)"
        RTB="${RTB//[!0-9]/}"
        log "    [完成] SYS DDL  $(( RSIZE / 1024 )) KB | TABLE ${RTB:-0}"
        printf '%s\n' "SYS $RSIZE ${RTB:-0} 0" >> "$SIZE_MAP"
        printf '%s\n' "SYS" >> "$OK_LIST"
    fi

    # ---------- 2) 数据：逐表 CSV ----------
    if [ "$SYS_DATA" != "1" ]; then
        log "--- [SYS] 按 --no-sys-data 跳过数据导出 ---"
        rm -f "$tblf"; return
    fi

    log "--- [SYS] 导出表数据为 CSV ---"
    SYS_STAGE="$(mktemp_u_dir)"          # 暂存，回传阶段之后再并入 $OUT
    mkdir -p "${SYS_STAGE}/SYS_csv"

    colf_all="$(mktemp_u)"
    sys_all_columns > "$colf_all"
    # 按表拆分列元数据：<表名>.cols 每行 "列名|类型"
    while IFS='|' read -r c_tbl c_id c_name c_type; do
        [ -z "$c_tbl" ] && continue
        printf '%s|%s\n' "$c_name" "$c_type" >> "${SYS_STAGE}/cols.${c_tbl}"
    done < "$colf_all"

    : > "${SYS_STAGE}/SYS_csv/_manifest.tsv"
    printf 'table\trows\tcolumns\tbytes\tstatus\n' >> "${SYS_STAGE}/SYS_csv/_manifest.tsv"

    while IFS= read -r t; do
        [ -z "$t" ] && continue
        # 默认排除的敏感/超大表（清单里既可写 USER$ 也可写 SYS.USER$）
        skip_this=0
        for ex in $SYS_CSV_EXCLUDE; do
            ex="${ex#SYS.}"
            [ "$ex" = "$t" ] && { skip_this=1; break; }
        done
        if [ "$skip_this" = "1" ]; then
            log "      [跳过] ${t}（SYS_CSV_EXCLUDE）"
            skip_csv=$((skip_csv+1)); continue
        fi

        outcsv="${SYS_STAGE}/SYS_csv/${t}.csv"
        if sys_csv_table "$t" "${SYS_STAGE}/cols.${t}" "$outcsv"; then
            t_rows=$(( $(wc -l < "$outcsv" | tr -d ' ') - 1 ))   # 去掉表头
            [ "$t_rows" -lt 0 ] && t_rows=0
            t_bytes="$(wc -c < "$outcsv" | tr -d ' ')"
            c_cnt="$(wc -l < "${SYS_STAGE}/cols.${t}" 2>/dev/null | tr -d ' ')"
            ok_csv=$((ok_csv+1))
            printf '%s\t%s\t%s\t%s\tok\n' "$t" "$t_rows" "${c_cnt:-0}" "$t_bytes" >> "${SYS_STAGE}/SYS_csv/_manifest.tsv"
            csv_mb=$(( csv_mb + t_bytes / 1048576 ))
            if [ "$SYS_CSV_MAXMB" -gt 0 ] && [ "$csv_mb" -ge "$SYS_CSV_MAXMB" ]; then
                log "      [停止] CSV 体积已达 ${csv_mb} MB（上限 ${SYS_CSV_MAXMB} MB），后续表不再导出"
                break
            fi
        else
            fail_csv=$((fail_csv+1))
            printf '%s\t0\t0\t0\tFAIL: %s\n' "$t" "${SYS_LAST_ERR:-未知错误}" >> "${SYS_STAGE}/SYS_csv/_manifest.tsv"
            rm -f "$outcsv"
            log "      [失败] ${t}：${SYS_LAST_ERR:-未知错误}"
        fi
    done < "$tblf"

    # 说明文件
    cat > "${SYS_STAGE}/SYS_csv/_README.txt" <<EOREAD
GaussDB SYS 表数据导出
========================
生成时间 : $(date '+%Y-%m-%d %H:%M:%S')
数据库   : ${ALIAS} (${DB_IP})
表总数   : ${TB_CNT}
成功导出 : ${ok_csv}
跳过     : ${skip_csv}（命中 SYS_CSV_EXCLUDE：${SYS_CSV_EXCLUDE}）
失败     : ${fail_csv}
单表上限 : ${SYS_CSV_MAXROWS} 行（0=不限）

格式说明：
  · 标准 CSV，UTF-8，逗号分隔，每行一条记录，首行为列名
  · 所有字段用双引号包裹；字段内的 " 转义为 ""
  · NULL 输出为空字段（两个引号之间无内容）：""  —— 与空字符串无法区分，注意甄别
  · LOB/RAW/BINARY 类型列不导出内容，输出空字段（列位置保留）
  · 字段内换行（CHR(10)/CHR(13)）被替换为空格，避免破坏行结构；原始文本请查库

安全提示：
  · 默认跳过 USER\$(口令散列)、LINK\$(连接串)、SOURCE\$/DEPENDENCY\$(体积巨大)、AUD\$(审计流水)
  · 需要时用 SYS_CSV_EXCLUDE="..." 调整，导出前请确认数据脱敏要求
EOREAD

    log "    CSV 结果：成功 ${ok_csv} / 跳过 ${skip_csv} / 失败 ${fail_csv}"
    if [ "$fail_csv" -gt 0 ]; then
        log "    [WARN] 有 ${fail_csv} 张表导出失败，详见 SYS_csv/_manifest.tsv 的 status 列"
    fi

    rm -f "$tblf" "$colf_all"
    return 0
}

# ---------------------------- 参数解析 ---------------------------------------
ALIAS=""; DB_IP=""; SCHEMAS_ARG=""; OUTDIR_CLI=""
POSN=0
while [ $# -gt 0 ]; do
    case "$1" in
        -o|--outdir)
            [ $# -ge 2 ] || { echo "错误：$1 需要一个目录参数" >&2; usage; }
            OUTDIR_CLI="$2"; shift 2 ;;
        --outdir=*)
            OUTDIR_CLI="${1#--outdir=}"; shift ;;
        -k|--keep|--no-clean)
            KEEP=1; shift ;;
        -u|--ssh-user)
            [ $# -ge 2 ] || { echo "错误：$1 需要一个用户名" >&2; usage; }
            SSH_USER="$2"; shift 2 ;;
        -p|--ssh-port)
            [ $# -ge 2 ] || { echo "错误：$1 需要一个端口" >&2; usage; }
            SSH_PORT="$2"; shift 2 ;;
        --remote-dir)
            [ $# -ge 2 ] || { echo "错误：$1 需要一个目录" >&2; usage; }
            REMOTE_DIR="$2"; shift 2 ;;
        --remote-dir=*)
            REMOTE_DIR="${1#--remote-dir=}"; shift ;;
        --keep-remote|--no-clean-remote)
            CLEAN_REMOTE=0; shift ;;
        --clean-remote)
            CLEAN_REMOTE=1; shift ;;
        --local)
            MODE="local"; shift ;;
        --sys-data)
            SYS_DATA=1; shift ;;
        --no-sys-data)
            SYS_DATA=0; shift ;;
        --sys-maxrows)
            [ $# -ge 2 ] || { echo "错误：$1 需要一个数字参数" >&2; usage; }
            SYS_CSV_MAXROWS="$2"; shift 2 ;;
        --sys-maxrows=*)
            SYS_CSV_MAXROWS="${1#--sys-maxrows=}"; shift ;;
        -h|--help)
            usage 0 ;;
        -*)
            echo "错误：未知选项 $1" >&2; usage ;;
        *)
            POSN=$((POSN+1))
            case $POSN in
                1) ALIAS="$1" ;;
                2) DB_IP="$1" ;;
                3) SCHEMAS_ARG="$1" ;;
                *)
                    # 旧版第 4/5 位是「密码 / schema 列表」，远程模式下会错位，给出针对性提示
                    {
                        echo "错误：多余位置参数 '$1'"
                        echo ""
                        echo " 远程（ssh）模式的位置参数只有 3 个：<别名> <数据库IP> [schema列表]"
                        echo " 已不再需要数据库用户名和密码（改为 ssh 互信 + / as SYSDBA）"
                        echo ""
                        echo " 正确写法：export_ddl.sh com 10.11.139.111 \"IBS_COM MTN_COM\" -o ./out"
                        echo " 旧写法  ：export_ddl.sh com 10.11.139.111 omm 'REPLACE_ME'   ← 删掉后两位"
                    } >&2
                    usage ;;
            esac
            shift ;;
    esac
done

[ -z "$ALIAS" ] || [ -z "$DB_IP" ] && usage

# ssh 端口与远端目录的形态校验（远端目录会拼进 ssh 命令行，必须排除注入字符）
case "$SSH_PORT" in
    ''|*[!0-9]*) echo "错误：ssh 端口必须是数字：'$SSH_PORT'" >&2; usage ;;
esac
case "$REMOTE_DIR" in
    /*) : ;;
    *) echo "错误：--remote-dir/REMOTE_DIR 必须是绝对路径：'$REMOTE_DIR'" >&2; usage ;;
esac
case "$REMOTE_DIR" in
    *\'*|*\"*|*' '*|*'`'*|*'$'*|*';'*|*'|'*|*'&'*)
        echo "错误：--remote-dir 不能含引号、空格或 shell 元字符：'$REMOTE_DIR'" >&2; usage ;;
esac

# SYS 模式相关的数字参数
case "$SYS_CSV_MAXROWS" in
    ''|*[!0-9]*) echo "错误：--sys-maxrows 必须是非负整数：'$SYS_CSV_MAXROWS'" >&2; usage ;;
esac
case "$SYS_CSV_MAXMB" in
    ''|*[!0-9]*) echo "错误：SYS_CSV_MAXMB 必须是非负整数：'$SYS_CSV_MAXMB'" >&2; usage ;;
esac
case "$SYS_DDL_BATCH" in
    ''|0|*[!0-9]*) echo "错误：SYS_DDL_BATCH 必须是正整数：'$SYS_DDL_BATCH'" >&2; usage ;;
esac

# ---------------------------- 参数形态校验 -----------------------------------
is_ip()   { printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
is_host() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$'; }
is_user() { printf '%s' "$1" | grep -Eq '^[A-Za-z_][A-Za-z0-9_.$-]*$'; }

arg_error() {
    {
        echo "错误：$1"
        echo ""
        echo " 当前参数位置解析结果："
        echo "   1 别名   : ${ALIAS:-<空>}"
        echo "   2 数据库IP: ${DB_IP:-<空>}"
        echo "   3 schema : ${SCHEMAS_ARG:-<空，按别名映射或自动发现>}"
        echo ""
        echo " 正确用法：export_ddl.sh <别名> <数据库IP> [schema列表] [选项]"
        echo " 正确示例：export_ddl.sh com 10.11.139.111 -o /home/bservice/export_ddl"
        echo " 说明    ：已改为 ssh 远程导出模式，不再需要数据库用户名和密码"
    } >&2
    exit 5
}

is_ip "$ALIAS"    && arg_error "第 1 个参数是 IP 地址，疑似漏传了 <别名>"
is_user "$ALIAS"  || arg_error "第 1 个参数（别名）含非法字符：'$ALIAS'"
case "$DB_IP" in
    *:*) arg_error "第 2 个参数包含端口号：'$DB_IP'；ssh 端口用 -p/SSH_PORT 传入" ;;
esac
if ! is_ip "$DB_IP" && ! is_host "$DB_IP"; then
    arg_error "第 2 个参数不像 IP 或主机名：'$DB_IP'（是否漏传了 <别名>？）"
fi
if [ -n "$SCHEMAS_ARG" ] && is_ip "$SCHEMAS_ARG"; then
    arg_error "第 3 个参数是 IP 地址，参数疑似整体错位"
fi

# ---------------------------- 本机输出目录 -----------------------------------
# 清理动作延后到远端导出成功之后，避免 ssh/导出失败时先毁掉旧数据
TS="$(date '+%Y%m%d%H%M%S')"
OUTDIR_REQ="${OUTDIR_CLI:-${OUTDIR:-}}"
if [ -n "$OUTDIR_REQ" ]; then
    OUT="$(norm_dir "$OUTDIR_REQ")"
    OUT_SRC="自定义(-o/OUTDIR)"
else
    OUT="$(norm_dir "${BASE%/}/export_ddl${TS}")"
    OUT_SRC="默认时间戳(<BASE>/export_ddl<yyyyMMddHH24MISS>)"
fi

guard_rm() {
    local d="$1" depth
    case "$d" in
        ""|"/") log "ERROR: 拒绝在根目录执行清理：$d"; return 1 ;;
    esac
    if [ "$d" = "$(norm_dir "${HOME:-/nonexistent}")" ] \
       || [ "$d" = "$SCRIPT_DIR" ] || [ "$d" = "$(norm_dir "$BASE")" ]; then
        log "ERROR: 拒绝清理受保护目录（HOME / 脚本目录 / BASE）：$d"; return 1
    fi
    depth=$(printf '%s' "$d" | awk -F'/' '{print NF-1}')
    if [ "${depth:-0}" -lt 2 ]; then
        log "ERROR: 拒绝清理层级过浅的目录（至少 2 级）：$d"; return 1
    fi
    return 0
}

# 远端目录删除保护：路径过浅/命中保护区/名字不可疑时，跳过清理并提示，不影响导出结果
guard_rm_remote() {
    local d="$1" depth
    case "$d" in
        ""|"/") log "     [跳过清理] 拒绝删除远端根目录：'$d'"; return 1 ;;
    esac
    case "$d" in
        /home|/home/|/root|/root/|/tmp|/tmp/|/data|/data/|/opt|/opt/|/var|/var/|/usr|/usr/)
            log "     [跳过清理] 远端目录属于系统保护区：'$d'"; return 1 ;;
    esac
    case "$d" in
        *\"*|*\'*|*' '*|*'$'*|*'`'*) log "     [跳过清理] 远端目录含危险字符：'$d'"; return 1 ;;
    esac
    depth=$(printf '%s' "$d" | awk -F'/' '{print NF-1}')
    if [ "${depth:-0}" -lt 3 ]; then
        log "     [跳过清理] 远端目录层级过浅（需 >= 3 级）：'$d'"; return 1
    fi
    return 0
}

if [ -e "$OUT" ] && [ ! -d "$OUT" ]; then
    log "ERROR: 输出路径已存在且不是目录：$OUT"; exit 6
fi
OUT_EXIST=0
if [ -d "$OUT" ]; then
    OUT_EXIST=1
    if [ "$KEEP" -eq 0 ]; then
        guard_rm "$OUT" || {
            log "       如确需写入该目录，请加 -k/--keep 或改用 -o 指定其它路径"
            exit 6
        }
    fi
else
    mkdir -p "$OUT" 2>/dev/null || { log "ERROR: 无法创建本机目录 $OUT"; exit 6; }
fi
[ -w "$OUT" ] || { log "ERROR: 本机目录不可写 $OUT"; exit 6; }

# 运行日志先写临时文件：本机目录可能在回传前被清空重建
LOG_FILE="$(mktemp_u)" || LOG_FILE=""
: > "$LOG_FILE" 2>/dev/null || LOG_FILE=""
trap on_exit EXIT

log "=========================================================="
log " DDL 导出（SSH 远程 + scp 回传）"
log " 别名       : ${ALIAS}"
log " 目标主机   : ${DB_IP}"
if [ "$MODE" = "local" ]; then
    log " 执行方式   : --local（本机即数据库服务器）"
else
    log " 执行方式   : ssh ${SSH_USER}@${DB_IP}:${SSH_PORT}"
fi
log " 远端目录   : ${REMOTE_DIR}"
log " 本机目录   : ${OUT}  [${OUT_SRC}]"
log " 登录串     : ${DB_LOGIN}"
log " 远端清理   : $([ "$CLEAN_REMOTE" -eq 1 ] && echo '回传后删除' || echo '保留(--keep-remote)')"
log "=========================================================="

# ---------------------------------------------------------------------------
# 候选主机链：b 节点优先，a 节点兜底
#   同一个库有 a / b 两台机，判据见 node_pair：无论调用方传 a 名、a IP、b 名还是 b IP，
#   都归一到同一个库，然后固定把 b 节点排在最前。
#
#   为什么 b 优先：a 节点上出现过 GS-00332（备节点不开放本地 sysdba 应急连接），
#   b 节点可用性更好；b 若真的不通（互信/ zsql / 登录任一失败），会自动回退 a，
#   所以这个顺序只是「优先尝试」，不影响可用性。
#
#   两条网段（10.11.139.x / 10.11.144.x）都登记，避免换网段后判据失效。
#   额外备用节点可用 DDL_STANDBY_HOSTS="h2 h3" 追加到链尾。
# ---------------------------------------------------------------------------
# 输出 "b节点名 b节点IP"；认不出的节点返回空
node_pair() {
    case "$1" in
        10.11.139.111|10.11.144.111|pr-db-com-a|\
        10.11.139.112|10.11.144.112|pr-db-com-b) printf '%s\n' "pr-db-com-b 10.11.139.112" ;;
        10.11.139.114|10.11.144.114|pr-db-csa-a|\
        10.11.139.115|10.11.144.115|pr-db-csa-b) printf '%s\n' "pr-db-csa-b 10.11.139.115" ;;
        10.11.139.117|10.11.144.117|pr-db-plt-a|\
        10.11.139.118|10.11.144.118|pr-db-plt-b) printf '%s\n' "pr-db-plt-b 10.11.139.118" ;;
        10.11.139.120|10.11.144.120|pr-db-smc-a|\
        10.11.139.121|10.11.144.121|pr-db-smc-b) printf '%s\n' "pr-db-smc-b 10.11.139.121" ;;
        10.11.139.123|10.11.144.123|pr-db-his-a|\
        10.11.139.124|10.11.144.124|pr-db-his-b) printf '%s\n' "pr-db-his-b 10.11.139.124" ;;
    esac
}

target_chain() {
    local pair list
    pair="$(node_pair "$DB_IP")"
    if [ -n "$pair" ]; then
        list="${pair} ${DB_IP}"          # b 优先，调用方指定的节点兜底
    else
        list="$DB_IP"                    # 认不出的节点：原样单点，不强猜
    fi
    [ -n "${DDL_STANDBY_HOSTS:-}" ] && list="${list} ${DDL_STANDBY_HOSTS}"
    printf '%s\n' $list | awk '!seen[$0]++' | tr '\n' ' '
}

# 单节点三连检：ssh 互信 → zsql 存在 → 登录自测（只认这三项都过才算可用）
PROBE_WHY=""; PROBE_RC=2; PROBE_GS=""
probe_target() {
    PROBE_WHY=""; PROBE_RC=2; PROBE_GS=""
    if [ "$MODE" != "local" ]; then
        if ! ssh $SSH_OPTS -p "$SSH_PORT" "${SSH_USER}@${DB_IP}" true >/dev/null 2>&1; then
            PROBE_WHY="ssh 互信不通"; PROBE_RC=2; return 2
        fi
        log "[OK]   ssh 可用：${SSH_USER}@${DB_IP}"
    fi

    REMOTE_ZSQL="$(rlogin "command -v ${ZSQL_REMOTE} 2>/dev/null" | tr -d '\r' | grep -E '^/' | head -1)"
    if [ -z "$REMOTE_ZSQL" ]; then
        PROBE_WHY="找不到 ${ZSQL_REMOTE}（或返回的不是绝对路径）"; PROBE_RC=2; return 2
    fi
    log "[OK]   zsql : ${REMOTE_ZSQL}"

    TEST_OUT="$(echo "SELECT 1 FROM sys_dummy;" | zsql_do 2>&1 | tr -d '\r')"
    # 失败判定：出现 GS-xxxxx 错误码，或输出里根本没有结果集（命令行异常/连不上实例）
    if printf '%s\n' "$TEST_OUT" | grep -qE 'GS-[0-9]{5}' \
       || ! printf '%s\n' "$TEST_OUT" | grep -qiE 'rows? fetched|(^|[^0-9])1([^0-9]|$)'; then
        PROBE_GS="$(printf '%s\n' "$TEST_OUT" | grep -oE 'GS-[0-9]{5}[^,]*' | head -1)"
        PROBE_WHY="登录自测失败${PROBE_GS:+（${PROBE_GS}）}"; PROBE_RC=3
        [ "${DDL_DEBUG:-0}" = "1" ] && printf '%s\n' "$TEST_OUT" | log_block
        return 3
    fi
    log "[OK]   登录成功"
    return 0
}

# ---------------------------- ssh / zsql 环境检查 -----------------------------
TARGETS="$(target_chain)"
ORIG_IP="$DB_IP"
log " 候选主机   : ${TARGETS}"
SEL_RC=2; PICKED=""; LAST_WHY=""
for cand in $TARGETS; do
    DB_IP="$cand"
    log "--- 检查目标机 ${DB_IP} ---"
    if probe_target; then PICKED="$DB_IP"; break; fi
    SEL_RC="$PROBE_RC"; LAST_WHY="$PROBE_WHY"
    log "[WARN] ${DB_IP} 不可用：${PROBE_WHY}"
done

if [ -z "$PICKED" ]; then
    log "ERROR: 所有候选主机均不可用：${TARGETS}"
    log "       最后失败原因：${LAST_WHY}"
    log "       常见原因："
    log "       1) ssh 互信未建立——ssh-copy-id -p ${SSH_PORT} ${SSH_USER}@${DB_IP}"
    log "       2) SYS 不允许远程登录（GS-01000）—— 应 ssh 到本机后以 / as SYSDBA 登录"
    log "       3) 实例未启动或该节点为备机（GS-00332 本地应急连接被拒）"
    log "       4) DB_LOGIN 与实际认证方式不符（可用 DB_LOGIN='user/pass@127.0.0.1:1888'）"
    log "       5) omm 环境变量未加载（zsql 依赖 GSDB_HOME / LD_LIBRARY_PATH）"
    exit "$SEL_RC"
fi

DB_IP="$PICKED"
if [ "$DB_IP" != "$ORIG_IP" ]; then
    log "[INFO] 改用目标机 ${DB_IP}（指定 ${ORIG_IP} 未采用：b 节点优先或该机不可用）"
else
    log "[INFO] 使用目标机 ${DB_IP}"
fi

rsh "mkdir -p '${REMOTE_DIR}' && chmod 700 '${REMOTE_DIR}'" \
    || { log "ERROR: 目标机创建目录失败：${REMOTE_DIR}"; exit 2; }

# ---------------------------- 确定 schema ------------------------------------
if [ -n "$SCHEMAS_ARG" ]; then
    SCHEMAS="$SCHEMAS_ARG"
else
    SCHEMAS="$(schemas_of "$ALIAS")"
fi

if [ -z "$SCHEMAS" ]; then
    log ""
    log "--- 别名 ${ALIAS} 未登记 schema，自动发现 ---"
    # ★ 2026-11-21 修复 his(rc=4) 的根因：
    #   旧 SQL 是 `SELECT owner, COUNT(*)`，zsql 输出是「按列对齐的空格排版」而不是管道分隔，
    #   后续 awk -F'|' 拿到 NF=1 直接过滤掉所有行 → 自动发现恒为空 → exit 4。
    #   现在让 SQL 自己拼出 `owner|计数`，解析不再依赖 zsql 的排版格式。
    #   两条候选 SQL 依次尝试（ADM_TABLES 取不到就退到 ADM_OBJECTS），任一有结果即用。
    SCHEMAS=""
    DISC_OUT=""
    for disc_sql in \
        "SELECT owner || '|' || COUNT(*) FROM ADM_TABLES WHERE owner NOT IN ('SYS','OMM','PUBLIC','GAUSSDB_OM') GROUP BY owner ORDER BY 1;" \
        "SELECT owner || '|' || COUNT(*) FROM ADM_OBJECTS WHERE owner NOT IN ('SYS','OMM','PUBLIC','GAUSSDB_OM') GROUP BY owner ORDER BY 1;"
    do
        DISC_OUT="$(echo "$disc_sql" | zsql_do 2>&1 | tr -d '\r')"
        printf '%s\n' "$DISC_OUT" | log_block
        SCHEMAS="$(printf '%s\n' "$DISC_OUT" | awk -F'|' '
            NF >= 2 {
                gsub(/^[ \t]+|[ \t]+$/, "", $1);
                gsub(/^[ \t]+|[ \t]+$/, "", $2);
                if ($1 ~ /^[A-Z][A-Z0-9_$#]*$/ && $1 !~ /^(OWNER|TAB_CNT|OBJ_TYPE|CNT|TABLE|INDEX|VIEW)$/ \
                    && $2 ~ /^[0-9]+$/) print $1
            }' | awk '!seen[$0]++' | tr '\n' ' ')"
        [ -n "$SCHEMAS" ] && break
        log "[WARN] 该发现语句未取到 schema，换下一条"
    done
    if [ -z "$SCHEMAS" ]; then
        log "ERROR: 自动发现失败（两条 SQL 均无结果），请显式传入 schema 列表"
        log "       用法：./export_ddl.sh ${ALIAS} ${DB_IP} -s 'SCHEMA1 SCHEMA2'"
        exit 4
    fi
    log " 自动发现结果：$SCHEMAS"
fi

for s in $SCHEMAS; do
    printf '%s' "$s" | grep -Eq '^[A-Za-z_][A-Za-z0-9_$#]*$' \
        || arg_error "schema 名含非法字符：'$s'"
done

log ""
log " 目标 schema: $SCHEMAS"
log ""

# ---------------------------- 逐 schema 远端导出 ------------------------------
FAIL=0
SIZE_MAP="$(mktemp_u)"; OK_LIST="$(mktemp_u)"

for s in $SCHEMAS; do
    log "--- [${s}] 开始 $(date '+%H:%M:%S') ---"

    # SYS 走专用分支：按表导 DDL + 逐表导 CSV（见 export_sys）
    if [ "$s" = "SYS" ]; then
        export_sys
        continue
    fi

    RPATH="${REMOTE_DIR}/${s}"
    RLOG="${REMOTE_DIR}/${s}.log"
    rsh "rm -f '${RPATH}' '${RLOG}'" >/dev/null 2>&1 || true

    EXP_SQL="EXP USERS=${s} CONTENT=METADATA_ONLY FILETYPE=TXT SKIP_COMMENTS=N LOG=\"${RLOG}\" FILE=\"${RPATH}\";"
    EXP_OUT="$(printf '%s\n' "$EXP_SQL" | zsql_do 2>&1 | tr -d '\r')"

    if printf '%s\n' "$EXP_OUT" | grep -qE 'GS-[0-9]{5}'; then
        log "    [失败] 远端返回错误："
        printf '%s\n' "$EXP_OUT" | grep -E 'GS-[0-9]{5}' | head -3 | log_block "      "
        FAIL=$((FAIL+1)); continue
    fi

    RSIZE="$(rsh "wc -c < '${RPATH}' 2>/dev/null" | tr -d ' \r' | head -1)"
    RSIZE="${RSIZE//[!0-9]/}"
    if [ -z "$RSIZE" ] || [ "$RSIZE" -le 0 ]; then
        log "    [失败] 远端未生成 ${RPATH}"
        printf '%s\n' "$EXP_OUT" | tail -5 | log_block "      "
        FAIL=$((FAIL+1)); continue
    fi

    RTB="$(rsh "grep -c 'CREATE TABLE' '${RPATH}' 2>/dev/null" | tr -d ' \r' | head -1)"
    RIX="$(rsh "grep -c 'CREATE.*INDEX' '${RPATH}' 2>/dev/null" | tr -d ' \r' | head -1)"
    RTB="${RTB//[!0-9]/}"; RIX="${RIX//[!0-9]/}"
    log "    [完成] ${s}  $(( RSIZE / 1024 )) KB | TABLE ${RTB:-0} | INDEX ${RIX:-0}"
    printf '%s %s %s %s\n' "$s" "$RSIZE" "${RTB:-0}" "${RIX:-0}" >> "$SIZE_MAP"
    printf '%s\n' "$s" >> "$OK_LIST"
done

# ---------------------------- 字典基线 ---------------------------------------
INLIST=$(echo $SCHEMAS | sed "s/ /','/g")
log ""
log "--- 字典基线（对账用）---"
OBJ_OUT="$(echo "SELECT 'TABLE' AS obj_type, owner, COUNT(*) AS cnt FROM ADM_TABLES
 WHERE owner IN ('${INLIST}') GROUP BY owner
UNION ALL
SELECT 'INDEX', owner, COUNT(*) FROM ADM_INDEXES
 WHERE owner IN ('${INLIST}') GROUP BY owner
UNION ALL
SELECT 'VIEW', owner, COUNT(*) FROM ADM_VIEWS
 WHERE owner IN ('${INLIST}') GROUP BY owner
 ORDER BY 1, 2;" | zsql_do 2>&1 | tr -d '\r')"
printf '%s\n' "$OBJ_OUT" | log_block
# 注意：不在此处写 ${OUT}/_objcount.txt —— 回传阶段可能清空重建 $OUT，
# 提前写会被自己删掉；统一在回传/合并完成后落盘

# ---------------------------- 回传 -------------------------------------------
PULL_OK=0
if [ -s "$OK_LIST" ]; then
    log ""
    log "--- 回传本机（导出成功者）---"

    # 到这里才动旧数据：先按 -k/-o 规则处理已存在目录
    if [ "$OUT_EXIST" -eq 1 ]; then
        if [ "$KEEP" -eq 1 ]; then
            log "     [保留] 本机目录已存在，未清空：${OUT}"
        else
            log "     [清理] 清空本机目录后回传：${OUT}"
            rm -rf -- "$OUT" && mkdir -p "$OUT" || { log "ERROR: 清空本机目录失败：$OUT"; exit 6; }
        fi
    fi

    while read -r s; do
        [ -z "$s" ] && continue
        if rcopy "${REMOTE_DIR}/${s}" "${OUT}/${s}"; then
            L_SIZE="$(wc -c < "${OUT}/${s}" | tr -d ' \r')"
            R_SIZE="$(awk -v k="$s" '$1==k {print $2}' "$SIZE_MAP")"
            if [ "${L_SIZE:-0}" -ne "${R_SIZE:-0}" ]; then
                log "     [失败] ${s} 回传字节不一致：远端 ${R_SIZE} / 本机 ${L_SIZE}"
                FAIL=$((FAIL+1)); continue
            fi
            log "     [OK]   ${s}  ${L_SIZE} 字节（一致）"
            PULL_OK=$((PULL_OK+1))
        else
            log "     [失败] scp 回传失败：${s}"
            FAIL=$((FAIL+1))
        fi
        # 日志文件有就一并带回，缺失不算失败
        rcopy "${REMOTE_DIR}/${s}.log" "${OUT}/${s}.log" 2>/dev/null || true
    done < "$OK_LIST"
fi

# ---------------------------- SYS 数据 CSV 并入 -------------------------------
# CSV 是本地生成的，暂存在 SYS_STAGE，必须在 $OUT 清空重建之后再并入
CSV_CNT=0
if [ -n "${SYS_STAGE:-}" ] && [ -d "${SYS_STAGE}/SYS_csv" ]; then
    mkdir -p "${OUT}/SYS_csv"
    cp -rf "${SYS_STAGE}/SYS_csv/." "${OUT}/SYS_csv/" 2>/dev/null || true
    CSV_CNT="$(find "${OUT}/SYS_csv" -maxdepth 1 -name '*.csv' 2>/dev/null | wc -l | tr -d ' ')"
    log ""
    log "--- 合并 SYS 表数据 CSV ---"
    log "     [OK]   ${OUT}/SYS_csv  ${CSV_CNT} 个 CSV（含 _manifest.tsv / _README.txt）"
    [ "${CSV_CNT:-0}" -eq 0 ] && log "     [WARN] SYS_csv 下没有 CSV 文件，检查 SYS_CSV_EXCLUDE 或导出错误"
fi

# _objcount 落盘放在清空/合并之后，避免被回传前的清空动作删掉
[ -n "${OBJ_OUT:-}" ] && printf '%s\n' "$OBJ_OUT" > "${OUT}/_objcount.txt"

# ---------------------------- 摘要 -------------------------------------------
{
    echo "alias   : $ALIAS"
    echo "host    : $DB_IP"
    echo "mode    : $([ "$MODE" = "local" ] && echo local || echo "ssh ${SSH_USER}@${DB_IP}:${SSH_PORT}")"
    echo "time    : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "remote  : $REMOTE_DIR"
    echo "outdir  : $OUT"
    echo "clean   : $([ "$KEEP" -eq 1 ] && echo keep || echo rebuild)"
    echo "schemas : $SCHEMAS"
    echo "failed  : $FAIL"
    echo ""
    for s in $SCHEMAS; do
        [ -f "$OUT/$s" ] || continue
        printf '%-14s TABLE=%-5s INDEX=%-5s SIZE=%s\n' "$s" \
            "$(grep -c 'CREATE TABLE' "$OUT/$s" 2>/dev/null || true)" \
            "$(grep -c 'CREATE.*INDEX' "$OUT/$s" 2>/dev/null || true)" \
            "$(du -h "$OUT/$s" | cut -f1)"
    done
    if [ -d "${OUT}/SYS_csv" ]; then
        printf '%-14s CSV=%-5s SIZE=%s\n' "SYS_csv" \
            "$(find "${OUT}/SYS_csv" -maxdepth 1 -name '*.csv' 2>/dev/null | wc -l | tr -d ' ')" \
            "$(du -sh "${OUT}/SYS_csv" 2>/dev/null | cut -f1)"
    fi
} | tee "${OUT}/_summary.txt"

# ---------------------------- 远端清理 ---------------------------------------
if [ "$CLEAN_REMOTE" -eq 1 ]; then
    if guard_rm_remote "$REMOTE_DIR"; then
        if rsh "rm -rf '${REMOTE_DIR}'" >/dev/null 2>&1; then
            log "--- 已删除远端工作目录：${REMOTE_DIR} ---"
        else
            log "[WARN] 远端目录删除失败（权限或占用），请手工清理：${REMOTE_DIR}"
        fi
    else
        log "     远端目录未删除，请确认后手工清理：${REMOTE_DIR}"
    fi
else
    log "--- 远端保留：${REMOTE_DIR}（--keep-remote）---"
fi

log ""
log "=========================================================="
log " 完成：失败 ${FAIL} 个，回传成功 ${PULL_OK} 个"
log " 路径：$OUT"
log " 日志：${OUT}/_run.log"
log "=========================================================="
[ -n "$SCHEMAS" ] && log "抽验：head -60 $OUT/${SCHEMAS%% *}"
[ "$FAIL" -eq 0 ] && exit 0 || exit 8

#!/bin/bash
# =============================================================================
#  collect_k8s_ibs_err.sh — CSAPP PR 环境 K8s 应用错误日志采集
#
#  部署位置 : pr-k8m01 (10.11.139.80)  /home/bservice/collect_k8s_ibs_err.sh
#  执行者   : bservice（需已配好 kubectl 的 kubeconfig）
#  调用者   : pr-k8s01 上的 generatePRk8sLog.sh（ssh 调用，scp 回收产物）
#
#  用法
#    bash collect_k8s_ibs_err.sh                        # 采 ibs 命名空间最近 6h
#    bash collect_k8s_ibs_err.sh -t 2h                   # 最近 2 小时
#    bash collect_k8s_ibs_err.sh -n ibs -t 7d -o /tmp    # 指定命名空间/时间窗/输出目录
#    bash collect_k8s_ibs_err.sh -t ""                   # 空串 = 全量（不加 --since）
#    bash collect_k8s_ibs_err.sh -k /usr/bin/kubectl     # 指定 kubectl 路径
#    bash collect_k8s_ibs_err.sh -h                      # 帮助
#
#  产出（OUT_DIR 下，默认 $HOME/k8s_err_collect）
#    k8s_<ns>_errResult.log     人读：Pod 清单 + 逐 Pod 状态 + ERROR 过滤结果 + 汇总
#    k8s_<ns>_errResult.tsv     机读：pod / status / restarts / matched / result / note
#    k8s_<ns>_dbscan.log        数据库异常明细（按 Pod 分组，每 Pod 最多 DB_SAMPLE_MAX 条）
#    k8s_<ns>_dbscan.tsv        机读：pod / db_hits / updates_ok / updates_zero
#    k8s_<ns>_errResult.zip     以上四个文件的压缩包（-j 去路径，每次重建不追加）
#    末几行固定打印 OUT_LOG= / OUT_TSV= / OUT_DBSCAN= / OUT_DBSCAN_TSV= / OUT_ZIP= 供上层解析
#
#  数据库异常专项扫描（dbscan）
#    对每个 Pod 的**原始日志**（不是 ERROR 过滤结果）做一次 awk 遍历，统计：
#      · SQL 异常：SQLException / SQLSyntaxErrorException / PSQLException /
#                  BatchUpdateException / SQLTimeoutException / PersistenceException /
#                  BindingException / Error updating(或 querying) database
#      · GaussDB 错误码：GS-xxxxx（五位）
#      · Oracle 错误码：ORA-xxxxx（五位）
#      · 连接/事务：Connection is not available / CannotGetJdbcConnection /
#                  Communications link failure / Transaction rolled back / Deadlock /
#                  Lock wait / Duplicate key
#      · DML 执行结果：MyBatis 的 "Updates: 1"（成功）/ "Updates: 0"（影响零行）计数
#    ⚠️ 刻意排除 GaussConnectionImpl / HikariProxyConnection / "JDBC Connection ... will not be
#       managed" 这类**正常**日志 —— 它们每条 SQL 都会打，误判会把 3 万次成功 INSERT 当异常。
#
#  过滤规则（与附件原版一致，未改动）
#    匹配 ERROR（大小写无关）→ 保留前后 5 行上下文
#    → 排除 wrapError / ErrorReportValve / ERROR-level / HeapDumpOnOutOfMemoryError
#
#  与原版的差异（原版直接跑第二次会出脏数据，已在下面修正）
#    1) 打包前 rm -f 旧 zip —— zip 默认是追加，不删会把历史日志滚成一个巨包
#    2) zip -j 去掉 /tmp 绝对路径 —— 否则解压出 /tmp/... 整条目录
#    3) 支持 -t/--since 时间窗 —— 原版拉全量容器日志，长跑 Pod 上百 MB
#    4) 每个 Pod 落一行 [采集状态] + TSV —— 原版空段落无法区分「没错误」和「kubectl 失败」
#    5) 多容器 Pod（istio sidecar 等）自动逐容器取日志，合并进同一段落
#    6) 控制台告警走 stderr，stdout 保持干净（上层靠 stdout 抓 OUT_ZIP）
#
#  退出码：0 采集完成 | 1 有 Pod 采集失败或 Kubectl 异常 | 2 环境/参数错误
# =============================================================================

# 自举到 bash（被 sh 调用时也能跑）
if [ -z "${BASH_VERSION:-}" ]; then
    RB="$(command -v bash 2>/dev/null || echo /bin/bash)"
    exec "$RB" "$0" "$@"
fi

set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# ---------------------------------------------------------------------------
# 0. 默认参数
# ---------------------------------------------------------------------------
NAMESPACE="${NAMESPACE:-ibs}"
SINCE="${SINCE-6h}"                  # 空串 = 全量；默认 6h
OUT_DIR="${OUT_DIR:-${HOME:-/tmp}/k8s_err_collect}"
KUBECTL="${KUBECTL:-kubectl}"
CTX="${CTX:-5}"                      # grep -C 上下文行数
EXCLUDE_RE='wrapError|ErrorReportValve|ERROR-level|HeapDumpOnOutOfMemoryError'

usage() {
    awk 'NR>1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next } else { exit } }' "$0"
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        -n|--ns)      NAMESPACE="${2:-}"; shift 2 ;;
        -t|--since)   SINCE="${2-}"; shift 2 ;;
        -o|--out-dir) OUT_DIR="${2:-}"; shift 2 ;;
        -k|--kubectl) KUBECTL="${2:-}"; shift 2 ;;
        -h|--help)    usage ;;
        *) echo "未知参数：$1（-h 查看用法）" >&2; exit 2 ;;
    esac
done

[ -n "$NAMESPACE" ] || { echo "错误：命名空间不能为空" >&2; exit 2; }

OUT_LOG="${OUT_DIR}/k8s_${NAMESPACE}_errResult.log"
OUT_TSV="${OUT_DIR}/k8s_${NAMESPACE}_errResult.tsv"
OUT_ZIP="${OUT_DIR}/k8s_${NAMESPACE}_errResult.zip"
OUT_DBSCAN="${OUT_DIR}/k8s_${NAMESPACE}_dbscan.log"       # 数据库异常明细
OUT_DBSCAN_TSV="${OUT_DIR}/k8s_${NAMESPACE}_dbscan.tsv"   # 数据库异常机读统计
DB_SAMPLE_MAX="${DB_SAMPLE_MAX:-30}"                      # 每个 Pod 最多保留多少条样本

# ---------------------------------------------------------------------------
# 1. 环境检查
# ---------------------------------------------------------------------------
command -v "$KUBECTL" >/dev/null 2>&1 || {
    echo "错误：kubectl 不可用（$KUBECTL）。请确认 PATH 或 kubeconfig。" >&2
    exit 2
}

mkdir -p "$OUT_DIR" 2>/dev/null || { echo "错误：无法创建输出目录 $OUT_DIR" >&2; exit 2; }

PODS_TMP="${OUT_DIR}/.k8s_${NAMESPACE}_pods.$$"
trap 'rm -f "$PODS_TMP"' EXIT

# 每次重跑先清干净：zip 是追加模式，不删会把上一轮的日志滚进来。
# ⚠️ 关键：若历史文件的属主不是当前用户（典型是 root 在 /tmp 里留下的），
#    rm -f 会静默失败（-f 不报错），后面的 ">>" 也写不进去 —— 结果就是本轮产物
#    其实还是上一轮的旧日志，而压缩包照样打包发出，数据是假的。
#    所以必须先检查可写性，删不掉就明确报错退出，绝不静默降级。
check_writable() {
    local f="$1"
    if [ -e "$f" ] && [ ! -w "$f" ]; then
        echo "错误：$f 存在但当前用户不可写（属主 $(ls -l "$f" 2>/dev/null | awk '{print $3}')）。" >&2
        echo "      原因：历史文件由其他用户创建（常见于 /tmp 遗留）。" >&2
        echo "      处理：rm -f $f    （或换一个 -o 目录，默认已是 \$HOME/k8s_err_collect）" >&2
        exit 2
    fi
}
for _f in "$OUT_LOG" "$OUT_TSV" "$OUT_ZIP" "$OUT_DBSCAN" "$OUT_DBSCAN_TSV"; do check_writable "$_f"; done
rm -f "$OUT_LOG" "$OUT_TSV" "$OUT_ZIP" "$OUT_DBSCAN" "$OUT_DBSCAN_TSV"
for _f in "$OUT_LOG" "$OUT_TSV" "$OUT_DBSCAN" "$OUT_DBSCAN_TSV"; do
    if [ -e "$_f" ]; then
        echo "错误：无法删除旧文件 $_f（权限不足），已中止，避免产出旧数据冒充新数据。" >&2
        exit 2
    fi
done
: > "$OUT_LOG" || { echo "错误：无法写入 $OUT_LOG" >&2; exit 2; }
printf 'pod\tstatus\trestarts\tmatched\tresult\tnote\n' > "$OUT_TSV" \
    || { echo "错误：无法写入 $OUT_TSV" >&2; exit 2; }
: > "$OUT_DBSCAN" || { echo "错误：无法写入 $OUT_DBSCAN" >&2; exit 2; }
printf 'pod\tdb_hits\tupdates_ok\tupdates_zero\n' > "$OUT_DBSCAN_TSV" \
    || { echo "错误：无法写入 $OUT_DBSCAN_TSV" >&2; exit 2; }

# ---------------------------------------------------------------------------
# 2. Pod 清单
# ---------------------------------------------------------------------------
raw_po="$($KUBECTL get po -n "$NAMESPACE" -o wide --no-headers 2>&1)"
po_rc=$?
if [ $po_rc -ne 0 ]; then
    # -o wide / --no-headers 不被支持时回退
    raw_po="$($KUBECTL get po -n "$NAMESPACE" --no-headers 2>&1)"
    po_rc=$?
fi
if [ $po_rc -ne 0 ]; then
    echo "错误：kubectl get po -n ${NAMESPACE} 失败（rc=${po_rc}）：" >&2
    printf '%s\n' "$raw_po" >&2
    exit 1
fi

# NAME READY STATUS RESTARTS AGE ... → 取 1/3/4 列
# 老版本 kubectl 不认 --no-headers 时会带表头，这里一并过滤掉 NAME 行
printf '%s\n' "$raw_po" | awk 'NF>=4 && $1!="NAME" {print $1"\t"$3"\t"$4}' > "$PODS_TMP"

POD_TOTAL="$(grep -c . "$PODS_TMP" 2>/dev/null)"
[ -n "$POD_TOTAL" ] || POD_TOTAL=0

{
    echo "==================== 采集开始 ===================="
    echo "执行主机：$(hostname 2>/dev/null) ($(hostname -i 2>/dev/null))"
    echo "命名空间：${NAMESPACE}"
    echo "执行时间：$(date '+%Y-%m-%d %H:%M:%S')"
    if [ -n "$SINCE" ]; then
        echo "日志时间窗：--since=${SINCE}"
    else
        echo "日志时间窗：全量（未限制）"
    fi
    echo "过滤规则：匹配 ERROR，保留前后 ${CTX} 行，排除 wrapError / ErrorReportValve / ERROR-level / HeapDumpOnOutOfMemoryError"
    echo "Pod 总数：${POD_TOTAL}"
    echo ""
    echo "==================== Pod 清单 ===================="
    echo "NAME  READY  STATUS  RESTARTS  AGE ..."
    printf '%s\n' "$raw_po"
    echo ""
} >> "$OUT_LOG"

# ---------------------------------------------------------------------------
# 3. 单个 Pod 取日志（含多容器回退）
# ---------------------------------------------------------------------------
fetch_logs() {
    local pod="$1" out lrc cs c one rc=0
    if [ -n "$SINCE" ]; then
        out="$($KUBECTL logs -n "$NAMESPACE" "$pod" --since="$SINCE" 2>/dev/null)"; lrc=$?
    else
        out="$($KUBECTL logs -n "$NAMESPACE" "$pod" 2>/dev/null)"; lrc=$?
    fi
    if [ $lrc -eq 0 ]; then
        printf '%s\n' "$out"
        return 0
    fi
    # 失败常见原因：Pod 多容器必须指定 -c。逐个容器取，合并输出
    cs="$($KUBECTL get po -n "$NAMESPACE" "$pod" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null)"
    [ -z "$cs" ] && return 1
    for c in $cs; do
        if [ -n "$SINCE" ]; then
            one="$($KUBECTL logs -n "$NAMESPACE" "$pod" -c "$c" --since="$SINCE" 2>/dev/null)"
        else
            one="$($KUBECTL logs -n "$NAMESPACE" "$pod" -c "$c" 2>/dev/null)"
        fi
        [ $? -ne 0 ] && { rc=1; continue; }
        printf '%s\n' "----- [container: ${c}] -----"
        printf '%s\n' "$one"
    done
    return $rc
}

# ---------------------------------------------------------------------------
# 4. 逐 Pod 采集
# ---------------------------------------------------------------------------
TOTAL=0; BAD=0; FAIL=0; WITERR=0; LINES=0
DB_TOTAL=0; UPD_OK=0; UPD_ZERO=0

while IFS=$'\t' read -r pod status restarts; do
    [ -z "${pod:-}" ] && continue
    TOTAL=$((TOTAL+1))
    [ -n "${restarts:-}" ] || restarts="-"

    # 异常判定：STATUS 不是 Running/Completed，或重启次数 > 0
    is_bad=0
    case "$status" in
        Running|Completed|Succeeded) ;;
        *) is_bad=1 ;;
    esac
    [ "$restarts" != "-" ] && [ "$restarts" -gt 0 ] 2>/dev/null && is_bad=1
    if [ "$is_bad" = "1" ]; then
        BAD=$((BAD+1))
        printf '\033[31m【告警】异常Pod：%s 当前状态：%s 重启次数：%s\033[0m\n' \
            "$pod" "$status" "$restarts" >&2
    fi

    {
        echo "##################################################"
        echo "【当前Pod】${pod} 状态：${status} 重启次数：${restarts}"
        echo "##################################################"
    } >> "$OUT_LOG"

    raw="$(fetch_logs "$pod")"
    lrc=$?

    if [ $lrc -ne 0 ]; then
        FAIL=$((FAIL+1))
        echo "[日志内容] kubectl logs 获取失败（rc=${lrc}），该 Pod 无日志可分析" >> "$OUT_LOG"
        printf '[采集状态] %s 匹配行数=- 采集结果=FAIL 说明=kubectl%%20logs%%20rc%%3D%s\n' \
            "$pod" "$lrc" >> "$OUT_LOG"
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$pod" "$status" "$restarts" "-" "FAIL" "kubectl logs rc=$lrc" >> "$OUT_TSV"
        printf '%s\t-\t-\t-\n' "$pod" >> "$OUT_DBSCAN_TSV"
    else
        filtered="$(printf '%s\n' "$raw" | grep -i 'ERROR' -C "$CTX" 2>/dev/null | grep -vE "$EXCLUDE_RE")"
        matched="$(printf '%s\n' "$filtered" | grep -c . 2>/dev/null || true)"
        [ -n "$matched" ] || matched=0

        # --- 数据库异常专项扫描 -------------------------------------------------
        # 数据源是「原始日志」而不是 ERROR 过滤结果：数据库异常可能不在 ERROR 上下文里
        # （MyBatis 的 PersistenceException 有时被上层 catch 后只打 WARN）。
        # 只做一次 awk 遍历，同时完成：命中计数 + 取样 + DML 执行结果统计。
        # ⚠️ 关键词刻意排除 GaussConnectionImpl / HikariProxyConnection / "JDBC Connection ...
        #    will not be managed" 这类**正常**日志 —— 否则每条 INSERT 都会被误判成异常。
        #    实测 api-cbs 一次 INSERT 会产生 1 条 GaussConnectionImpl 日志，误判会炸成 3 万条。
        dbres="$(printf '%s\n' "$raw" | awk -v pod="$pod" -v maxs="$DB_SAMPLE_MAX" -v det="$OUT_DBSCAN" '
            {
                low = tolower($0)
                hit = 0
                if (low ~ /sqlexception|sqlsyntaxerrorexception|psqlexception|batchupdateexception|sqltimeoutexception/) hit = 1
                if (low ~ /error updating database|error querying database|could not set parameters|persistenceexception|bindingexception/) hit = 1
                if (low ~ /connection is not available|cannotgetjdbcconnection|communications link failure/) hit = 1
                if (low ~ /transaction rolled back|deadlock|lock wait|duplicate key|invalid transaction|could not execute statement/) hit = 1
                if ($0 ~ /GS-[0-9][0-9][0-9][0-9][0-9]/) hit = 1
                if ($0 ~ /ORA-[0-9][0-9][0-9][0-9][0-9]/)  hit = 1
                if (hit) {
                    c++
                    if (c <= maxs) printf "[%s] %s\n", pod, $0 >> det
                }
                if (index($0, "Updates: 1") > 0) u1++
                if (index($0, "Updates: 0") > 0) u0++
            }
            END { printf "%d %d %d\n", c+0, u1+0, u0+0 }')"
        read -r db_n db_u1 db_u0 <<<"${dbres:-0 0 0}"
        [ -n "${db_n:-}" ]  || db_n=0
        [ -n "${db_u1:-}" ] || db_u1=0
        [ -n "${db_u0:-}" ] || db_u0=0
        DB_TOTAL=$((DB_TOTAL+db_n))
        UPD_OK=$((UPD_OK+db_u1))
        UPD_ZERO=$((UPD_ZERO+db_u0))
        printf '%s\t%s\t%s\t%s\n' "$pod" "$db_n" "$db_u1" "$db_u0" >> "$OUT_DBSCAN_TSV"

        if [ "$matched" -gt 0 ]; then
            WITERR=$((WITERR+1))
            LINES=$((LINES+matched))
            printf '%s\n' "$filtered" >> "$OUT_LOG"
        else
            echo "（无 ERROR 匹配）" >> "$OUT_LOG"
        fi
        printf '[采集状态] %s 匹配行数=%s 采集结果=OK 说明=含上下文行数\n' "$pod" "$matched" >> "$OUT_LOG"
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$pod" "$status" "$restarts" "$matched" "OK" "" >> "$OUT_TSV"
    fi

    printf '\n------------------- %s 检索结束 -------------------\n\n' "$pod" >> "$OUT_LOG"
done < "$PODS_TMP"

# ---------------------------------------------------------------------------
# 5. 汇总
# ---------------------------------------------------------------------------
{
    echo "==================== 采集汇总 ===================="
    echo "命名空间：${NAMESPACE}"
    echo "Pod 总数：${TOTAL}"
    echo "异常 Pod 数：${BAD}"
    echo "采集失败数：${FAIL}"
    echo "有 ERROR 的 Pod 数：${WITERR}"
    echo "匹配总行数：${LINES}"
    echo "restarts_top:"
    awk -F'\t' 'NR>1 && $3 ~ /^[0-9]+$/ && $3+0>0 {printf "  %s  %s\n", $3, $1}' "$OUT_TSV" \
        | sort -rn | head -5
    echo ""
    echo "---------- 数据库异常专项 ----------"
    echo "db_exception_hits: ${DB_TOTAL}"
    echo "dml_updates_ok: ${UPD_OK}"
    echo "dml_updates_zero: ${UPD_ZERO}"
    if [ "$DB_TOTAL" -gt 0 ]; then
        echo "db_top_pods:"
        awk -F'\t' 'NR>1 && $2 ~ /^[0-9]+$/ && $2+0>0 {printf "  %s  %s\n", $2, $1}' "$OUT_DBSCAN_TSV" \
            | sort -rn | head -10
    fi
    echo "==================== 全部Pod采集完成 ===================="
} >> "$OUT_LOG"

echo "采集完成：Pod ${TOTAL} 个，异常 ${BAD} 个，采集失败 ${FAIL} 个，有 ERROR ${WITERR} 个，匹配 ${LINES} 行"
echo "数据库异常：命中 ${DB_TOTAL} 行 | DML 成功 ${UPD_OK} / 影响0行 ${UPD_ZERO}"

# ---------------------------------------------------------------------------
# 6. 打包（每次重建，绝不追加）
# ---------------------------------------------------------------------------
# 打包前最后一道闸：确认日志里确实有本次执行时间，否则说明写入没生效（旧文件冒充新数据）
if ! grep -qF "执行时间：$(date '+%Y-%m-%d')" "$OUT_LOG" 2>/dev/null; then
    echo "错误：日志 $OUT_LOG 中找不到本次执行时间，写入未生效，拒绝打包（避免发出旧数据）" >&2
    exit 2
fi

ZIP_OK=0
if command -v zip >/dev/null 2>&1; then
    ( cd "$OUT_DIR" \
      && rm -f "$(basename "$OUT_ZIP")" \
      && zip -j -9 "$(basename "$OUT_ZIP")" \
             "$(basename "$OUT_LOG")" "$(basename "$OUT_TSV")" \
             "$(basename "$OUT_DBSCAN")" "$(basename "$OUT_DBSCAN_TSV")" >/dev/null 2>&1 )
    [ $? -eq 0 ] && [ -s "$OUT_ZIP" ] && ZIP_OK=1
fi
if [ "$ZIP_OK" -ne 1 ]; then
    # 无 zip 或打包失败：回退 tar.gz，上层按 OUT_ZIP 自适应
    OUT_ZIP="${OUT_DIR}/k8s_${NAMESPACE}_errResult.tar.gz"
    rm -f "$OUT_ZIP"
    tar -czf "$OUT_ZIP" -C "$OUT_DIR" \
        "$(basename "$OUT_LOG")" "$(basename "$OUT_TSV")" \
        "$(basename "$OUT_DBSCAN")" "$(basename "$OUT_DBSCAN_TSV")" 2>/dev/null \
        && ZIP_OK=1
fi

if [ "$ZIP_OK" -ne 1 ]; then
    echo "错误：打包失败（zip 与 tar 均不可用）" >&2
    exit 1
fi

# stdout 只留这三行给上层解析
echo "OUT_LOG=${OUT_LOG}"
echo "OUT_TSV=${OUT_TSV}"
echo "OUT_DBSCAN=${OUT_DBSCAN}"
echo "OUT_DBSCAN_TSV=${OUT_DBSCAN_TSV}"
echo "OUT_ZIP=${OUT_ZIP}"
echo "OUT_SIZE=$(wc -c < "$OUT_ZIP" 2>/dev/null | tr -d ' ')"

[ "$FAIL" -gt 0 ] && exit 1
exit 0

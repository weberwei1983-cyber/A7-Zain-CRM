#!/bin/bash
# =============================================================================
#  export_wsr.sh 端到端模拟测试
#
#  用 bin/ssh、bin/scp、bin/zsql 三个 mock 把「执行服务器 + 目标数据库机」整条
#  链路模拟出来，验证脚本的参数解析、快照定位、报告生成、回传校验、异常分支。
#
#  运行：bash tests/suse12_sim/run_tests.sh
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/export_wsr.sh"
WORK="$HERE/work"

export MOCK_BIN="$HERE/bin"
export MOCK_ROOT="$WORK/remote"
export PATH="$MOCK_BIN:$PATH"          # 关键：让脚本调用到 mock 的 ssh/scp
LOCAL="$WORK/local"
SNAP_FILE="$WORK/snapshots_normal.txt"
SNAP_RESTART="$WORK/snapshots_restart.txt"

rm -rf "$WORK"
mkdir -p "$MOCK_ROOT/home/omm" "$LOCAL" "$WORK/out"

# ---------------------------------------------------------------------------
# 生成模拟快照数据：30 分钟一个，2026-11-03 00:00 ~ 2026-11-07 00:00
# ---------------------------------------------------------------------------
gen_snaps() {
    local out="$1" restart_after="${2:-}"
    local id=100 d h m ts startup
    : > "$out"
    for d in 03 04 05 06; do
        for h in 00 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20 21 22 23; do
            for m in 00 30; do
                ts="202611${d}${h}${m}00"
                startup="20261101090000"
                if [ -n "$restart_after" ] && [ "$ts" -ge "$restart_after" ]; then
                    startup="20261105031200"     # 模拟 11-05 03:12 重启过库
                fi
                printf '%s|%s|%s\n' "$id" "$ts" "$startup" >> "$out"
                id=$((id+1))
            done
        done
    done
}
gen_snaps "$SNAP_FILE"
gen_snaps "$SNAP_RESTART" "20261105030000"

# 稀疏数据：每天只有一个快照，用来触发"区间内快照不足"
SNAP_DAILY="$WORK/snapshots_daily.txt"
: > "$SNAP_DAILY"
id=200
for d in 03 04 05 06; do
    printf '%s|202611%s000000|20261101090000\n' "$id" "$d" >> "$SNAP_DAILY"
    id=$((id+1))
done

echo "模拟数据：$(wc -l < "$SNAP_FILE" | tr -d ' ') 个快照（30 分钟粒度，11-03 00:00 ~ 11-07 00:00）"
echo "          mock 中任何含 FROM DUAL 的语句都会报 GS-00843（复现现场环境）"
echo
export MOCK_SNAPSHOT_FILE="$SNAP_FILE"     # 默认数据集；个别用例单独覆盖
export LOCAL_DIR="$LOCAL"                  # 被测脚本的本机输出目录

# ---------------------------------------------------------------------------
# 用例框架
# ---------------------------------------------------------------------------
TOTAL=0; PASS=0; FAIL=0; FAILED_LIST=""

case_run() {
    local name="$1" exp_rc="$2" exp_str="$3"; shift 3
    # ONLY 环境变量可只跑指定用例（这台机器上每个用例要几十秒，全量太慢）
    if [ -n "${ONLY:-}" ]; then
        case " $ONLY " in *" $name "*) : ;; *) return 0 ;; esac
    fi
    local envs=()
    while [ "$1" != "--" ]; do envs+=("$1"); shift; done
    shift

    TOTAL=$((TOTAL+1))
    local out="$WORK/out/$name.log" rc=0

    # 空数组在 bash 4.3 + set -u 下展开会报 unbound variable，这里分开处理
    if [ ${#envs[@]} -eq 0 ]; then
        bash "$SCRIPT" "$@" > "$out" 2>&1 < /dev/null
    else
        env "${envs[@]}" bash "$SCRIPT" "$@" > "$out" 2>&1 < /dev/null
    fi
    rc=$?

    local ok=1 why=""
    if [ "$exp_rc" = "0" ] && [ "$rc" -ne 0 ]; then ok=0; why="期望退出码 0，实际 $rc"; fi
    if [ "$exp_rc" = "1" ] && [ "$rc" -eq 0 ]; then ok=0; why="期望失败，实际成功($rc)"; fi
    if [ -n "$exp_str" ] && ! grep -q -- "$exp_str" "$out"; then
        ok=0; why="$why 输出中未找到「$exp_str」"
    fi

    if [ "$ok" = "1" ]; then
        PASS=$((PASS+1)); printf '  [PASS] %-16s rc=%s\n' "$name" "$rc"
    else
        FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST $name"
        printf '  [FAIL] %-16s %s\n' "$name" "$why"
        sed -n '$p' "$out" | sed 's/^/         ↳ /'
    fi
}

section() { printf '\n=== %s ===\n' "$1"; }

# 清掉上一次产物，保证用例之间互不干扰
clean_out() { rm -rf "${LOCAL:?}"/* 2>/dev/null; rm -rf "$MOCK_ROOT/home/omm/export_wsr" 2>/dev/null; }

# ---------------------------------------------------------------------------
section "1. 正常导出"
clean_out
case_run normal-113 0 "导出完成" -- com 10.11.139.113 2026110400 2026110500
F="$LOCAL/wsr_com_2026110400_2026110500.html"
if [ -s "$F" ]; then
    printf '  [PASS] 报告落地      %s（%s 字节）\n' "$(basename "$F")" "$(wc -c < "$F" | tr -d ' ')"
    PASS=$((PASS+1))
else
    printf '  [FAIL] 报告未落地：%s\n' "$F"; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST file-normal"
fi
TOTAL=$((TOTAL+1))

case_run normal-csa 0 "导出完成" -- csa 10.11.139.116 2026110400 2026110500
TOTAL=$((TOTAL+1))
if [ -s "$LOCAL/wsr_csa_2026110400_2026110500.html" ]; then
    printf '  [PASS] csa 报告命名正确\n'; PASS=$((PASS+1))
else
    printf '  [FAIL] csa 报告命名不符\n'; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST file-csa"
fi

# 校验关键断言：md5、快照区间
if grep -q 'md5 一致' "$WORK/out/normal-113.log"; then
    printf '  [PASS] md5 双端校验通过\n'; PASS=$((PASS+1))
else
    printf '  [FAIL] 未走 md5 校验\n'; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST md5"
fi
TOTAL=$((TOTAL+1))

if grep -qE '起快照时间：2026-11-04 00:00:00' "$WORK/out/normal-113.log" \
   && grep -qE '止快照时间：2026-11-05 00:00:00' "$WORK/out/normal-113.log"; then
    printf '  [PASS] 快照定位准确（11-04 00:00 ~ 11-05 00:00）\n'; PASS=$((PASS+1))
else
    printf '  [FAIL] 快照定位不符\n'; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST snap-range"
fi
TOTAL=$((TOTAL+1))

if grep -q '区间内快照数：49 个' "$WORK/out/normal-113.log"; then
    printf '  [PASS] 区间快照数 49 个\n'; PASS=$((PASS+1))
else
    printf '  [FAIL] 区间快照数不对\n'; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST snap-count"
fi
TOTAL=$((TOTAL+1))

# ---------------------------------------------------------------------------
section "2. 辅助模式"
case_run list-5 0 "最近 5 个快照" -- --list 10.11.139.113 5
TOTAL=$((TOTAL+1))
N=$(grep -c 'SNAP [0-9]' "$WORK/out/list-5.log" 2>/dev/null); N=${N:-0}
if [ "$N" -eq 5 ]; then printf '  [PASS] --list 输出 5 行\n'; PASS=$((PASS+1))
else printf '  [FAIL] --list 输出 %s 行\n' "$N"; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST list"; fi

clean_out
case_run snap-mode 0 "导出完成" -- smc 10.11.139.122 --snap 120 140
TOTAL=$((TOTAL+1))
if [ -s "$LOCAL/wsr_smc_snap_120_140.html" ]; then
    printf '  [PASS] --snap 命名 wsr_smc_snap_120_140.html\n'; PASS=$((PASS+1))
else
    printf '  [FAIL] --snap 命名不符\n'; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST snap-name"
fi

# ---------------------------------------------------------------------------
section "3. 快照定位异常"
case_run future 1 "之后没有可用快照" -- com 10.11.139.113 2027010100 2027010200
case_run too-old 1 "之前没有可用快照" -- com 10.11.139.113 2020010100 2020010200
case_run restart 1 "重启过" MOCK_SNAPSHOT_FILE="$SNAP_RESTART" -- com 10.11.139.113 2026110500 2026110600
case_run one-snap 1 "区间内快照不足" MOCK_SNAPSHOT_FILE="$SNAP_DAILY" -- com 10.11.139.113 2026110400 2026110401

# ---------------------------------------------------------------------------
section "4. WSR 生成异常"
case_run gs00601 1 "GS-00601" MOCK_WSR=gs00601 -- com 10.11.139.113 2026110400 2026110500
case_run build-failed 1 "Build failed" MOCK_WSR=build_failed -- com 10.11.139.113 2026110400 2026110500
case_run no-success 1 "Generation Success" MOCK_WSR=no_success -- com 10.11.139.113 2026110400 2026110500
case_run empty-file 1 "0 字节" MOCK_WSR=empty -- com 10.11.139.113 2026110400 2026110500

# ---------------------------------------------------------------------------
section "5. 回传异常"
case_run scp-trunc 1 "回传大小不一致" MOCK_SCP_TRUNC=1 -- com 10.11.139.113 2026110400 2026110500

# ---------------------------------------------------------------------------
section "6. 环境兼容分支"
case_run conn-strict 0 "登录方式" MOCK_CONN_STRICT=1 -- com 10.11.139.113 2026110400 2026110500
TOTAL=$((TOTAL+1))
if grep -q "登录方式：.*'/ as SYSDBA'" "$WORK/out/conn-strict.log"; then
    printf '  [PASS] 自动回退到单参数连接串\n'; PASS=$((PASS+1))
else
    printf '  [FAIL] 未回退到单参数连接串\n'; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST conn-quoted"
fi

case_run no-dual 0 "导出完成" -- com 10.11.139.113 2026110400 2026110500
TOTAL=$((TOTAL+1))
if grep -q '区间内快照数：49 个' "$WORK/out/no-dual.log"; then
    printf '  [PASS] 无 DUAL 环境下快照解析正常\n'; PASS=$((PASS+1))
else
    printf '  [FAIL] 快照解析失败\n'; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST no-dual"
fi

case_run startup-missing 0 "重启检查跳过" MOCK_STARTUP_MISSING=1 -- com 10.11.139.113 2026110400 2026110500

case_run no-zsql 1 "找不到 zsql" MOCK_NO_ZSQL=1 -- com 10.11.139.113 2026110400 2026110500
case_run ssh-down 1 "ssh 互信不通" MOCK_SSH_DOWN=1 -- com 10.11.139.113 2026110400 2026110500

# ---------------------------------------------------------------------------
section "7. 幂等 / 重复执行"
clean_out
case_run rerun-1st 0 "导出完成" -- com 10.11.139.113 2026110400 2026110500
case_run rerun-2nd 0 "已备份同名旧文件" -- com 10.11.139.113 2026110400 2026110500
TOTAL=$((TOTAL+1))
BAKN=$(ls "$LOCAL"/*.bak 2>/dev/null | wc -l | tr -d ' ')
if [ "$BAKN" -eq 1 ]; then printf '  [PASS] 同名旧报告已备份为 .bak\n'; PASS=$((PASS+1))
else printf '  [FAIL] .bak 备份数 %s\n' "$BAKN"; FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST bak"; fi

# ---------------------------------------------------------------------------
section "8. 参数校验"
case_run bad-month 1 "月份非法" -- com 10.11.139.113 2026130400 2026110500
case_run bad-day 1 "日期非法" -- com 10.11.139.113 2026114000 2026110500
case_run bad-hour 1 "小时非法" -- com 10.11.139.113 2026110424 2026110500
case_run reverse 1 "必须早于结束时间" -- com 10.11.139.113 2026110500 2026110400
case_run bad-alias 1 "只能包含字母" -- "c@s" 10.11.139.113 2026110400 2026110500
case_run bad-ip 1 "IP 不合法" -- com "10.11.139.113;rm" 2026110400 2026110500
case_run snap-reverse 1 "必须小于止快照号" -- com 10.11.139.113 --snap 200 100
case_run no-args 1 "用法" --

# ---------------------------------------------------------------------------
section "结果"
printf '  用例 %s 个：通过 %s，失败 %s\n' "$TOTAL" "$PASS" "$FAIL"
[ -n "$FAILED_LIST" ] && printf '  失败项:%s\n' "$FAILED_LIST"
echo "  详细日志：$WORK/out/"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1

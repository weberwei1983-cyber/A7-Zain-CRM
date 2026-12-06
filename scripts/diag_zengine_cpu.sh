#!/bin/bash
# ------------------------------------------------------------------
# 定位 GaussDB / openGauss (zengine) 高 CPU 线程对应的客户端 IP 与 SQL
# 用法: ./diag_zengine_cpu.sh [PORT] [DATA_DIR]
#      默认 PORT=1888  DATA_DIR=/opt/gaussdb/data/data_dn1
# 说明: 以 omm 用户执行（需能免密 gsql 本地登录）
# ------------------------------------------------------------------
set -u
PORT="${1:-1888}"
DATA_DIR="${2:-/opt/gaussdb/data/data_dn1}"

PID=$(pgrep -f "zengine open -D ${DATA_DIR}" | head -1)
if [ -z "${PID}" ]; then
    echo "未找到 zengine 进程 (DATA_DIR=${DATA_DIR})"
    exit 1
fi

A=/tmp/gs_act.$$; B=/tmp/gs_cpu.$$
trap 'rm -f "$A" "$A.s" "$B" "$B.raw"' EXIT

# 1) 会话侧：pid 即 OS 线程 ID(TID)，client_port 与 ss 的 Peer Port 一致
gsql -p "${PORT}" -d postgres -At -F'|' -c "
select pid,
       coalesce(client_addr::text,'-'),
       coalesce(client_port::text,'-'),
       coalesce(state,'-'),
       coalesce(round(extract(epoch from now()-query_start))::text,'0'),
       regexp_replace(coalesce(query,''), '\s+', ' ', 'g')
from pg_stat_activity;" > "$A" 2>/dev/null
sort "$A" > "$A.s"

# 2) 线程侧：CPU Top20
ps -L -p "${PID}" -o lwp=,pcpu=,comm= | sort -k2 -nr | head -20 > "$B.raw"
awk '{printf "%s|%s|%s\n",$1,$2,$3}' "$B.raw" | sort > "$B"

echo "=============================================================="
echo " zengine PID = ${PID}   PORT = ${PORT}   时间: $(date '+%F %T')"
echo "=============================================================="
echo
echo "--- [1] 高 CPU 线程 ⇄ 客户端连接（按 CPU 降序）---"
printf "%8s %8s %-16s %-6s %-11s %-7s %-9s %s\n" TID "CPU%" CLIENT_ADDR CPORT STATE SECS THREAD SQL
join -t'|' "$A.s" "$B" | awk -F'|' '{
    printf "%8s %7s%% %-16s %-6s %-11s %-7s %-9s %s\n", $1,$7,$2,$3,$4,$5,$8,substr($6,1,70)
}'

echo
echo "--- [2] 无客户端归属的高 CPU 线程（后台线程：pagewriter/walwriter/checkpointer/reaper/worker 等）---"
printf "%8s %8s %-12s\n" TID "CPU%" THREAD
awk -F'|' 'NR==FNR{seen[$1]=1;next} !($1 in seen){printf "%8s %7s%% %-12s\n",$1,$2,$3}' "$A" "$B"

echo
echo "--- [3] 客户端 IP 连接数汇总 ---"
gsql -p "${PORT}" -d postgres -At -F'|' -c "
select coalesce(client_addr::text,'<local>') as client,
       count(*) as total,
       count(*) filter (where state = 'active') as active
from pg_stat_activity
group by 1
order by 3 desc, 2 desc;"

echo
echo "提示: TID 可与 top -H -p ${PID} / /proc/${PID}/task/<TID>/comm 互相对照；"
echo "      ss -tnp | grep ${PID} 的 'Peer Address:Port' 中的端口 = 上表 CPORT。"

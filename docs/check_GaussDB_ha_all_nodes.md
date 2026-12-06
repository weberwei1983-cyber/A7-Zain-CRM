# check_GaussDB_ha_all_nodes.sh 使用说明

> A7 ZAIN CRM 五套 GaussDB（csa / com / smc / plt / his）主备角色与同步状态批量体检工具。
> 一次跑完 10 个节点，输出 HTML 报告并邮件发送，供日常巡检与故障复盘使用。

| 项    | 值                                                                        |
| ---- | ------------------------------------------------------------------------ |
| 脚本   | `check_GaussDB_ha_all_nodes.sh`（v2.5 / 2026-12-03）                       |
| 部署位置 | `/home/bservice/scripts/check_GaussDB_ha_all_nodes.sh`                   |
| 执行机  | `pr-k8s01`（10.11.139.85），用户 `bservice`                                   |
| 采集链路 | `bservice@pr-k8s01` --ssh--> `omm@<db-node>` --> `zsql '/ as SYSDBA'`    |
| 产物目录 | `/home/bservice/email/A7_Zain_CRM_GaussHACheck_<YYYYmmdd>_<HHMMSS>/`     |
| 依赖   | ssh（bservice→omm 免密）、zsql、zip、`smtp_send_email.sh` 或 `smtp_send_mail.sh` |

---

## 1. 它做什么

1. 对 10 个 DB 节点逐台执行 **SQL-5（角色自适应判定）**，一次拿回：实例名、角色、库状态、读写状态、链路数、回放延迟、结论。读写列在报告里着色：`READ WRITE` 绿标（可写）、`READ ONLY` 红标（不可写）。
2. 连不上的节点**自动留证**：原始输出落盘并在报告中展示；OS 侧信息（实例目录 + zengine 进程数）随每次采集一起返回，**10 台节点全部有数据**，连不上的节点也会带上。
3. **自动识别拓扑异常**（4 类，见第 8 节），不需要人对着表格推。
4. 生成 HTML 报告 → 打包 zip → 调 smtp 脚本发信。

### 为什么不用「必须是主库」那种 SQL

SQL-1 的口径是"本实例必须是 PRIMARY"，拿它 for 循环跑 10 个节点，5 台备机必然全报 `CRIT-本实例不是主库`，噪声会把真故障淹掉（2026-12-03 实测：plt-b 的真 CRIT 被 4 条备机噪声包住）。
本脚本用 **SQL-5**：按 `DATABASE_ROLE` 分流，主库判链路、备机判接收状态。

---

## 2. 快速开始

```bash
# 1) 部署
scp scripts/check_GaussDB_ha_all_nodes.sh bservice@10.11.139.85:/home/bservice/scripts/
ssh bservice@10.11.139.85 "chmod +x /home/bservice/scripts/check_GaussDB_ha_all_nodes.sh"

# 2) 先做跳转自检（不采集、不发信，只验证 ssh 这一跳和 zsql 路径）
~/scripts/check_GaussDB_ha_all_nodes.sh --diag

# 3) 只出报告不发信，确认报告内容正常
~/scripts/check_GaussDB_ha_all_nodes.sh -m

# 4) 正式跑（出报告 + 发信）
~/scripts/check_GaussDB_ha_all_nodes.sh
```

`--diag` 正常时的关键输出：

```
 ssh 版本 : OpenSSH_7.2p2, OpenSSL 1.0.2p-fips  14 Aug 2018
 指纹校验 : StrictHostKeyChecking=no（本机 ssh 不支持 accept-new，已自动降级）
 自检     : pr-db-csa-a 连通正常（远端 omm@pr-db-csa-a，zsql=/opt/gaussdb/app/zengine/bin/zsql）
```

---

## 3. 命令行参数

| 参数 | 说明 |
|---|---|
| （无） | 跑全部 10 个节点，出报告并**发信** |
| `-m` / `--no-mail` | 只出报告不发信（首次验证、调试用） |
| `--diag` | **只做跳转自检**：打印本机 whoami / ssh 版本 / 指纹策略，逐台打印远端 `whoami`、`command -v zsql`、执行体原始输出，然后退出。不采集、不发信 |
| `--os` | **兼容保留**。OS 探测自 v2.4 起已默认覆盖全部节点（随主采集返回，无额外开销），此参数只打一行提示 |
| `--mail-on-alarm` | 全绿时不发信（报告仍落盘），只在有 CRIT 或节点连不上时才发。**适合挂定时** |
| `-k N` / `--keep N` | 产物保留天数，默认 30 |
| `-h` / `--help` | 打印脚本头部说明 |
| `<host> ...` | 只查指定节点，如 `pr-db-plt-a pr-db-plt-b` |

---

## 4. 退出码

| 码 | 含义 |
|---|---|
| 0 | 全部 OK / WARN |
| 1 | 存在 CRIT |
| 2 | 存在连不上的节点 |
| 3 | 发信失败 |

优先级：发信失败 > CRIT > 连不上。可直接给监控/告警平台判读。

---

## 5. 配置项

### 5.1 优先级

`外部 export` > `config.env` > `脚本内置默认值`

配置文件查找顺序：`$CONFIG_ENV` → `${BIN_PATH}/config.env` → 脚本自身目录的 `config.env`。
默认 `BIN_PATH=/home/bservice/scripts`。

### 5.2 收件人

**收件人唯一定义处是 `config.env` 的 `RECP_LIST` 数组，脚本内不留副本。**

```bash
RECP_LIST=(
    weberwei1983@163.com
    someone@inspur.com
)
```

加人减人只改配置，不动脚本。临时覆盖用 `export HA_RECP_TO="a@x.com;b@y.com"`（分号分隔）。

### 5.3 可调参数

| 变量 | 默认值 | 说明 |
|---|---|---|
| `HA_SSH_USER` | `omm` | 远端登录用户 |
| `HA_SSH_TIMEOUT` | `8` | ssh 连接超时（秒） |
| `HA_CMD_TIMEOUT` | `45` | 单台 SQL 采集超时（秒） |
| `HA_OS_TIMEOUT` | `20` | 单台 OS 探测超时（秒） |
| `HA_DB_LOGIN` | `/ as SYSDBA` | zsql 登录串 |
| `KEEP_DAYS` | `30` | 产物保留天数 |
| `TASKNAME` | `A7_Zain_CRM_GaussHACheck_$(date +%Y%m%d_%H%M%S)` | 任务目录名 |
| `EMAIL_BASE` | `/home/bservice/email` | 产物根目录 |
| `EMAIL_SERVER_IP` | `10.11.200.212` | SMTP 服务器 |
| `EMAIL_FROM` | `MTN@mtn.com.sy` | 发件人 |

---

## 6. 产物与报告结构

### 6.1 任务目录

```
/home/bservice/email/A7_Zain_CRM_GaussHACheck_20261203_153642/
├── ha_check.html                      # 报告正文（同时作为邮件正文）
├── A7_Zain_CRM_GaussHACheck_*.zip     # 附件：报告 + 原始数据 + 失败留证 + 日志
├── ha_rows.txt                        # 逐节点采集结果（竖线分隔，便于二次处理）
├── rows.html                          # 明细表行的中间产物（渲染用，可忽略）
├── os_probe.txt                       # OS 侧信息（全部节点的实例目录 / 进程数）
├── anomaly.txt                        # 拓扑异常清单
├── fail/<host>.log                    # 采集失败节点的原始输出
├── log/<TASKNAME>.log                 # 完整运行日志（含 SMTP 原文）
└── .remote_payload.sh                 # 远端执行体（本地生成，不进 zip）
```

### 6.2 报告章节

自上而下的实际顺序（v2.3 起「待处理项」统一放在文末，正文先看状态、再看问题）：

| # | 区块 | 内容 |
|---|---|---|
| 1 | 顶部信息 | 采集时间、节点数、任务号、执行机、采集链路、ssh 版本、指纹策略 |
| 2 | 四个计数卡 | OK / WARN / CRIT / 连不上 |
| 3 | 结论横幅 | 一句话结论，颜色随严重程度变化；有 CRIT/连不上时指向文末 |
| 4 | 逐节点明细 | 10 行：HOST / INSTANCE / 角色 / 库状态 / 读写（`READ WRITE` 绿标、`READ ONLY` 红标）/ 链路 T-U-D-O / 回放延迟 / 判定 |
| 5 | OS 侧探测 | **全部节点**：实例目录（basename 列表）+ zengine 进程数 + 实例状态（运行中 / 无实例运行 / 未知） |
| 6 | 判读口径 | 把"什么算正常、什么算误报"写进报告，避免下次误判 |
| 7 | **拓扑异常**（文末） | 自动诊断出的问题清单（按原因归并，不刷屏） |
| 8 | **采集失败原始输出**（文末） | 每台失败节点的原始报错（等宽块）+ 读法对照 |

> 第 7、8 节仅在存在对应情况时出现；全绿时报告以「判读口径」收尾。

---

## 7. 判定口径（SQL-5）

### 7.1 主库（`DATABASE_ROLE = PRIMARY`）

按顺序命中第一条：

| 条件 | 判定 |
|---|---|
| `DATABASE_CONDITION <> NORMAL` | **CRIT** 库状态异常 |
| `OPEN_STATUS <> READ WRITE` | WARN 主库非读写 |
| `LINK_TOTAL = 0` | WARN 未配置备机链路（单机部署？） |
| `LINK_DOWN > 0` | **CRIT** 备机链路断连 |
| `LINK_UP = 0` 且 `LINK_OFF < LINK_TOTAL` | **CRIT** 链路已配置但未进入同步态 |
| `LINK_UP = 0` | WARN 链路全部未启用（NOT RUNNING / DEFER） |
| `MAX_REPLAY_LAG_MS >= 1800000` | **CRIT** 回放延迟超 30 分钟 |
| `MAX_REPLAY_LAG_MS >= 300000` | WARN 回放延迟超 5 分钟 |
| `LINK_CONNECTING > 0` | WARN 有链路处于 CONNECTED 过渡态 |
| 其他 | OK 主库且主备同步正常 |

### 7.2 备机（`PHYSICAL_STANDBY` / `DMS_STANDBY` / `CASCADED_PHYSICAL_STANDBY`）

| 条件 | 判定 |
|---|---|
| `OPEN_STATUS <> READ ONLY` | WARN 备机非只读 |
| `SWITCHOVER_STATUS = TO PRIMARY` | OK 备机正常（可切换） |
| 其他 | OK 备机正常 |

**备机侧链路列不参与判读**，报告中显示为灰色并标注"备→级联备，不判"。

### 7.3 链路列 T/U/D/O

`总数 / 同步中 / 断连 / 未启用`。主库应满足 `U = T`。

- `U` 统计 `STATUS IN ('SHIFTING','CONNECTED')`
- `D` 统计 `DISCONNECTED`（断连，硬故障）
- `O` 统计 `NOT RUNNING`（`ARCHIVE_DEST_STATE_n = DEFER`，配了没启用）

### 7.4 两个容易误判的点

- **`SHIFTING` 是异步复制的正常稳态**，不要按"≠CONNECTED"判异常；`CONNECTED` 反而是已连上、尚未进入正常发送的过渡态。
- **`DV_HA_SYNC_INFO` 在备机上描述的是"备→级联备"**。没配级联备时备机侧固定 `NOT RUNNING`，属正常形态，不是故障。

### 7.5 读写列着色与判定列的关系

「读写」列的绿/红只是**可写性提示**，不是判定结论：

| 取值 | 着色 | 说明 |
|---|---|---|
| `READ WRITE` | 绿 | 可写，主库应有形态 |
| `READ ONLY` | 红 | 只读、不可写 |
| `?` | 灰 | 节点连不上，状态未知 |

**备机的正常形态就是 `READ ONLY`**，所以 5 台备机会全部显示红标 —— 这不代表故障，是否正常以「判定」列为准（备机正常时判定列是绿色 `OK-备机正常(可切换)`）。若要消除这个视觉噪声，可改成"只有 `PRIMARY` + `READ ONLY` 才标红、备机 `READ ONLY` 用中性灰"。

---

## 8. 自动识别的拓扑异常

| 规则 | 触发条件 | 级别 |
|---|---|---|
| 主库跑在 -b 节点 | 某库 `*-b` 是 PRIMARY（常规拓扑是主在 -a） | CRIT |
| 节点不可达 | 采集失败，按**失败原因归并**成一条（列出主机 + 台数） | CRIT |
| 主库链路断连 | 主库 `LINK_DOWN > 0` 或 `LINK_UP = 0` 且非全 DEFER | CRIT |
| 整库失联 | 某库 `-a` 与 `-b` 都不可达（全部节点都挂时只出一条总说明） | CRIT |

> 主库在 -b 往往意味着曾发生 switchover 且未切回。此时按主机名连 -a 做巡检会直接失败，`--diag` 也会暴露。

---

## 9. 采集实现（为什么这样写）

### 9.1 远端投递走 stdin，不拼引号

旧写法把整条多行 SQL 塞进 ssh 命令行参数：`ssh omm@h "zsql ... -c \"$SQL\""`，要穿过本地 shell、ssh、远端 shell 三层引号，任何一环出问题都只剩一句"连不上"，无从定位。

现在的做法：

```bash
本地生成 .remote_payload.sh  →  ssh omm@<node> 'bash -s'  <  执行体
```

执行体内容（节选）：

```bash
for p in /opt/gaussdb/app/zengine/bin /opt/gaussdb/app/bin /home/omm/zengine/bin /opt/gaussdb/bin; do
    [ -d "$p" ] && PATH="$p:$PATH"
done
export PATH

# ① 先采 OS 侧信息（在 exec zsql 之前！所以 zsql 报错的节点也能拿到）
echo "OSINFO|$(ls -d /opt/gaussdb/data/*/ 2>/dev/null | paste -sd, -)|$(ps -ef | grep '[z]engine' | wc -l)"

ZSQL="$(command -v zsql 2>/dev/null || true)"
if [ -z "$ZSQL" ]; then
    echo "NODIAG|zsql_not_found|PATH=$PATH"   # 明确标识，不伪装成"连不上"
    exit 0
fi

# ② 再跑 SQL
read -r -d '' SQL <<'EOSQL'
<SQL-5 全文>
EOSQL
exec "$ZSQL" '/ as SYSDBA' -c "$SQL"
```

**`OSINFO` 必须在 `exec zsql` 之前输出** —— 这是 v2.4 的关键点：`exec` 会替换掉当前进程，放在后面就永远执行不到；放前面则即使 zsql 报 `GS-00332`，OS 数据照样回传，这正是 plt-a 那种"连不上但要知道实例在不在"的场景需要的。

### 9.2 ssh 选项版本自适应

`StrictHostKeyChecking=accept-new` 是 **OpenSSH 7.6+** 才有的。85 上是 `OpenSSH_7.2p2`，遇到它会直接报：

```
command-line line 0: unsupported option "accept-new".
```

并在**参数解析阶段**退出 255 —— 连接从未发起，表现为 10 台在同一秒全部"连不上（无 GS 码）"。

脚本启动时探测：

```bash
ssh -o StrictHostKeyChecking=accept-new -G localhost >/dev/null 2>&1 || SSH_SHK="no"
```

不支持就降级为历史版本都认的 `no`，并把实际值打屏 + 写进报告。

### 9.3 其他自愈行为

- **指纹变化自动重试**：命中 `REMOTE HOST IDENTIFICATION HAS CHANGED` / `Host key verification failed` 时，用 `StrictHostKeyChecking=no` + `UserKnownHostsFile=/dev/null` 再试一次（节点重装过会用到）。
- **超时标注**：`timeout` 返回 124 时，输出追加 `TIMEOUT|<n>s 内未返回`，区分"卡住"和"报错"。
- **预检先行**：正式采集前先跑第一台，三种结果分开说 —— 通过 / ssh 通但 zsql 缺失 / ssh 这一跳不通。不用等 10 台全跑完才发现根本连不上。
- **失败留证**：每台失败原始输出存 `fail/<host>.log`，报告里原样展示（HTML 转义），并附读法对照。
- **异常归并**：10 台同一个错误只出一条（列主机 + 台数），避免刷屏。
- **OS 信息零额外开销**：实例目录与进程数随主采集同一次 ssh 返回（payload 的 `OSINFO` 行），10 台全部有数据，**不额外发起第二次 ssh**；`--os` 因此降级为兼容参数。

---

## 10. 故障排查对照表

| 看到报告/日志里的这段文字 | 说明 | 怎么处理 |
|---|---|---|
`command-line line 0: unsupported option "accept-new".` | 本机 ssh < 7.6 | 用 v2.2 及以上（会自动降级）；或手工把 `accept-new` 改成 `no`
`Permission denied (publickey,password).` | ssh 免密不通 | 检查 `bservice` 的 `~/.ssh/id_*` 与 `omm` 的 `authorized_keys`；交互能登但脚本不能，通常是 key 位置或权限问题
`Host key verification failed.` / `REMOTE HOST IDENTIFICATION HAS CHANGED` | 主机指纹变了（节点重装/换机） | 脚本会自动重试一次；长期方案是 `ssh-keygen -R <host>` 清掉旧指纹
`ssh: connect to host ... port 22: No route to host` / `Connection refused` | 网络或 sshd 没起 | 查网络、查 `systemctl status sshd`
`NODIAG|zsql_not_found|PATH=...` | ssh 通了，远端 PATH 里没有 zsql | 确认该节点 zengine 是否安装；装在别处就改 `build_payload()` 的路径候选
`GS-00332 ... uds_emerg.server], OS errno:111` | ssh 通了、zsql 也执行了，是**实例侧**问题：本地实例没在监听 uds | 看报告「OS 侧探测」表（覆盖全部 10 台）：进程数 `0` = 实例已停（拉起或重建）；目录「取不到/为空」= 需 build 重建备机
`TIMEOUT|45s 内未返回` | 采集卡住 | 单独跑 `--diag <host>` 看是 ssh 卡还是 zsql 卡；必要时调大 `HA_CMD_TIMEOUT`
报告里出现 `CRIT-本实例不是主库(PHYSICAL_STANDBY)` | 用错 SQL 了（那是 SQL-1 的口径） | 本脚本用 SQL-5，不会出现这条；若出现说明跑的是旧脚本
收件人为空 / `rc=3` | 没读到 `RECP_LIST` | 检查 `config.env` 是否可读、数组格式是否正确
`找不到发信脚本` | 目录里既没有 `smtp_send_email.sh` 也没有 `smtp_send_mail.sh` | 确认发信脚本与主脚本同目录，或设 `BIN_PATH`

---

## 11. 定时任务

```bash
# 每天早上 8 点；全绿不发信，只在有 CRIT / 连不上时发
0 8 * * * /home/bservice/scripts/check_GaussDB_ha_all_nodes.sh --mail-on-alarm >> /home/bservice/email/ha_cron.log 2>&1
```

产物按 `KEEP_DAYS`（默认 30 天）自动清理，清理规则同时匹配新名 `A7_Zain_CRM_GaussHACheck_*` 和旧名 `HACheck_*`。

---

## 12. 修改指引

| 想改什么 | 改哪里 |
|---|---|
| 判定阈值（延迟、链路规则） | 脚本内 SQL-5 的 `CASE`，**同时**同步 `sql/ha_role_sync_check.sql` 的 SQL-5，两边必须一致 |
| 巡检节点清单 | `DEFAULT_HOSTS`（第 135 行） |
| 远端 zsql 路径候选 | `build_payload()` 里的 `for p in ...` 列表 |
| 收件人 | `config.env` 的 `RECP_LIST`（唯一来源，别在脚本里加） |
| 报告样式/章节 | 第 9 节「生成 HTML」的 heredoc（第 623 行起）；CSS 在同段 `<style>` 内 |
| 异常判定规则 | 第 8 节「汇总 + 拓扑异常识别」的 8.1~8.4 |
| 明细表读写列着色 | 第 9.1 节 `case "$open"` 分支 + `<style>` 里的 `.rw-ok` / `.rw-ro` |
| 任务目录命名 | `TASKNAME="${TASKNAME:-...}"` 一行，同时改第 12 节清理规则的正则 |

### 改完必须做的自检

```bash
bash -n check_GaussDB_ha_all_nodes.sh          # 语法
tr -cd '\r' < check_GaussDB_ha_all_nodes.sh | wc -c   # 必须是 0（不能有 CRLF）
```

> Windows 上编辑过的 `.sh` 极易带 `\r\n`，上传 Linux 后会报 `$'\r': command not found`。交付前必查。

---

## 13. 已知限制

1. **只覆盖 5 套库的 10 个节点**，新增库要手工加进 `DEFAULT_HOSTS`。
2. **不判历史趋势**，只看采集时刻的瞬时状态。要做趋势看 WSR 日报。
3. **`REPLAY_LAG` 有基线偏移**，绝对值不可直接当"断连时长"读；有意义的是它是否随时间增长（plt 那台 11 天涨到 32,919,113,957 ms，是偏移量不是真实时长）。
4. **备机侧 `LINK_*` 一律不判**，所以备机报告里看到 `1/0/0/1` 不是故障。
5. **报告不写入数据库**，只落盘 + 发信；要留档请自行归档任务目录或 zip。
6. 单点库（如 plt 当前只剩 `plt-b` 一份实例）脚本只能**报出来**，不能替你做重建决策。
7. **`READ ONLY` 一律标红**（按需求设定），因此正常备机也会红。看红标时务必对照「判定」列，不要只看颜色就判故障。

---

## 14. 版本记录

| 版本 | 日期 | 变化 |
|---|---|---|
| v1 | 2026-12-03 | 只打屏：10 节点跑 SQL-1，输出对齐表 + 汇总 |
| v2.0 | 2026-12-03 | 出 HTML 报告 + zip 附件 + 调 smtp 发信；改用 SQL-5 角色自适应判定 |
| v2.1 | 2026-12-03 | 远端投递改 `bash -s` + stdin；新增预检、失败留证、异常归并、`--diag`；任务目录改 `A7_Zain_CRM_GaussHACheck_<日期>_<时间>`；脚本改名 |
| v2.2 | 2026-12-03 | ssh 选项版本自适应（`accept-new` → `no` 降级），修掉 85 上 10 台瞬间全灭的问题；全失联时不再逐库刷异常 |
| v2.3 | 2026-12-03 | 报告版面调整：「拓扑异常」「采集失败原始输出」移到报告末尾，正文顺序改为 明细 → OS 探测 → 判读口径；结论横幅指引改为「见文末」 |
| v2.4 | 2026-12-03 | OS 探测并入主采集（payload 先输出 `OSINFO` 再 `exec zsql`），**10 台节点全部有数据**且不再二次 ssh；OS 表新增「实例状态」列，目录改 basename 单行显示 |
| v2.5 | 2026-12-03 | 明细表「读写」列着色：`READ WRITE` 绿标（可写）、`READ ONLY` 红标（不可写），表下注明「备机正常形态即 READ ONLY，是否正常以判定列为准」 |

---

## 15. 实测基线（2026-12-03 15:36:42，v2.2 真机）

```
结果     : OK 8 / WARN 0 / CRIT 1 / 连不上 1
拓扑异常 : 3 项
```

| 实例 | 节点 | 角色 | 链路 T/U/D/O | 结论 |
|---|---|---|---|---|
| csa | csa-a / csa-b | PRIMARY / STANDBY | 2/2/0/0 · 1/0/0/1 | 正常 |
| com | com-a / com-b | PRIMARY / STANDBY | 2/2/0/0 · 1/0/0/1 | 正常（延迟 1583ms） |
| smc | smc-a / smc-b | PRIMARY / STANDBY | 2/2/0/0 · 1/0/0/1 | 正常（延迟 1000ms） |
| **plt** | **plt-a** | **—** | **—** | **GS-00332，进程数=0（实例已停）** |
| **plt** | **plt-b** | **PRIMARY** | **2/0/1/1** | **CRIT：零保护单点** |
| his | his-a / his-b | PRIMARY / STANDBY | 2/2/0/0 · 1/0/0/1 | 正常 |

plt 自 2026-11-23 起主备失联，主库跑在 `-b` 节点、备机实例已停，属需介入的遗留问题。

> 上表是 v2.2 的真机结果。v2.4 起 OS 侧探测覆盖全部 10 台（此前只有连不上的 plt-a 有数据），v2.5 起读写列着色；这两项在真机上的表现待下次运行确认。

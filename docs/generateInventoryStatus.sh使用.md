# generateInventoryStatus.sh 使用说明

A7 ZAIN CRM 的 **Client Inventory 接口可用性巡检脚本**：定期从 `IM_RMW.INVENTORY_LOGS` 捞最近的
`stockPkg` 调用记录，判断我方调对方 Inventory 系统是否正常 → 异常发告警 → 恢复发解除。

- 执行机：`10.11.139.85`（hostname `pr-k8s01`），用户 **`bservice`**
- 目标库：`pr-db-plt-b` 优先（`10.11.139.118`），失败自动切 `pr-db-plt-a`（备机，通常不可用）
- 位置：`/home/bservice/scripts/generateInventoryStatus.sh`
- 依赖：`smtp_send_mail.sh`、`config.env`（都在同目录，与 WSR / 磁盘 / LDAP 巡检共用）

一句话原理：**不是 ping 对方接口**，而是看落库结果——若最新一条记录仍是
`Internal Server Error`，且其后没有任何一条成功记录，就判定对方系统不可用。

---

## 一、判定口径（先看这一节，否则看不懂邮件）

`IM_RMW.INVENTORY_LOGS.RSP_PARAM` 是一个 JSON 字符串，脚本把它分成三类：

| 分类 | 识别规则（大小写无关） | 典型内容 | 是否算接口故障 |
|---|---|---|---|
| **ERR** | 同时含 `Internal Server Error` **和** `"status":500` | `{"path":"/csApp/InventoryServices/stockPkg","error":"Internal Server Error","timestamp":"2026-11-18T02:36:33.886+00:00","status":500}` | ✅ 算 |
| **OK** | 含 `"result":"True"` | `{"result":"True","errorDesc":"","data":{"mtnTransactionId":45120885},"errorCode":""}` | 正常 |
| **OTHER** | 以上都不是 | `{"result":"False","errorDesc":"the sim is sold",...}`、`ORA-01403: no data found` | ❌ 不算 |

> **为什么把 OTHER 单列**：`the sim is sold`、`ORA-01403` 是业务规则失败，天天都有。
> 若把它们当接口故障，脚本会 7×24 刷屏，最后没人看邮件。这是本脚本和「粗暴 grep 500」的关键区别。

### 判定矩阵

数据按 `CREATE_TIME DESC` 取回，**第 1 行最新**。取「最新的那条 ERR 行」，再往上（时间更新的一侧）找 OK：

| 情形 | 判定 | 结论 |
|---|---|---|
| 全窗口没有 ERR 行 | `OK` | 正常 |
| 有 ERR 行，且它上方有 OK 行 | `RECOVERED` | 曾异常，**已恢复** |
| 有 ERR 行，且它上方没有 OK 行 | `ERROR` | **Client Inventory System Can not be accessed.** |
| 窗口内一行都没有 | `NO_DATA` | 不足以判定（状态保持不变） |

举例（用你 11-18 提供的真实样本，40 行）：

```
#    CREATE_TIME            结果        说明
1    2026-11-18 10:24:02    OK     ←─┐
2    2026-11-18 06:32:54    OK       ├─ 这 3 条在异常行"之后"（更新）
3    2026-11-18 06:20:53    OK     ←─┘
4    2026-11-18 05:36:37    ERR    ←── 最新异常行
5    2026-11-18 00:22:37    OK
...
```

→ 最新异常 05:36:37 之上有 3 条成功记录 ⇒ 判定 **RECOVERED**（当前正常，若此前告过警则发解除通知）。

---

## 二、整体链路

```
                      10.11.139.85 (bservice)
                      ┌─────────────────────────────────────────────────┐
                      │ generateInventoryStatus.sh                      │
                      │  ① flock 单实例锁 / 读状态文件 / 建任务目录      │
                      │  ② ssh 探测：能登录 + 有 zsql + 实例真的能连     │
                      │  ③ printf SQL | ssh omm@node "zsql '/ as SYSDBA'"│
                      │  ④ 结果直落本机 /tmp/<csv>（含元数据，先存 raw） │
                      │  ⑤ 过滤出数据行 → /tmp/<csv> → 回写节点同名文件  │
                      │  ⑥ awk 解析 30 行 → 判定 OK/ERROR/RECOVERED      │
                      │  ⑦ 状态机决策：发不发、发哪种                    │
                      │  ⑧ 生成 HTML → smtp_send_mail.sh → 10.11.200.212 │
                      └───────────────────────┼─────────────────────────┘
                                              │ ssh omm@（免密，SQL 走 stdin）
                              ┌───────────────┴───────────────┐
                              ▼                               ▼
                      pr-db-plt-b (10.11.139.118)     pr-db-plt-a (10.11.139.117)
                          ★ 优先（主）                    备机，GS-00332 不可用
                              │                               │
                              └─ 实例 IM_RMW，按 b→a 顺序，先探活成功者胜出 ┘
```

### 取数方式：与 `check_ldap_status.sh` 完全一致

```bash
# 脚本里的全部"远端数据库交互"就这一行（zsql_call）
printf '%s\n' "$SQL" | ssh omm@pr-db-plt-a "/opt/gaussdb/app/zengine/bin/zsql '/ as SYSDBA'"
```

三条刻意的选择，都是踩过坑之后定下来的：

| 选择 | 原因 |
|---|---|
| **SQL 走 stdin，不落远端临时文件** | 少两次 ssh 往返；不依赖远端 `/tmp` 权限；不会留下 `.sql/.sh/.raw` 需要清理 |
| **不套 `bash -lc`** | 登录 shell 会加载 `~/.bash_profile`。若里面 export 了旧实例的 `GSDB_DATA`，zsql 会去连不存在的实例，报 `GS-00332 ... uds_emerg.server, errno:111`。直接命令方式沿用 sshd 给 `omm` 的环境，等价于你手工敲 `zsql '/ as SYSDBA'` |
| **探活与取数走同一个函数** | 探活通过 == 取数能通；不会出现"探测说有 zsql、实际连不上实例"的假可用（11-18 现场就是这个问题） |
| **输出控制用 `SET`、SELECT 单行** | zsql 是 SQL\*Plus 风格；`\pset` 会被当非法 SQL 累积报 `GS-00601`，多行 SQL 会卡在 `SQL> 2 3 4…` |

> 最初版本用的是"下发 SQL 文件 + 下发执行脚本 + `bash -lc` 执行"，在 `pr-db-plt-a` 上直接翻车：
> `bash -lc` 带进来的环境把 `GSDB_DATA` 指到了 `data_dn1`，而活动实例不在那儿。
> 改成管道直连后与 LDAP 巡检脚本行为一致，也更容易对标排障。

### 查询语句（脚本内生成，可被环境变量覆盖）

```
SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 32767
SET FEEDBACK OFF
SET TRIMSPOOL ON
SELECT '"' || TO_CHAR(t.CREATE_TIME,'YYYY-MM-DD HH24:MI:SS') || '","' || t.ID || '","' || t.WSDL || '","' || REPLACE(REPLACE(REPLACE(t.RSP_PARAM,'"','""'),CHR(10),' '),CHR(13),' ') || '"' FROM IM_RMW.INVENTORY_LOGS t WHERE LOWER(t.WSDL) = LOWER('stockPkg') AND t.CREATE_TIME >= SYSDATE - 6/24 ORDER BY t.CREATE_TIME DESC LIMIT 30;
```

**两个必须遵守的写法（都是 11-18 现场踩出来的）**：

| 要点 | 原因 |
|---|---|
| 输出控制用 **SQL\*Plus 的 `SET`**，绝不能用 psql 的 `\pset` | zsql 连上后打 `connected.`、提示符是 `SQL>`，属 SQL\*Plus 兼容。`\pset` 会被当成非法 SQL 一路累积，最后报 `GS-00601` |
| SELECT **必须写成一行** | 单行 + 分号才立即执行；写成多行会停在 `SQL> 2 3 4 …` 里累积，同样报错 |

`SET` 这 5 行各自的作用：`HEADING OFF` 去表头、`PAGESIZE 0` 不分页（否则 30 行会被表头反复打断）、
`LINESIZE 32767` 不折行（RSP_PARAM 很长）、`FEEDBACK OFF` 去掉 “30 rows selected.”、
`TRIMSPOOL ON` 去尾随空格。

**为什么在库侧拼 CSV，而不是直接 `SELECT *` 拉回来**：`CALL_PARAM` / `RSP_PARAM` 里全是逗号和双引号，
客户端一旦按逗号切列必然错位。库侧拼好后，列顺序固定为
`CREATE_TIME, ID, WSDL, RSP_PARAM`，且 **RSP_PARAM 永远放最后一列**——它内部的逗号再怎么多，
也只影响最后一列，前三列的位置永远可靠。

> 解析器同时兼容两种输入：本脚本导出的「4 列无表头」，以及你手工导出的「`SELECT *` 16 列带表头」。
> 所以把 DBeaver 导出的 CSV 丢给 `-f` 也能直接判。

---

## 三、前置条件（缺一不可）

| 条件 | 怎么确认 |
|---|---|
| 以 `bservice` 身份运行 | `whoami` → `bservice`。用 root 跑会用 `/root/.ssh` 的密钥，等于没建互信 |
| bservice → `omm@pr-db-plt-a/-b` 免密 | `ssh -o BatchMode=yes omm@pr-db-plt-a 'echo ok'` 必须静默返回 `ok` |
| `omm` 的环境里有 `zsql` | `ssh omm@pr-db-plt-a "bash -lc 'command -v zsql'"` 要有绝对路径 |
| `omm` 能 `zsql '/ as SYSDBA'` 登录 | 手工敲一次，能进 `IM_RMW` 实例 |
| `.85` 能发信 | `telnet 10.11.200.212 25` 有 `220` 欢迎语 |
| `smtp_send_mail.sh` + `config.env` 在 `BIN_PATH` | `ls /home/bservice/scripts/{smtp_send_mail.sh,config.env}` |

免密没建好时用同目录的 `trust_bservice_to_nodes.sh`，或：

```bash
ssh-keygen -t rsa -b 2048 -N '' -f ~/.ssh/id_rsa          # 已有则跳过
ssh-copy-id -i ~/.ssh/id_rsa.pub omm@pr-db-plt-a
ssh-copy-id -i ~/.ssh/id_rsa.pub omm@pr-db-plt-b
ssh-keyscan -H pr-db-plt-a pr-db-plt-b >> ~/.ssh/known_hosts
```

---

## 四、部署

```bash
scp generateInventoryStatus.sh bservice@10.11.139.85:/home/bservice/scripts/

ssh bservice@10.11.139.85
cd /home/bservice/scripts
chmod 755 generateInventoryStatus.sh
bash -n generateInventoryStatus.sh && echo "语法 OK"
```

> `chmod 755` 而不是 `+x`：顺带保证组/其他用户可读，以后换账号跑不会读不到。
> **上传时务必确认为 LF 换行**：`tr -cd '\r' < generateInventoryStatus.sh | wc -c` 结果必须是 `0`，
> 否则报 `$'\r': command not found`。

---

## 五、第一次运行：四段式

```bash
cd /home/bservice/scripts

# ① 干跑：只打印将执行的 SQL 与动作，不连库、不写文件、不发信
./generateInventoryStatus.sh -n

# ② 真取数 + 判定，但不发信（重点看"节点侧 CSV 行数"和"样本行数"）
./generateInventoryStatus.sh -m

# ③ 拿一份手工导出的 CSV 先验证判定规则（不碰数据库，最安全）
./generateInventoryStatus.sh -f /tmp/db-data-IM_RMW-INVENTORY_LOGS-202611181047.csv -m

# ④ 完整链路（取数 + 判定 + 按需发信）
./generateInventoryStatus.sh
```

**② 必须核对的地方**：`样本行数` 应与你 DBeaver 里同样条件 `LIMIT 30` 的行数一致。
若 `节点侧 CSV 行数：0`，说明库侧导出没成功，看 `节点输出：` 那几行和 `/tmp/.inv_check_*.raw`。

---

## 六、参数

| 参数 | 作用 | 备注 |
|---|---|---|
| 无参数 | 取数 + 判定 + 按需发信 | 日常用法（配 cron） |
| `-n` / `--dry-run` | 试运行 | 只打印 SQL 与动作，**不连库、不写文件、不发信** |
| `-m` / `--no-mail` | 只取数 + 判定 | 生成 HTML 但不发信，用于上线验证 |
| `-f` / `--file <csv>` | 用本地 CSV 判定 | 跳过数据库导出；支持本脚本 4 列格式与 `SELECT *` 16 列格式 |
| `--always-mail` | 无论正常与否都发一封 | 想每天收"巡检正常"回执时用；默认正常静默 |
| `--repeat-hours N` | 告警持续时的重复提醒间隔 | 默认 `6` 小时；`0` = 每轮都发（不建议，会刷屏） |
| `--no-attach` | 邮件不带 CSV 附件 | 收件方邮箱有附件限制时用 |
| `--reset-state` | 清空告警状态 | 下一轮重新判定"首次告警"；误告警后手工清零用 |
| `-k N` / `--keep N` | **产物保留天数**：任务目录 + 数据文件（本机与节点） | 默认 **3 天**（`config.env` 的 `KEEP_DAYS`）；`-k 0` = 保留 1 天内，激进 |
| `--csv-keep N` | 只改数据文件保留天数，任务目录仍按 `-k` | 想留久 CSV 做趋势分析时用 |
| `--no-prune` | 本次不清理任何产物 | 排查旧问题时用；任务目录与数据文件全跳过 |
| `-h` / `--help` | 帮助 | 打印脚本头注释 |

参数错误 → 退出码 `4`。

---

## 七、环境变量（全部可覆盖默认值）

优先级：**命令行 export > `config.env` > 脚本内置默认值**。

### 7.1 取数链路

| 变量 | 默认值 | 说明 |
|---|---|---|
| `INV_DB_NODES` | `pr-db-plt-b pr-db-plt-a` | **plt 优先主节点 b**（a 为备机，探活必报 `GS-00332`）；按序试探，第一个 ssh 通、有 `zsql`、且实例能连的胜出 |
| `INV_SSH_USER` | `omm` | 数据库节点登录账号 |
| `INV_SSH_PORT` | `22` | ssh 端口 |
| `INV_SSH_TIMEOUT` | `60` | **命令执行**超时（含查询耗时）；TCP 连接超时另有 `ConnectTimeout=8` |
| `INV_SSH_KEY` | 空 | 指定私钥，默认用 `~/.ssh/id_rsa` |
| `INV_DB_LOGIN` | `/ as SYSDBA` | zsql 登录串 |
| `INV_TABLE` | `IM_RMW.INVENTORY_LOGS` | 被查表（由 `INV_SCHEMA` + 表名拼成） |
| `INV_WSDL` | `stockPkg` | 业务类型过滤 |
| `INV_WSDL_CASE_INSENSITIVE` | `1` | `1` 时用 `LOWER(wsdl)=LOWER('stockPkg')`，防大小写不一致 |
| `INV_WINDOW_HOURS` | `6` | 时间窗口（小时），库里写作 `sysdate - 6/24` |
| `INV_LIMIT` | `30` | 取样行数上限 |
| `INV_DATA_PATH` | `/tmp` | CSV 落地目录（远端与本机同名同路径） |
| `INV_PROBE_SQL` | `SELECT 1 FROM DUAL;` | 节点探活语句。该实例不支持 `DUAL` 时改成 `SELECT 1` |
| `INV_ZSQL_ARGS` | 空 | zsql 附加参数。实例只允许 TCP 登录时用，如 `-H 10.11.139.118 -p 5432` |
| `INV_SQL_STYLE` | `sqlplus` | 输出控制语法。`plain` = 不发 `SET`（仅当该 zsql 连 `SET` 都不认时应急） |
| `INV_DEBUG` | `1` | `1` = 只打摘要；`2` = 额外打印 zsql 原始输出片段 |

### 7.2 告警与状态

| 变量 | 默认值 | 说明 |
|---|---|---|
| `ALARM_REPEAT_HOURS` | `6` | 告警未恢复时，隔多久再提醒一次；`0` = 每轮都发 |
| `COLLECT_REPEAT_HOURS` | `3` | "采集失败"邮件的节流间隔 |
| `STATE_DIR` | `${EMAIL_BASE}/.state` | 状态文件目录，**必须跨任务目录持久** |
| `CSV_KEEP_DAYS` | 跟随 `KEEP_DAYS` | 数据文件（CSV）保留天数；不设则与任务目录同天数；`-k` / `--csv-keep` 会覆盖它 |
| `INV_CSV_KEEP_DAYS` | — | `CSV_KEEP_DAYS` 的旧别名，仍兼容（优先级更低） |
| `CSV_PATTERN` | `db-data-IM_RMW-INVENTORY_LOGS-*.csv` | 判据：只有匹配该模式的文件才被认为"本脚本产物"并可清理 |

### 7.3 目录与邮件

| 变量 | 默认值 | 说明 |
|---|---|---|
| `SCRIPT_PATH` | `/home/bservice/scripts` | 任务目录建在这里 |
| `BIN_PATH` | `/home/bservice/scripts` | `smtp_send_mail.sh` / `config.env` 所在 |
| `EMAIL_BASE` | `/home/bservice/email` | 任务目录父目录 |
| `KEEP_DAYS` | `3` | 产物保留天数，**四个脚本共用**（`config.env` 里改一处即全部生效）；`KEEP_DAYS=5 ./xxx.sh` 可临时覆盖 |
| `INV_RECP_TO` | 空 | 单独给本脚本指定收件人（分号分隔）；不设则用 `config.env` 的 `RECP_LIST` |
| `EMAIL_SERVER_IP` / `EMAIL_SERVER_PORT` / `EMAIL_FROM` | `10.11.200.212` / `25` / `MTN@mtn.com.sy` | 通常不用改 |

> 收件人统一在 `config.env` 的 `RECP_LIST` 里维护（一行一个，加人减人不改脚本）。
> 本脚本想让告警只发给少数人时，用 `INV_RECP_TO="a@x.com;b@y.com"` 单独覆盖。

---

## 八、目录与产出

```
/home/bservice/email/
├── .state/
│   └── inventory_api.state              ← 告警状态（OK/ALARM + 上次通知时间），跨轮持久
└── InventoryCheck_<yyyyMMddhhmiss>/
    ├── inventory_alarm_<ts>.html         ← 告警正文（红）
    ├── inventory_recovered_<ts>.html     ← 解除正文（绿）
    ├── inventory_collect_fail_<ts>.html  ← 采集失败正文（黄）
    ├── inventory_status_ok_<ts>.html     ← 正常回执（--always-mail）
    └── log/
        ├── InventoryCheck_<ts>.log      ← 编排日志（含 SMTP 段）
        ├── rows.tsv                     ← 解析后的样本（# / 时间 / 结果 / ID / RSP 摘要）
        ├── verdict.kv                   ← 判定中间结果（TOTAL / ERR_ROWS / VERDICT …）
        ├── awk.err                      ← 解析器报错（正常为空）
        └── zsql.raw                     ← zsql 原始输出（含 connected./SQL> 等元数据行，排障用）
```

数据库节点与本机各留一份同名 CSV：`/tmp/db-data-IM_RMW-INVENTORY_LOGS-<yyyyMMddhhmiss>.csv`。

**邮件主题**（按动作区分，便于邮箱规则分类）：

| 动作 | 主题 |
|---|---|
| 首次异常 | `[ALARM] A7 ZAIN CRM \| Client Inventory System Can not be accessed. (<ts>)` |
| 持续异常（超 6h 再提醒） | 同上 |
| 恢复 | `[RECOVERED] A7 ZAIN CRM \| Client Inventory API has been restored (<ts>)` |
| 采集失败 | `[WARN] A7 ZAIN CRM \| Inventory 巡检采集失败 (<ts>)` |
| 正常回执 | `[OK] A7 ZAIN CRM \| Inventory 接口巡检正常 (<ts>)` |

附件：本机那份 CSV（30 行，很小）。`--no-attach` 或采集失败时不带附件。

---

## 九、产物清理（`-k` 一套数字管三处）

每轮巡检结束自动清理，逻辑参照 `generateWSRReport.sh`，但**多清一处**：

| # | 清理对象 | 位置 | 判据 |
|---|---|---|---|
| ① | 历史任务目录 | `${EMAIL_BASE}/InventoryCheck_*` | 目录 `mtime` 超过 `-k N` |
| ② | 本机数据文件 | `${INV_DATA_PATH}/db-data-IM_RMW-INVENTORY_LOGS-*.csv` | 文件 `mtime` 超过 `-k N` |
| ③ | **节点数据文件** | `<节点>:${INV_DATA_PATH}/db-data-...csv` | 同上，ssh + `find` |

> **为什么必须清节点**：数据是"先落本机、再回写节点一份"（需求要求节点留档），
> 每小时一轮就是每小时往数据库节点的 `/tmp` 写一个 CSV。只清本机的话，节点 `/tmp` 会无限堆积，
> 迟早把 `/tmp` 撑满——那是要命的（`/tmp` 满会导致 zsql/临时表/日志全线异常）。

示例输出：

```
--- 清理历史产物（任务目录 3 天 / 数据文件 3 天） ---
    任务目录  ：已清理 12 个（3.4 MB）
    本机数据  ：已清理 288 个（1.2 MB）@ /tmp
    节点数据  ：已清理 288 个 @ pr-db-plt-b:/tmp
```

### 9.1 安全护栏

| 护栏 | 说明 |
|---|---|
| 保护当前产物 | 当前任务目录、本轮刚生成的 CSV 一律跳过，即便天数设成 0 也不会误删 |
| 只删自己的东西 | 数据文件必须匹配 `CSV_PATTERN`，`/tmp` 下别的文件（含别人的临时文件）不碰 |
| 节点侧只删一层 | `-maxdepth 1` + 精确文件名模式，不做递归删除 |
| 节点不可达不阻断 | 节点清理失败只记 WARN，巡检结论与发信不受影响 |
| `--no-prune` 全跳过 | 三处一起跳过，不存在"关一半"的情况 |

### 9.2 天数怎么定

- **3 天**（默认，来自 `config.env` 的 `KEEP_DAYS=3`）：每小时一轮 ≈ 每天 24 个任务目录，3 天约 72 个，够回溯最近的告警；
- **`-k 7`**：想留一周做故障复盘；
- **`--csv-keep 30 -k 3`**：任务目录（HTML+日志）留 3 天，CSV 留 30 天做趋势分析；
- **`--no-prune`**：补跑历史或排障期间临时关掉，别写进 crontab。

---

## 十、告警状态机（为什么它不会刷屏，也不会漏报）

状态存在 `.state/inventory_api.state`，每轮读一次、写一次：

| 当前状态 | 本轮判定 | 动作 | 新状态 |
|---|---|---|---|
| `OK`（或首次运行） | `ERROR` | 发 **【ALARM】** | `ALARM` |
| `ALARM` | `ERROR`，距上次通知 < 6h | **静默**（只写日志） | `ALARM` |
| `ALARM` | `ERROR`，距上次通知 ≥ 6h | 再发一次 **【ALARM】** | `ALARM` |
| `ALARM` | `OK` / `RECOVERED` | 发 **【RECOVERED】** 解除通知 | `OK` |
| `OK` | `OK` | 静默（`--always-mail` 时发【OK】） | `OK` |
| 任意 | 采集失败 | 发 **【WARN】**（3h 节流），**状态不变** | 不变 |
| 任意 | `NO_DATA` | 不动、不发，只记日志 | 不变 |

两条刻意的设计：

1. **采集失败不翻转状态**。DB 连不上 ≠ 对方接口挂了。如果这时把状态改成 `OK`，下一轮真异常会在
   "已经是 OK" 的前提下再发一次首告警，等于重复轰炸；如果改成 `ALARM`，则一次 DB 抖动就会伪造一次
   "接口故障"。所以宁可状态不动，单独发一封黄色采集失败邮件让运维去修链路。
2. **重复提醒有间隔**。`ALARM_REPEAT_HOURS=6` 是折中：既保证长时间故障有人记得，又不至于每小时一封。
   想彻底不重复就设得很大（如 `168`），想每轮都提醒设 `0`。

状态文件手工改坏了（比如 `STATE` 写成别的值），脚本会回落成 `OK` 并打日志；想彻底重来用 `--reset-state`。

---

## 十一、退出码

| 码 | 含义 | 典型原因 |
|---|---|---|
| `0` | 正常（含已恢复） | 判定 `OK` / `RECOVERED` |
| `1` | **接口异常**（已告警） | 判定 `ERROR` |
| `2` | 采集/解析失败 | 免密失效、节点不可达、无 zsql、导出 0 行、CSV 格式不认识 |
| `3` | 邮件发送失败 | SMTP 白名单、网络、正文 0 字节 |
| `4` | 参数错误 | 未知参数、`-f` 缺路径、`--repeat-hours` 非数字 |

`-m` / `-n` 不影响退出码语义（`-n` 固定 `0`）。cron 里可以按 `1` 做二级告警，`2/3` 说明巡检自身坏了。

---

## 十二、crontab

```bash
crontab -e
```

```cron
# Client Inventory 接口巡检：每小时 20 分；日志留一份在 /tmp 便于当天翻
20 * * * * cd /home/bservice/scripts && ./generateInventoryStatus.sh >> /tmp/inv_check_cron.log 2>&1
```

不推荐每分钟跑：查询窗口是 6 小时、`LIMIT 30`，高频跑没有新增信息，只是白耗数据库连接。
真有分钟级要求，至少把 `ALARM_REPEAT_HOURS` 调大，否则告警会按检查频率重复。

cron 环境极简，脚本内部已补 `PATH`，但**不会加载 `~/.bashrc`**；若你依赖自定义环境变量
（例如 `INV_RECP_TO`），把它写进 `/home/bservice/scripts/config.env`，别写进 `.bashrc`。

---

## 十三、排错对照表

### 13.1 取数类

| 现象 | 根因 | 处置 |
|---|---|---|
| `pr-db-plt-a 登录失败：公钥认证失败（免密未配）` | `bservice` 没有到 `omm` 的免密 | `ssh-copy-id -i ~/.ssh/id_rsa.pub omm@pr-db-plt-a` |
| `登录失败：known_hosts 未收录` | 首次连接 | `ssh-keyscan -H pr-db-plt-a >> ~/.ssh/known_hosts` |
| `可登录但 shell 内找不到 zsql` | `omm` 的 `~/.bashrc` 没 export `GSDB_HOME` / 没加 PATH | 用 `bash -lc 'command -v zsql'` 人工确认；或 `INV_SSH_USER` 换账号 |
| `节点侧导出 0 行` + `节点输出：GS-xxxxx` | SQL 报错 | 看 `/tmp/.inv_check_*.raw.full` 原文；脚本已自动回退简化 SQL 再试一次 |
| `zsql 报错：GS-00332` / `uds_emerg ... errno:111` | 该节点实例没起、或本节点不是主、或 env 的 `GSDB_DATA` 指向旧实例 | 脚本会**自动切到下一个节点**；两个节点都报同一错误时用下面「诊断 GS-00332」三条命令定位 |
| `zsql 报错：GS-00023` | 实例未启动 | `gs_om -t status --detail` 确认状态；必要时 `gs_om -t start` |
| `zsql 报错：GS-00601` 且 raw 里有 `SQL> 2 3 4 …` | SQL 被当成多行输入累积；多半是用了 `\pset` 或把 SELECT 拆成了多行 | 本脚本已改成 `SET` + 单行 SELECT；若自定义 SQL 请保持同样写法 |
| 报 GS-00601 且提示 “未接受 SET 语法” | 该 zsql 不认 SQL\*Plus 的 `SET` | `INV_SQL_STYLE=plain` 再试（解析会更依赖输出格式） |
| `样本行数：0`（`NO_DATA`） | 近 6h 真没有 `stockPkg` 调用 | 正常现象（夜间无业务）；想扩大范围调 `INV_WINDOW_HOURS` |

#### 诊断 GS-00332（本地 UDS 应急连接被拒）

```bash
# ① 复现：与脚本完全相同的调用方式（SQL 走 stdin，不用 bash -lc）
printf 'SELECT 1 FROM DUAL;\n' | ssh omm@pr-db-plt-a \
    "/opt/gaussdb/app/zengine/bin/zsql '/ as SYSDBA'"

# ② 本节点是不是主节点、实例在不在
ssh omm@pr-db-plt-a "bash -lc 'gs_om -t status --detail'"

# ③ zsql 实际指向哪个实例（GS-00332 十有八九是这里指错了）
ssh omm@pr-db-plt-a "env | grep -iE 'GSDB|GAUSS|LD_LIBRARY'"
ssh omm@pr-db-plt-a "ls -ld /opt/gaussdb/data/*"
```

判读：① 直接报 `uds_emerg ... errno:111` → 该节点上没有对外的 DN，换节点/起实例；
① 能返回 `1` 但脚本仍失败 → 是 SQL 层问题，看 `log/zsql_full.raw`。

> 另外注意：`bash -lc 'zsql ...'` 的结果**可能与直接执行不同**——登录 shell 会覆盖 `GSDB_DATA`。
> 排查时请务必用上面 ① 的写法（不带 `bash -lc`），否则会得出错误结论。

#### 取证位置

```bash
# zsql 原始输出就在任务目录里，不用去节点上翻临时文件
ls -l /home/bservice/email/InventoryCheck_*/log/
cat  /home/bservice/email/InventoryCheck_*/log/zsql.raw | head -20
```

### 13.2 判定类

| 现象 | 说明 |
|---|---|
| 判定 `RECOVERED` 但你觉得该告警 | 说明异常行之后确实有成功记录。想更严格可把 `INV_WINDOW_HOURS` 调小，让"之后"的时间跨度更短 |
| 判定 `OK` 但你确信接口挂了 | 检查 `wsdl` 大小写（`INV_WSDL_CASE_INSENSITIVE=1` 已兜底）、以及对方报错是否换了 JSON 结构（新结构需告知我加规则） |
| 业务失败被算成异常 | 不该发生；`rows.tsv` 里看该行 `结果` 列，若 `OTHER` 却没触发告警，即符合预期 |
| 告警邮件里"其后成功记录 0 条" | 异常行确实是最新一条，符合"接口不可用"的定义 |

### 13.3 发信类

| 现象 | 根因 | 处置 |
|---|---|---|
| `邮件发送失败，rc=2` | 连不上 `10.11.200.212:25` | `telnet 10.11.200.212 25` |
| 连得上但收不到，`rc=3` | **执行机 IP 不在 SMTP 中继白名单** | 换回 `.85` 执行；或让邮件管理员加白 |
| `rc=4` 收件人全被拒 | `config.env` 里地址写错（含中文逗号/分号） | 一行一个，不要加引号 |
| 只收到部分人 | 个别地址被对方域拒绝 | 看 `log/<task>.log` 的 SMTP 段逐行回执 |

> 邮件中继白名单是按源 IP 授权的——脚本从 `.85` 搬到别的机器，会出现"取数全部成功、唯独发信失败"。
> 这个坑在 `generateWSRReport.sh使用.md` 里有完整案例，同一套中继，同一套结论。

### 13.4 状态类

| 现象 | 处置 |
|---|---|
| 上一轮明明告警了，这轮又说"首次告警" | 检查 `.state/inventory_api.state` 是否可写（`ls -l`，属主须为 `bservice`） |
| 告警后恢复又告警，来回震荡 | 看数据是否间歇性 500；可把 `ALARM_REPEAT_HOURS` 调大减少噪音，但别掩盖真问题 |
| 想手工清掉告警状态 | `./generateInventoryStatus.sh --reset-state`（下一轮重新判定首次告警） |
| `已有另一个 generateInventoryStatus.sh 在实例运行` | 上一轮还没跑完（cron 重叠）。正常情况下应缩短间隔或调大 `INV_SSH_TIMEOUT` 之外的时间预算 |

---

## 十四、自测判定规则（不用碰生产库）

判断逻辑是脚本最容易改错的地方，改完先拿历史 CSV 回归：

```bash
# ① 用真实导出的 CSV 直接判（4 列或 16 列都认）
./generateInventoryStatus.sh -f /tmp/db-data-IM_RMW-INVENTORY_LOGS-20261118052402.csv -m --reset-state

# ② 造一份"最新一条就是异常行"的数据，验证告警分支
{ head -1 big.csv; sed -n '5,8p' big.csv; } > /tmp/alarm_case.csv
./generateInventoryStatus.sh -f /tmp/alarm_case.csv -m --reset-state
# → 期望：判定 ERROR，生成 inventory_alarm_*.html

# ③ 紧接着再跑一次，验证 6h 内不重复发
./generateInventoryStatus.sh -f /tmp/alarm_case.csv -m
# → 期望：日志出现"告警持续中…本轮不再重复发信"

# ④ 换回正常 CSV，验证解除通知
./generateInventoryStatus.sh -f big.csv -m
# → 期望：判定 RECOVERED，生成 inventory_recovered_*.html
```

四种判定 + 状态机四个分支都可以用 `-f` + `-m` 在本地跑完，不产生任何数据库负载、不发任何邮件。

---

## 十五、与其他脚本的关系

| 脚本 | 关系 |
|---|---|
| `smtp_send_mail.sh` | **强依赖**。本脚本只负责拼 HTML，投递全交给它（纯 bash，无 curl/python 依赖） |
| `config.env` | **强依赖**。收件人 `RECP_LIST`、SMTP 参数共用同一份，加人减人只改这里；读不到收件人时脚本直接报错退出（rc=4），不再回落到内置清单 |
| `generateWSRReport.sh` | 平级。共用 `BIN_PATH` / `EMAIL_BASE` / 状态目录习惯，互不影响 |
| `check_ldap_status.sh` | 平级。同样走「ssh + zsql + HTML + 发信」，本脚本的状态机是它没有的部分 |
| `generateServerCheck.sh` | 平级。磁盘巡检，与本脚本无耦合 |

三者可以共存于同一份 `config.env` 和同一个 crontab，互不干扰；状态文件各自独立，不要互相覆盖。

---

## 十六、修订记录

| 日期 | 变更 |
|---|---|
| 2026-11-18 | 首版。基于 11-18 的 `444_INVENTORY_LOGS` 样本（40 行：正常 27 / 异常 3 / 业务失败 10）验证判定口径；用 ssh + zsql 替身跑通端到端导出、`TO_CHAR` 回退、0 行采集失败三条分支 |
| 2026-11-18 | **`-k` 扩展为产物保留天数**：同时清理任务目录、本机 CSV、**节点侧 CSV**（原来节点 /tmp 只增不减）；新增 `--csv-keep` 单独覆盖数据文件天数；清理输出带数量与体积；`-h` 改为整段头部不再按行号截断 |
| 2026-11-18 | 节点顺序改为 **plt-b 优先**（a 为备机，`GS-00332`）；与 `export_ddl.sh` 的候选链保持一致 |
| 2026-11-18 | **输出控制改 SQL\*Plus `SET`、SQL 压成单行**：实测 `\pset` 会被 zsql 当作非法 SQL 累积报 `GS-00601`；去掉“简化 SQL 回退”（同一错误重跑无意义），错误摘要只取 GS 码一行，解析容忍前导空格 |
| 2026-11-18 | **取数方式改为管道直连**（对齐 `check_ldap_status.sh`）：去掉远端临时文件与 `bash -lc`，解决 `pr-db-plt-a` 上 `GS-00332 uds_emerg` 连接失败；节点探活改为真连一次实例，失败自动切换；新增 `INV_PROBE_SQL`、`INV_ZSQL_ARGS`，下线 `INV_KEEP_REMOTE_TMP` |

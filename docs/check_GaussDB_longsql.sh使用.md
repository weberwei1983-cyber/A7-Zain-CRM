# check_GaussDB_longsql.sh 使用方法

> GaussDB 100 长 SQL 会话诊断 —— **ssh + zsql（SYSDBA）**，采一份「当前已运行超过 N 秒的活动 SQL」清单，
> 出 HTML 报告；邮件正文按实例各列前 10 条（SQL 文本可折叠），全量明细压 zip 挂附件。

---

## 1. 定位与边界

| 项 | 说明 |
|---|---|
| 做什么 | 抓当前活动会话里已运行超阈值的长 SQL，给出 SID/SERIAL#、已运行时长、等待事件、客户端、完整 SQL 文本与可直接执行的 KILL 语句 |
| 不做什么 | 不 kill 任何会话（只**生成**语句）、不改参数、不做历史趋势（每次都是当下快照） |
| 执行位置 | `pr-k8s01`（10.11.139.85），用户 `bservice` |
| 连接方式 | `ssh omm@<IP>` + 目标机本机 `zsql / as SYSDBA`（与 `export_wsr.sh` 同一套） |
| 权限 | 全部只读 `SELECT` |

---

## 2. 默认范围与节点

| 实例 | b 节点（默认） | a 节点（回退） | 默认纳入 |
|---|---|---|---|
| csa | 10.11.139.115 | 10.11.139.114 | 是 |
| com | 10.11.139.112 | 10.11.139.111 | 是 |
| his | 10.11.139.124 | 10.11.139.123 | 是 |
| smc | 10.11.139.121 | 10.11.139.120 | 是 |
| plt | 10.11.139.118 | 10.11.139.117 | **否**（只读备库，`-schema plt` 才查） |

- 默认 **b 节点优先**，ssh / zsql 任一不通自动回退 a 节点，报告里写明「实际采集节点」，回退时标注原因。
- `--node b` 只查 b（不回退）、`--node a` 只查 a。**注意**：`check_GaussDB_status.sh` / `check_GaussDB_tablespace.sh` 的默认目标已于 2026-12-13 同步改为 b 节点。

---

## 3. 常用命令

```bash
cd /home/bservice/scripts

./check_GaussDB_longsql.sh                    # 4 实例，阈值 60s；仅异常时发信（= --mail-on-alarm）
./check_GaussDB_longsql.sh -schema csa        # 单实例排障
./check_GaussDB_longsql.sh -schema csa,smc    # 多实例
./check_GaussDB_longsql.sh -schema all        # 全部（= 默认 4 个）
./check_GaussDB_longsql.sh -t 300             # 只看跑超 5 分钟的
./check_GaussDB_longsql.sh -w 600 -c 1800     # 自定义 WARN / CRIT 分级
./check_GaussDB_longsql.sh -m                 # 只出报告不发信（手工看）
./check_GaussDB_longsql.sh -M                 # 每轮都发（含 0 命中），验证发信链路用
./check_GaussDB_longsql.sh --mail-on-alarm    # 显式声明「仅异常发信」，cron 里写出来自解释
./check_GaussDB_longsql.sh -n                 # 试运行：只打印将执行的远端命令与 SQL
./check_GaussDB_longsql.sh --list             # 列出实例与节点映射
```

参数：`-schema`（别名，非数据库 schema）、`--node auto|b|a`、`-t/-w/-c`（秒）、`-o`（产物目录）、
`-r`（收件人，分号分隔）、`--mail-on-alarm` / `-M` / `-m`（发信三态，最后出现的生效）、
`-k`（产物保留天数，默认 3）、`--no-prune`、`-n`、`-h`。

---

## 4. 判读口径（均对过官方文档，勿凭直觉改）

| 项 | 口径 | 依据 |
|---|---|---|
| 时长 | `(SYSDATE - SQL_EXEC_START) * 86400` 秒 | 产品文档「网络故障定位手段」 |
| `ELAPSED_TIME` | 会话**累计**统计微秒，**不**等于本条语句耗时，不参与判定 | DV_SESSIONS 字段说明 |
| 连接方式 | `DV_SESSIONS LEFT JOIN DV_SQLS` | DV_SQLS 文档明确「只存 DML」；INNER JOIN 会丢 DDL 会话 |
| 文本兜底 | 未命中 DV_SQLS 时取 `CURRENT_SQL`（1024 字节） | 字段说明 |
| 过滤 | `TYPE='USER'` + `STATUS='ACTIVE'` + `SQL_EXEC_START < SYSDATE - N/86400` | 原参考 SQL 无过滤，会混入 IN-ACTIVE 历史 SQL |
| KILL | 只为 `TYPE='USER'` 且非 SYS/SYSDBA/SYSTEM 生成 | 后台/复制/JOB 会话误杀 = 实例级风险 |
| KILL 语法 | `ALTER SYSTEM KILL SESSION 'sid,serial#';` | SID 与 SERIAL# 必须成对，不匹配报 GS-00683 |

分级：`> 阈值` 入报告，`>= WARN` 记 WARN，`>= CRIT` 记 CRIT。
**退出码**：0 正常 / 1 WARN / 2 CRIT / 3 采集失败（优先级 3 > 2 > 1）。

---

## 5. 产物

`/home/bservice/email/A7_Zain_CRM_LongSQL_<YYYYMMDDHHMMSS>/`

| 文件 | 用途 |
|---|---|
| `longsql_<库>.tsv` | 单库明细（17 列长表，机读） |
| `longsql_all.tsv` | 各库合并明细 |
| `sum_inst.tsv` | 单库执行摘要（节点/IP/主机/命中/CRIT/WARN/最长/状态） |
| `longsql_<时间>.html` | 人读报告（汇总卡片 + 分实例明细 + 口径说明；表格固定列宽，SQL 可折叠、默认展开） |
| `longsql_mail.html` | 邮件正文（每实例前 10 条 + 各实例计数，SQL 折叠） |
| `raw/<库>_longsql.txt` | 远端原始输出（含未截断 SQL 文本，排障用） |
| `run.log` | 执行日志（**不进附件**） |
| `<任务名>.zip` | 邮件附件（HTML + TSV + raw） |

---

## 6. 定时执行

```bash
# 每 30 分钟一次；--mail-on-alarm = 无命中且无采集失败时静默（不打包不发信，报告照留）
*/30 * * * * /home/bservice/scripts/check_GaussDB_longsql.sh --mail-on-alarm -k 3 >> /home/bservice/email/log/longsql_cron.log 2>&1

# 只要业务时段
*/30 8-20 * * * /home/bservice/scripts/check_GaussDB_longsql.sh --mail-on-alarm -k 3 >> /home/bservice/email/log/longsql_cron.log 2>&1
```

收件人跟随 `config.env` 的 `RECP_LIST`（与 WSR 共用），要单独一套用 `-r "a@x.com;b@y.com"`。
**HTML/txt 直接当附件会被浪潮网关掐断，所以脚本统一压 zip**。

### 发信三态（命令行最后出现的那个生效）

| 参数 | 行为 | 用途 |
|---|---|---|
| `--mail-on-alarm`（默认） | 有长 SQL 命中 **或** 至少一个实例采集失败才发；无异常时**连 zip 都不打**，只留报告 | cron 定时 |
| `-M` / `--mail-always` | 每轮都发，含 0 命中 | 验证发信链路 |
| `-m` / `--no-mail` | 完全不发，只采集出报告 | 手工排障 |

口径与 `generateServerCheck.sh` / `check_ldap_status.sh` 的 `MAIL_ON_ALARM` 一致。
日志里会明写判定依据：`按 --mail-on-alarm 跳过打包与发信` / `邮件：未发送（无告警，--mail-on-alarm）`。

---

## 7. 常见问题

| 现象 | 处理 |
|---|---|
| `全部候选节点均不可用` | 先 `ssh omm@<bIP> true` 验互信；再 `--node a` 试 a 节点 |
| `zsql 登录失败（SYSDBA 两种写法均不通）` | 确认目标机实例在跑、`zsql / as SYSDBA` 可手工登录 |
| 命中数比预期少 | 检查 `LONGSQL_TIMEOUT` 参数（过高会让慢 SQL 不进统计），以及是否被 `TYPE='USER'` 过滤掉后台会话 |
| 报告里 KILL 列是 `-` | 该会话不是 `USER` 类型，或登录用户是 SYS/SYSDBA/SYSTEM，属有意排除 |
| 正文写着「回退」 | b 节点不可达，已自动切 a；需安排人查 b 节点 ssh/实例状态 |

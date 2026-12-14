# check_GaussDB_status.sh 使用方法

> GaussDB T 多库巡检采集脚本 —— **ssh + zsql（SYSDBA）** 模式，与 `export_wsr.sh` / `export_ddl.sh` 同一套连接方式。
> 采集结果既落机读 TSV，也生成人读 HTML 与「邮件摘要片段」，可直接被 `generateWSRReport.sh` 引用。

---

## 1. 定位与边界

| 项 | 说明 |
|---|---|
| 做什么 | 按检查项逐库采集实例状态、连接、锁、长 SQL、资源、表空间、主备延迟 |
| 不做什么 | **不发邮件、不打包**（由 `generateWSRReport.sh` 统一发信）；不做跨次状态比对（不落状态文件） |
| 执行位置 | `pr-k8s01`（10.11.139.85），用户 `bservice` |
| 连接方式 | `ssh omm@<IP>` + 目标机本机 `zsql / as SYSDBA`（两种连接串写法自动探测） |
| 权限 | 全部只读 `SELECT`；不改任何参数、不 kill 会话 |

---

## 2. 检查项

### 2.1 常驻（15 项，日报里跑）

| 项 | 内容 | 告警阈值 |
|---|---|---|
| A1 | 关键参数（SESSIONS / LONGSQL_TIMEOUT / STATS_LEVEL / LOCK_WAIT_TIMEOUT 等 9 个） | LONGSQL_TIMEOUT>3 警告；STATS_LEVEL≠TYPICAL 警告；LOCK_WAIT_TIMEOUT<10000ms 警告 |
| B1 | 实例状态（DV_DATABASE） | STATUS≠OPEN 或 OPEN_STATUS≠READ WRITE → 严重；LOG_MODE≠ARCHIVELOG → 警告 |
| B2 | 实例启动信息（DV_INSTANCE，含 STARTUP_TIME） | 仅记录，**不做重启比对** |
| C1 | 连接使用率（DV_SESSIONS / DV_PARAMETERS） | ≥80% 警告，≥90% 严重 |
| D1 | 正在执行且 >30s 的 SQL | ≥60s 警告，≥120s 严重 |
| D2 | 锁等待与阻塞链（谁在等、等谁） | ≥30s 警告，≥120s 严重 |
| F1 | 内存使用（DV_MEM_STATS） | ≥85% 警告，≥95% 严重 |
| F2 | 数据缓冲区脏页占比 | ≥50% 警告 |
| F3 | 系统统计（累计值）+ 缓冲命中率 | 命中率<95% 警告 |
| F4 | 库缓存软解析命中率 | <90% 警告 |
| F5 | 等待事件 Top10（累计） | 仅记录 |
| H3 | 主备复制延迟（DV_HA_SYNC_INFO） | 未连接 → 严重；REPLAY_LAG ≥60s 警告，≥300s 严重；无备机时记「未采集」 |
| G3 | 归档日志（DV_ARCHIVED_LOGS）+ 归档参数 | 归档占比 ≥92% 警告、≥96% 严重；超 30 天未归档警告、90 天严重 |
| G4 | 在线 redo（DV_LOG_FILES）：容量 / 使用率 / 本轮起止 / 速率 / ETA / 切组节奏 | 剩余 <5% **且** 归档 ≥92% 才警告；速率与 ETA 只出 INFO |
| L1 | 主机文件系统（目标机 `df -hP`） | 最紧挂载点 ≥80% 警告，≥90% 严重 |

#### G4 的 redo 时间口径（2026-11-21 新增）

`DV_LOG_FILES` **没有任何时间列**，所以「本组什么时候开始写」必须靠归档串起来：

| 报告字段 | 取值方式 |
|---|---|
| 本轮起始 | 上一个归档组的 `NEXT_TIME`（该组写满切走的时刻 = 本组开始记录的时刻） |
| 已运行 | `SYSDATE − 本轮起始` |
| 写入速率 | 已写字节 ÷ 已运行时长（MB/h） |
| 预计切换 | `SYSDATE + 剩余容量 ÷ 速率` |
| 切组节奏 | 各归档组 `NEXT_TIME` 相邻差，取**众数**（按 10 分钟分桶）定常规节奏；中位/平均仅作旁证 |
| 距上组（明细列） | 本组 `NEXT_TIME − 上组 NEXT_TIME`，常态约 1440 分钟（表格里 ≥2h 显示为 `24.0h`） |

redo 写满切组是**正常循环**，因此速率 / ETA / 节奏都只出 INFO；唯一报 WARN 的组合是「剩余 <5% 且归档占比 ≥92%」，即马上写满又清不出去（切组会被卡住、实例将挂起）。字段验证用 `sql/probe_redo_window.sql`。

**为什么用众数**：pr-db-smc-a 实测 12 组间隔里 7 组是 1440 分钟、5 组集中在 11-14~11-17 加速（1~493 分钟），中位数因此被拉到 12 小时，看起来像「常规半天切一次」。改众数后报告写的是「常规每 24.0 小时切一组（中位 12.0 小时），其中 6 组明显加快，最快一组 0.8 分钟写满（瞬时约 43 MB/s）」——常态和异常各自说清楚。

### 2.2 与表空间巡检的分工

表空间（G1）已从本脚本移除，改由 `check_GaussDB_tablespace.sh` 独立负责：那边有 `TOTAL_SIZE` 单位判定、剩余空间绝对值、碎片对账，
一个指标只保留一处来源与一套阈值。日报里两段结果会拼在同一个「巡检摘要」小节内展示。

### 2.3 `--deep` 追加（手工排障，开销大）

`C2 C3 D3 D4 E1 E3 F6 G2 G3 G4 G5 H1 H2 H4 I1 I2 I3 I4 I5 J1 J4 K1~K7`

其中 G5（段排行）、I2（统计信息）、K1~K7（Flowable 空间诊断）在几张大表上会扫全表，**只在低峰期手工跑**。
E2 / J2 / J3 需要绑定变量（SQL_ID、快照号、时间区间），不放进脚本。

`K7` 可能需要几分钟，超时用 `QUERY_TIMEOUT=600 ./check_GaussDB_status.sh --deep`。

---

## 3. 用法

```bash
./check_GaussDB_status.sh                    # 5 个实例 / 12 项，产物落 ${TASKDIR}/db_status
./check_GaussDB_status.sh --deep             # 追加重查询
./check_GaussDB_status.sh --only com,his     # 只跑指定库
./check_GaussDB_status.sh --out /tmp/status  # 指定产物目录
./check_GaussDB_status.sh --db "com|10.11.139.112" --db "plt|10.11.139.118"   # 指定目标（可重复；默认已是 b 节点，回 a 用 .111）
./check_GaussDB_status.sh --list             # 列出检查项
./check_GaussDB_status.sh -n                 # 试运行，只打印命令
```

环境变量：`SSH_USER`（默认 omm）、`SSH_PORT`、`ZSQL_BIN`、`QUERY_TIMEOUT`（默认 60 秒）、`GS_DB_TARGETS`（`别名|IP;别名|IP`）。

---

## 4. 产物

**默认位置**：`--out` 不传时，产物落在 `${SCRIPT_PATH}/A7_Zain_CRM_WSR_Report_<日期>00/db_status`，
即与日报同一个任务目录（`SCRIPT_PATH` 默认 `/home/bservice/email`）。
以前默认落当前工作目录，手工在 `/home/bservice/scripts` 下执行会在脚本旁边堆出一串
`db_status_20261118_174841` 之类的目录；现在不会再污染脚本目录。`--out` 仍可随意覆盖。


```
<out>/
├── db_status_<库>.tsv          单库明细（长表）
├── db_status_all.tsv           全部库合并明细
├── db_status_email.html        邮件用「巡检摘要」片段（只含告警，内联样式）
├── db_status_<日期>.html       完整报告（告警汇总 + 分实例明细）
├── summary.txt                 计数，供上层解析
├── raw/<库>_<项>.txt           采集失败或该检查项报错时的原始输出
└── run.log                     执行日志
```

`db_status_*.tsv` 列（Tab 分隔）：

```
库  检查项  对象  指标  实测值  明细  结论  建议
com  D1      1288  ELAPSED_S 372.5 user=IBS;ip=10.20.3.11;event=enq: TX;... CRIT 已执行超 2 分钟，确认是否缺索引/统计信息过期
```

结论取值：`OK` / `WARN` / `CRIT` / `INFO`（仅记录，不告警）/ `UNKNOWN`（该项没取到数据）。

`summary.txt` 关键键：`CRIT` `WARN` `UNKNOWN` `OK` `ROWS` `INSTANCES_FAIL` `STATUS_RC`。

---

## 5. 退出码

| 码 | 含义 |
|---|---|
| 0 | 全部采集成功且无告警 |
| 1 | 存在 WARN |
| 2 | 存在 CRIT |
| 3 | 至少一个库采集失败（ssh / zsql / 登录 / 上传） |

单库失败**不会中断**其余库。`generateWSRReport.sh` 只在 2/3 时把整条日报记为失败，WARN 不改变退出码（否则一条 80% 使用率的表空间会把作业天天判失败）。

---

## 6. 容错设计

- **每项一条 SQL**：某条报错（字段/视图不存在）只把该项记 `UNKNOWN`，其他项照常。
- **同项内多条语句**：靠前的放最关键的那条，前一条失败不影响已输出的行。
- **行格式固定**：`检查项|对象|指标|数值|明细`；所有列套 `NVL`，自由文本 `REPLACE` 掉 `|` 与换行，避免 NULL 吞行、切分错位。
- **每项独立超时**：远端有 `timeout` 时按 `QUERY_TIMEOUT` 限制，卡死不会拖垮整轮。

---

## 7. 待现场核对的字段

文件 `数据库监控巡检SQL.sql` 里标 ⚠ 的几处，本脚本按文档照抄，**首跑请确认**：

| 位置  | 待核对                                       | 不符时的表现                   |
| --- | ----------------------------------------- | ------------------------ |
| G3  | `DV_ARCHIVED_LOGS.DELETED` 取值             | 归档项恒为 0                  |
| D4  | `DV_ALL_TRANS.STATUS` 结束态是否 `END`         | 已结束事务被当长事务               |
| D2  | `DV_SESSION_WAITS.SECONDS_IN_WAIT`        | 该项退化为「有等待的会话」（无秒数）       |
| F5  | `TIME_WAITED_MIRCO` 拼写                    | F5 整项 UNKNOWN            |
| H3  | `DV_HA_SYNC_INFO` 是否存在                    | 无备机时 UNKNOWN，属预期         |
| K5  | `DBMS_LOB.GETLENGTH`                      | 仅 `--deep`，UNKNOWN 不影响日报 |

---

## 8. 与日报脚本的关系

`generateWSRReport.sh` 在 DDL 之后调用本脚本：

```
WSR 导出 → DDL 导出 → 【本脚本：巡检采集】 → 汇总 → 打包 → 发信
```

- 产物目录自动为 `${LOCAL_DIR}/db_status`（与 `wsr/`、`ddl/` 平级），随压缩包一起发给收件人；
- 邮件正文在**原 WSR/DDL 表格下方**追加「数据库巡检摘要」小节，**只列告警**；无告警时是一行绿字；
- `status.tsv` 末尾多一段 `[STATUS]`（每库 CRIT/WARN/UNKNOWN/OK 计数 + `STATUS_RC`）。

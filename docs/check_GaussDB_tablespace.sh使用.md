# check_GaussDB_tablespace.sh 使用方法

> GaussDB T 表空间巡检采集脚本 —— **ssh + zsql（SYSDBA）** 模式，与 `check_GaussDB_status.sh` 同一套骨架。
> 核心解决一件事：`ADM_TABLESPACES.TOTAL_SIZE` 的单位是「字节」还是「页」，判错会让所有数字差 8192 倍且不报错。

---

## 1. 定位

| 项 | 说明 |
|---|---|
| 做什么 | 每库采集表空间：总大小/已用/剩余/使用率/数据文件数，判单位、判告警；`--deep` 出大户与碎片对账 |
| 不做什么 | 不发邮件、不打包；不做 OS 层 `du`/`df`（库内没有数据文件视图，扩容判断请上主机看） |
| 执行位置 | `pr-k8s01`（10.11.139.85），用户 `bservice` |
| 连接方式 | `ssh omm@<IP>` + 目标机 `zsql / as SYSDBA`（两种连接串写法自动探测） |
| 权限 | 全部只读 `SELECT`；`ADM_*` 是 DBA 视图，需 omm/sys 登录 |

---

## 2. 检查项

### 2.1 常驻（4 条 SQL）

| 项 | 内容 | 说明 |
|---|---|---|
| TS1 | 表空间总览 | `ADM_TABLESPACES`：名称/类型/状态/文件数/TOTAL_SIZE/USED_SIZE（**只取原始值**，换算在本地做） |
| DF1 | 数据文件清单 | `DV_DATA_FILES`：表空间 / 序号 / 路径 / 大小 / 自动扩展 / 上限 / 状态 |
| TSM | 表空间 ID → 名称映射 | `DV_DATA_FILES` 只给 `TABLESPACE_ID`，靠它对上名字 |
| TS0 | 单位自检 | `ADM_SEGMENTS` 的字节总量，用于反推 TOTAL_SIZE 的单位 |

**数据文件与表空间怎么关联**：`DV_DATA_FILES` 没有表空间名，只有 `TABLESPACE_ID`。
所以 DF1 与 TSM 各查一次，本地按 ID 做 join；映射不到时按 `TS#<id>` 展示，**不丢数据**。

**列名容错**：`DV_DATA_FILES` 的列在各版本上不完全一致（尤其「序号」列），DF1 依次尝试
`TABLESPACE_NAME + FILE_ID` → `TS#id + FILE_ID` → `TS#id + FILE_NO` → `TS#id + ID`；
TSM 依次尝试 `ADM_TABLESPACES(TABLESPACE_ID)` → `DV_TABLESPACES(ID)` → `ADM_TABLESPACES(ID)`。
本地只采纳**第一个真正返回数据**的那一组，其余自动丢弃，不会出现重复行。

### 2.2 `--deep` 追加

| 项 | 内容 | 判读 |
|---|---|---|
| TS3 | 按 schema 汇总占用 | 谁占得多 |
| TS4 | Top30 大户（表/索引） | 定位「谁把表空间吃掉了」 |
| TS5 | 单表「数据 + 索引」合计 | `INDEX_MB/TABLE_MB > 0.5` 警告，索引可能建多了 |
| TS6 | 已用 vs 段实际占用对账 | 差额 >20% 警告，有碎片，建议 `SHRINK SPACE` + 重建索引 |
| DF3 | 数据文件路径归属 | 按目录分组，确认文件是否都落在同一挂载点 |
| DF4 | 数据文件上限余量 | 已达单文件上限且 `AUTO_EXTEND=N` → 严重（下一笔写入就报错） |

`--deep` 的 4 项都要扫 `ADM_SEGMENTS`（全库段），大库几十秒，**不要放进 cron**。

---

## 3. 单位判定（本脚本最关键的部分）

```
比值 = Σ(所有表空间 USED_SIZE) ÷ Σ(ADM_SEGMENTS.BYTES)

比值 ≈ 1        → 单位是「字节」
比值 ≈ 1/8192   → 单位是「页」，实际大小 = TOTAL_SIZE × PAGE_SIZE
```

- 判定结果写进报告的「三、口径与判定说明」和 `db_tablespace_status_all.tsv` 的 `TS0 … UNIT` 行，可回查依据。
- 段数据取不到（视图不存在 / 无权限）时按「字节」处理，并标注**未校验**。
- 可强制覆盖：`--unit byte` / `--unit page`，或环境变量 `TS_UNIT`。

> 为什么不用「看量级」猜：1 亿字节≈95 MB、1 亿页≈781 GB，两者都在合理范围内，量级判断会翻车。

**第二道校验（数据文件）**：`DF9 UNIT_CHECK` 用「Σ数据文件字节 ÷ Σ表空间总量」再验一次。

- 比值落在 **0.5~2.0** → 一致，单位判定得到二次印证；
- 超出该区间 → 判为「不一致」并给 WARN，基本只会在单位判错时出现（差 8192 倍）；
- 区间故意放宽，因为文件清单可能不含 temp/undo 或受权限限制而不完整，收紧会天天误报。

---

## 4. 用法

```bash
./check_GaussDB_tablespace.sh                     # 5 库常驻检查，产物落 ${TASKDIR}/db_tablespace_status
./check_GaussDB_tablespace.sh --deep              # 加大户排行/碎片对账
./check_GaussDB_tablespace.sh --only com,his      # 只跑指定库
./check_GaussDB_tablespace.sh --out /tmp/ts       # 指定产物目录
./check_GaussDB_tablespace.sh --unit page         # 强制单位
./check_GaussDB_tablespace.sh --db "com|10.11.139.112" --db "plt|10.11.139.118"   # 默认已是 b 节点，回 a 用 .111
./check_GaussDB_tablespace.sh --list              # 列出检查项
./check_GaussDB_tablespace.sh -n                  # 试运行
```

环境变量：`SSH_USER`（默认 omm）、`SSH_PORT`、`ZSQL_BIN`、`QUERY_TIMEOUT`（默认 60s）、`GS_DB_TARGETS`、
`TS_NOTICE_PCT`（默认 80）、`TS_WARN_PCT`（默认 85）、`TS_CRIT_PCT`（默认 95）、`TS_SMALL_CAP_MB`（小容量阈值，默认 1024 MB，设 0 关闭该规则；旧变量 `TS_WARN_FREE_MB` 仍作别名兼容）、`TS_UNIT`。

---

## 5. 告警口径

**脚本 / 邮件 `db_tablespace_status_email.html` / 报告 `db_tablespace_status_<日期>.html` 三处共用同一份阈值变量，判定链只写一处。**

| 优先级 | 条件 | 级别 | 建议 |
|---|---|---|---|
| ① | 使用率 ≥ `TS_CRIT_PCT`（95%） | **严重（红）** | 立即扩容或清理历史数据 |
| ② | 使用率 ≥ `TS_WARN_PCT`（85%） | **告警（橙）** | 安排扩容或数据清理 |
| ③ | 容量 ≤ `TS_SMALL_CAP_MB`（1024 MB）**且** 使用率 ≥ `TS_NOTICE_PCT`（80%） | **告警（橙）** | 小表空间见底快，尽快扩容 |
| ④ | 使用率 ≥ `TS_NOTICE_PCT`（80%） | **关注（黄）** | 进入关注区间，留意增长趋势 |
| ⑤ | 其余 | 正常（绿） | — |
| — | TS5 `IDX_RATIO ≥ 0.5`（deep） | 警告 | 索引可能建多了 |
| — | TS6 `GAP > 20%`（deep） | 警告 | 有碎片，`SHRINK SPACE` + 重建索引 |

判定按 ①→⑤ **单向下降**，先命中先生效，因此不存在「81% 判关注、78% 反被判告警」的倒挂。
例：85% → 橙；90% 且容量 1 GB → 橙（②命中）；82% 且容量 900 MB → 橙（③命中）；82% 且容量 5 GB → 黄（④）；
80% 且容量 80 GB → 黄；79.99% → 正常。

**为什么③看「容量」而不是「剩余」**：小表空间百分比到 80% 时剩余可能只有几十 MB，扩容余量极其有限；
而 1 GB 的空表空间（`used=0`、剩余 1024 MB）毫无风险。用「容量 + 使用率」双条件，既兜住小表空间，
又不会把空表空间刷成告警（旧版「剩余 <1024 MB 就告警」就栽在这上面）。想把③关掉，设 `TS_SMALL_CAP_MB=0`。

**取整口径（避免显示与判定自相矛盾）**：使用率先按报告的 2 位小数取整再判档（`79.9999%` 显示成
`80.00%` 就必须判黄），容量按 0.1 MB 取整再与 `1024` 比（`1024.04 MB` 显示成 `1024.0` 就按小容量算）。

> `temp` / `undo` 波动大属正常，业务表空间持续上涨才需要处理。

---

## 6. 产物

**默认位置**：`--out` 不传时，产物落在 `${SCRIPT_PATH}/A7_Zain_CRM_WSR_Report_<日期>00/db_tablespace_status`，
即与日报同一个任务目录（`SCRIPT_PATH` 默认 `/home/bservice/email`）。
以前默认落当前工作目录，手工在 `/home/bservice/scripts` 下执行会在脚本旁边堆出一串
`db_status_20261118_174841` 之类的目录；现在不会再污染脚本目录。`--out` 仍可随意覆盖。


```
<out>/
├── db_tablespace_status_<库>.tsv       单库明细（长表）
├── db_tablespace_status_all.tsv        全部库合并
├── db_tablespace_status_email.html     邮件用片段（只含告警）
├── db_tablespace_status_<日期>.html    完整报告（告警汇总 + 分实例明细 + 口径说明）
├── summary.txt                         计数（CRIT/WARN/UNKNOWN/TABLESPACES/STATUS_RC）
├── raw/<库>_<项>.txt                   采集失败项的原始输出
└── run.log
```

TSV 列（Tab 分隔）：

```
库  检查项  表空间  指标  数值  明细  结论  建议
com TS1    USERS  USED_PCT 86.00 total=102400.0 MB;used=88064.0 MB;free=14336.0 MB;files=8;type=PERMANENT;status=ONLINE  WARN 使用率 86.00%，已达告警线 85%，安排扩容或数据清理
com DF1    USERS  SIZE_MB   500.0 path=/opt/gaussdb/data/data_dn1/users_01.dbf;seq=1;auto=YES;max_gb=32.00;status=ONLINE    INFO
```

结论取值：`OK` / `WARN` / `CRIT` / `INFO` / `UNKNOWN`。

---

## 7. 退出码

| 码 | 含义 |
|---|---|
| 0 | 无告警 |
| 1 | 存在 WARN |
| 2 | 存在 CRIT |
| 3 | 至少一个库采集失败 |

单库失败不中断其余库；`generateWSRReport.sh` 只在 2/3 时把日报记为失败。

---

## 8. 现场要注意的两个前提

1. **`ADM_SEGMENTS` 要能查**。它是 TS0 的唯一数据源，取不到时单位退回「按字节」并标未校验——
   报告里会明确写出来，看到「未校验」就手工核对一次。
2. **temp/undo 在共享存储模式下要连对节点才查得到**。本脚本连的是各库主节点；若某个实例是备机、
   或 temp 在另一个节点上，对应表空间可能缺失，属正常现象，不影响其它表空间。

---

## 9. 与日报脚本的关系

```
WSR → DDL → 实例巡检 → 【本脚本：表空间】→ status.tsv → 邮件 → 打包
```

- 产物目录固定为 `${LOCAL_DIR}/db_tablespace_status`（与 `wsr/`、`ddl/`、`db_status/` 平级），随附件发出；
- 邮件里拼在「巡检摘要」单元格的下半部分（子标题「表空间容量」），**只列告警**；
- 无告警时一行绿字，带「最紧的表空间 + 使用率 + 剩余」，比单纯「正常」有信息量；
- `status.tsv` 末尾多一段 `[TABLESPACE]`（每库 CRIT/WARN/UNKNOWN/表空间数 + `TS_RC`）。

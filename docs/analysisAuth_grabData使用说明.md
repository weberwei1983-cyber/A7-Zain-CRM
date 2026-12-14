# analysisAuth_grabData.sh 使用说明

A7 ZAIN CRM 鉴权数据抓取脚本：一次性导出 `INGP_AUTH` 鉴权模型的 9 张核心表（DDL + 全表数据 CSV），本地留存并打包邮件外发，供鉴权关系分析使用。

---

## 1. 部署

| 项 | 值 |
|---|---|
| 目标机 | `10.11.139.85`（`pr-k8s01`），用户 `bservice` |
| 脚本路径 | `/home/bservice/scripts/analysisAuth_grabData.sh`，权限 `755` |
| 依赖 | `smtp_send_mail.sh`、`config.env` 同目录；`ssh`/`scp`/`awk`/`zip` |
| 数据库 | `smc` 实例 `INGP_AUTH` schema；节点 b `10.11.139.121` 优先，回退 a `10.11.139.120` |
| 认证 | ssh `omm` 免密 → `zsql '/ as SYSDBA'`（os 认证） |

部署命令（在 VPN 连通后于本机执行）：

```bash
scp analysisAuth_grabData.sh bservice@10.11.139.85:/home/bservice/scripts/
ssh bservice@10.11.139.85 'chmod 755 /home/bservice/scripts/analysisAuth_grabData.sh; \
  sed -i "s/\r$//" /home/bservice/scripts/analysisAuth_grabData.sh; \
  /home/bservice/scripts/analysisAuth_grabData.sh -n | head -40'
```

> 上传后必做 `sed -i 's/\r$//'`：Windows 侧生成的脚本若带 CRLF，Linux 上会报 `$'\r': command not found`。

---

## 2. 抓取清单（t0~t6，顺序固定）

| 序 | 表 | 说明 |
|---|---|---|
| t0 | `SYS_APP` | 应用 |
| t1 | `SYS_ACCOUNT` | 账号（含 `LOGIN_PASS`、`SALT`） |
| t11 | `SYS_USER` | 用户（含证件/手机等个人信息） |
| t12 | `SYS_COMPANY` | 公司 |
| t2 | `SYS_ACCOUNT_ROLE_RELA` | 账号-角色关系 |
| t3 | `SYS_ROLE` | 角色 |
| t4 | `SYS_FUNCTION` | 功能（菜单/按钮） |
| t5 | `SYS_ROLE_FUNCTION_RELA` | 角色-功能关系 |
| t6 | `SYS_GROUP` | 用户组 |

可用 `--tables "T1 T2 ..."` 临时替换清单（例如加 `SYS_DICT`、`SYS_APP_FIELD_RELA`）。

---

## 3. 参数

```
-t, --taskname <名>            任务名，默认 A7_Auth_Analysis_<yyyyMMdd_HH24MISS>
                               只允许字母/数字/._-；同名目录会先归档日志再清空重建
-o, --outdir <目录>            输出根目录，默认 /home/bservice/email
    --db-ip <IP>               强制节点（默认 b 10.11.139.121 → a 10.11.139.120 回退）
    --schema <名>              schema，默认 INGP_AUTH
    --tables "T1 T2 ..."       覆盖内置 9 表清单
    --exp-tables               实验开关：先试 EXP TABLES=（本环境返回 GS-00601，会自动回退）
-n, --dry-run                  只打印 SQL/命令，不连库、不发信
-m, --no-mail                  只导出打包，不发信
    --no-ddl                   只导数据 CSV
    --no-data                  只导 DDL
    --max-rows <N>             单表行数上限，0=不限（默认 0=全表）
    --max-mb <N>               CSV 总体积上限 MB（默认 128，0=不限）
    --mask                     敏感列脱敏（默认关闭=原样导出）
    --no-bom                   CSV 不带 UTF-8 BOM（默认带）
-p, --prune-old [天]           清理超期任务目录（默认 KEEP_DAYS=3 天）
    --no-prune                 本次不清理历史目录
    --keep-old                 不清空同名任务目录
    --keep-remote              保留数据库节点上的临时工作目录
-r, --recp "a@x;b@y"           临时覆盖收件人（默认 config.env 的 RECP_LIST）
    --mail-retry <N>           发信重试次数，默认 5（即最多 6 次尝试）
    --mail-retry-interval <S>  重试间隔秒，默认 300
-h, --help                     帮助
```

### 典型用法

```bash
./analysisAuth_grabData.sh                       # 常规：全量导出 + 发信
./analysisAuth_grabData.sh -n                    # 上线前先看要执行什么
./analysisAuth_grabData.sh -t A7_Auth_Probe -m   # 小样试跑，不发信
./analysisAuth_grabData.sh --no-ddl              # 只要 CSV
./analysisAuth_grabData.sh --no-data             # 只要表结构
./analysisAuth_grabData.sh --mask                # 口令与个人信息脱敏
./analysisAuth_grabData.sh -r "a@x.com;b@y.com"  # 单独发给指定人
```

---

## 4. 产物结构

```
/home/bservice/email/<TASKNAME>/
├── ddl/
│   ├── INGP_AUTH_all_ddl.sql        9 表合并 DDL（EXP CONTENT=METADATA_ONLY FILETYPE=TXT）
│   ├── per_table/_preamble.sql      会话前言（NLS / CURRENT_SCHEMA）
│   └── per_table/<表>.sql           每表一份：DROP→CREATE→COMMENT→INDEX，可单独执行
├── csv/
│   ├── SYS_APP.csv
│   ├── SYS_ACCOUNT.csv
│   ├── SYS_USER.csv
│   ├── SYS_COMPANY.csv
│   ├── SYS_ACCOUNT_ROLE_RELA.csv
│   ├── SYS_ROLE.csv
│   ├── SYS_FUNCTION.csv
│   ├── SYS_ROLE_FUNCTION_RELA.csv
│   └── SYS_GROUP.csv
├── _manifest.tsv                    表名 / 行数 / 列数 / 字节 / 耗时 / 状态
├── _README.txt                      本次导出口径说明（随附件一起发）
├── _unknown_types.txt               仅当出现未识别列类型时生成
├── email_body_<时间戳>.html         邮件正文
├── <TASKNAME>.zip                   附件（ddl/ + csv/ + manifest + README，不含 log/）
├── log/analysisAuth_grabData.log    编排日志
└── status.tsv                       结构化结果
```

---

## 5. CSV 口径

| 列类型 | 输出 |
|---|---|
| `VARCHAR` / `CHAR` | `"值"`，内部 `"` → `""`，换行/回车 → 空格 |
| `DATE` / `TIMESTAMP` | `"YYYY-MM-DD HH24:MI:SS"` |
| `NUMBER` / `BINARY_BIGINT` 等数值 | `"十进制文本"` |
| `BOOLEAN` | `"TRUE"` / `"FALSE"` |
| `RAW` / `BLOB` / `CLOB` 等 | 空字段占位（仅保证列数对齐，内容不导出） |
| `NULL` | 空字段（不加引号） |

- 首行为列名；UTF-8 带 BOM，Excel 双击不乱码（`--no-bom` 可关）。
- 每表导完与 `SELECT TO_CHAR(COUNT(*))` 核对行数；COUNT 取不到时退化为用 `zsql` 的 `N rows fetched` 兜底；两者都没有才标 `WARN`。
- **整行是单列串联出来的**：`'@R@'||字段1||','||字段2...`。若改成多个 SELECT 列，`zsql` 会用空格把各列对齐输出，CSV 就变成空格分隔（首版踩过）。
- 无 `ORDER BY` 时数据库不保证行序；需要稳定顺序请自行按主键排序。

### 脱敏（`--mask`）

| 表.列 | 处理 |
|---|---|
| `SYS_ACCOUNT.LOGIN_PASS` / `SALT` | 非空输出 `***`，NULL 仍为空 |
| `SYS_USER.ID_CARD_NUMBER` / `MOBILE` / `TELEPHONE_NUMBER` / `FACSIMILE_TELEPHONE_NUMBER` | 同上 |

默认关闭（原样导出）。**外发前请确认数据合规要求**：默认产物含口令散列与个人信息。

---

## 6. 执行流程

1. 自举 bash → 加载 `config.env` → 解析参数 → 目录准备（同名任务：归档旧日志 → 清空重建）
2. 前置检查：发信脚本、打包工具、`ssh/scp/awk` 依赖
3. 节点选择：逐候选做「ssh 互信 → zsql 存在 → 登录自测」三连检，首个通过者胜出
4. DDL：直接执行 `EXP USERS=INGP_AUTH CONTENT=METADATA_ONLY FILETYPE=TXT SKIP_COMMENTS=N`（整 schema，72 张）→ scp 回传 → 按表边界拆分并只保留 9 张 → **合并版重建为仅 9 张**（剔除备份/其它表）→ 校验 9 张齐全。加 `--exp-tables` 才会先试 `EXP TABLES=<schema>.<table>,...`（本环境必被拒，仅作实验）
5. CSV：逐表取 `ADM_TAB_COLUMNS` 列元数据 → 按类型生成投影 SQL → zsql 执行 → 抽取行 → 行数核对
6. 生成 `_manifest.tsv` / `_README.txt` / `status.tsv` / HTML 正文 → 打包 → 发信
7. 清理远端临时目录、清理超期任务目录

单表失败不中断其余表；DDL 与 CSV 两段互不影响。

---

## 7. 退出码

| 码 | 含义 |
|---|---|
| 0 | 全部成功（或 `--dry-run` 走完） |
| 1 | DDL 失败或部分表失败（**仍会发信**，正文标注失败项） |
| 2 | 前置检查失败 / 节点全部不可用 / 收件人未配置 |
| 3 | 发信失败（rc=2/3/4 类失败会按间隔重试） |

发信容错沿用 WSR 日报口径：`rc=2`（连接）/`rc=3`（协议传输）/`rc=4`（收件人全拒）重试，默认间隔 300 秒、最多 5 次；`rc=1`（参数环境）不重试。

---

## 8. 注意事项与已知限制

1. **不能同时 `--no-ddl --no-data`**，脚本会直接报错退出。
2. **DDL 里的 `CREATE TABLE` 不带 schema 前缀**（EXP 输出特性），依赖 `per_table/_preamble.sql` 里的 `ALTER SESSION SET CURRENT_SCHEMA`；单独执行某表 DDL 时请先执行 preamble 或在同 schema 会话内执行。
3. **长字段折行**：`zsql` 按显示宽度折行，脚本会把续行拼回同一 CSV 行。2026-12-06 实测（`PK-P`+`UBLIC` 跨行）拼接后值完整、未插入空格。
4. **本环境 `EXP TABLES=<schema>.<table>,...` 不被接受**（2026-12-06/07 两次实测 `GS-00601 [1:21] invalid option for EXPORT`），因此脚本**默认只用 `EXP USERS=INGP_AUTH`**，日志里不会再出现这条报错。`--exp-tables` 仅用于验证该语法是否已在新版本可用；一旦命中 `GS-0060x` 会立即放弃该候选、不空转重试。合并版始终重建为仅 9 张目标表，`per_table` 每份只含一张表。
4. **`SYS_USER` 有列名就叫 `"user"`**（SQL 关键字），投影全程强制双引号，勿手工改写成 `user`。
5. **`SYS_ACCOUNT.APP_PORTAL_ENABLE` 是 BOOLEAN、`SYS_USER` 有 4 个 `BINARY_BIGINT`**：不能直接 `||` 拼接（会报类型错），脚本已按类型分流，勿简化。
6. **不导备份表**（`SYS_ACCOUNT_BAK20261206_122239` 等同族表），只导 9 张正表。
7. **邮件只带一个附件**：`smtp_send_mail.sh` 仅支持单附件，因此 CSV 与 DDL 统一打进一个 zip。
8. **未加 cron**：本脚本按需手工执行；需要定时再单独配置（注意每轮都会发一封邮件）。
9. 收件人只在 `config.env` 的 `RECP_LIST` 定义，脚本内不留副本；改人只改配置文件。

---

## 9. 上线验证清单

```bash
# 1) 参数与流程（不连库）
./analysisAuth_grabData.sh -n -t A7_Auth_DryRun

# 2) 小样真跑（只 1 行，不发信）
./analysisAuth_grabData.sh -t A7_Auth_Probe --max-rows 1 -m

# 3) 检查产物
ls -l /home/bservice/email/A7_Auth_Probe/csv/ /home/bservice/email/A7_Auth_Probe/ddl/per_table/
head -2 /home/bservice/email/A7_Auth_Probe/csv/SYS_ACCOUNT.csv
cat /home/bservice/email/A7_Auth_Probe/_manifest.tsv

# 4) 全量正式跑
./analysisAuth_grabData.sh
```

# export_wsr.sh 使用说明

GaussDB T 的 WSR（Workload Statistics Report）报告导出脚本。
因为 SYS 用户被锁定只能本地登录，脚本会先 ssh 到目标数据库服务器，在目标机本机用
`zsql / as SYSDBA` 生成报告，再回传到执行服务器。

---

## 一、它做什么

```
执行服务器                                目标数据库服务器
/home/omm/scripts/export_wsr.sh
        │
        │ ① ssh omm@<DB_IP>
        ├──────────────────────────────────►
        │                            ② zsql / as SYSDBA
        │                                   （SYS 只能本地登录）
        │                            ③ 查 ADM_HIST_SNAPSHOT 定位快照号
        │                            ④ wsr <起> <止> "/path/x.html"
        │                            ⑤ 生成 html（约 5 MB）
        │ ⑥ scp 回传                        │
        ◄──────────────────────────────────┤
        │
   /home/omm/export_wsr/wsr_<标识>_<开始>_<结束>.html
```

不需要在目标机上装任何东西，也不需要开数据库端口——只要 ssh 通即可。

---

## 二、部署

```bash
# 1) 脚本放这里（建议位置）
/home/omm/scripts/export_wsr.sh
chmod +x /home/omm/scripts/export_wsr.sh

# 2) 执行服务器到每台目标库建免密互信（只需一次）
ssh-copy-id omm@10.11.139.120
ssh -o BatchMode=yes omm@10.11.139.120 'echo ok'   # 必须免密返回 ok
```

脚本用 `BatchMode=yes`，**不会弹密码**；互信没通会直接报错并给出修复命令。

---

## 三、四种用法

### 1. 按时间导出（最常用）

```bash
./export_wsr.sh <数据库标识> <数据库IP> <开始时间> <结束时间>
```

```bash
./export_wsr.sh smc 10.11.139.120 2026111000 2026111023
./export_wsr.sh csa 10.11.139.114 2026111000 2026111123
./export_wsr.sh com 10.11.139.113 2026110400 2026110500
```

- 时间格式固定 **`yyyyMMddhh`**，10 位，`hh` 取 `00`~`23`
- 开始时间必须早于结束时间
- 标识只允许字母、数字、下划线、连字符（会拼进文件名）

### 2. 按快照号导出（跳过时间换算）

```bash
./export_wsr.sh <标识> <IP> --snap <起快照号> <止快照号>
./export_wsr.sh smc 10.11.139.122 --snap 12035 12080
```

起快照号必须**小于**止快照号，否则 WSR 直接报 `GS-00601`。
适用于：已经知道快照号、或想精确控制区间端点。

### 3. 只看快照清单（不生成报告，最安全的自检）

```bash
./export_wsr.sh --list <数据库IP> [数量]
./export_wsr.sh --list 10.11.139.120 10      # 最近 10 个
./export_wsr.sh --list 10.11.139.120         # 默认 20 个
```

换新机器、怀疑时间范围内没快照时，先跑这个确认。

### 4. 帮助

```bash
./export_wsr.sh -h
```

---

## 四、参数一览

| 位置 | 参数 | 说明 |
|---|---|---|
| 1 | 数据库标识 | 如 `csa` / `smc` / `com`，用于报告命名 |
| 2 | 数据库 IP | 目标库服务器地址，ssh 到这台机器 |
| 3 | 开始时间 | `yyyyMMddhh` |
| 4 | 结束时间 | `yyyyMMddhh`，必须晚于开始时间 |

| 选项 | 作用 |
|---|---|
| `--snap MIN MAX` | 直接指定快照号区间 |
| `--clean-remote` | 导出成功后删除目标机上的报告（默认保留） |
| `--list <IP> [N]` | 只列快照清单，不生成报告 |
| `--no-sql` | 不导出 SQL 全文（**默认会导出**，见第六节） |
| `-h, --help` | 显示帮助 |

---

## 五、产出

| 位置 | 路径 |
|---|---|
| 目标机 | `/home/omm/export_wsr/wsr_<标识>_<开始>_<结束>.html` |
| 执行服务器 | `/home/omm/export_wsr/wsr_<标识>_<开始>_<结束>.html` |
| 执行服务器 | `…/wsr_….sql` —— **SQL 全文**（按报告里的 SQL_ID 回查，见第六节） |
| 执行服务器 | `…/wsr_….sqlid.txt` —— 报告里提取到的 SQL_ID 清单 |
| 执行服务器 | `…/wsr_….sqlid.missing.txt` —— 没取到全文的 SQL_ID（仅在有缺失时生成） |
| 日志 | `/home/omm/export_wsr/log/<报告名>_<hhmmss>.log`（自动保留 30 天） |

命名示例：`wsr_smc_2026111000_2026111023.html`、`wsr_smc_snap_12035_12080.html`

目录不存在会自动创建（`mkdir -p` + `chmod 700`）。

**关于 `.bak`**：生成前如果已有同名报告，会先改名成 `xxx.html.<时间戳>.bak` 再生成
（WSR 要求输出文件不存在，但不该因此丢掉上一次的报告）。

### 5.1 SQL 全文导出（默认开启）

**为什么需要**：WSR 报告里 SQL 文本只保留**前 30 个字符**，原始报告里长这样——
`SELECT * FROM ( SELECT TMP.*, ...`。做执行计划/索引分析时根本不够用。

所以脚本在回传报告后，会顺手做一件事：

1. 从报告 html 里提取全部 SQL_ID（锚点 `<a class="wsrc" href="#1492991088">`）；
2. 每 100 个一批，按 `SQL_ID IN (...)` 去 **`ADM_HIST_SQLTEXT`**（历史全文视图）取完整语句；
3. 该视图不可用时，自动退回 **`SYS.DV_SQLS`**（当前游标缓存）；
4. 生成同名 `.sql` 文件，SQL 之间用分隔线隔开，可直接阅读或粘回 zsql 跑。

产出示例：

```sql
-- ============================================================
-- SQL_ID: 1492991088
-- ============================================================
SELECT t.CUSTOMER_ID, t.TP_CODE, ...
  FROM INF_SUBSCRIBER t
 WHERE t.STATUS = 'A'
```

日志里会报命中率：

```
提取到 423 个 SQL_ID -> wsr_com_2026111500_2026111600.sqlid.txt
[OK] SQL 全文：410/423 条 -> wsr_com_2026111500_2026111600.sql
[WARN] 13 个 SQL_ID 未取到全文（匿名块/DDL/已出缓存），清单在 ...sqlid.missing.txt
```

**取不到全文是正常的**，常见原因：
- 匿名块（`DECLARE/BEGIN`）、DDL、`SET` 等不是 DML，历史视图里不存；
- SQL 太老，已被快照保留策略（`RETENTION`）清理；
- 退回 `DV_SQLS` 时，SQL 已不在当前游标缓存里。

**控制开关**：

```bash
./export_wsr.sh ... --no-sql          # 不导 SQL 全文（只要报告）
SQL_BATCH=200 ./export_wsr.sh ...     # 每批 200 个 ID（默认 100）
```

> 单个实例报告通常有 300~800 个 SQL_ID，全量导出会增加几十秒耗时，但换来的是完整的 SQL 文本。

---

## 六、可选：环境变量覆盖

一般不用改，需要时在前面加上即可：

```bash
SSH_USER=omm SSH_PORT=22 ./export_wsr.sh smc 10.11.139.120 2026111000 2026111023
```

| 变量           | 默认                     | 说明                |
| ------------ | ---------------------- | ----------------- |
| `SSH_USER`   | `omm`                  | ssh 登录用户          |
| `SSH_PORT`   | `22`                   | ssh 端口            |
| `REMOTE_DIR` | `/home/omm/export_wsr` | 目标机输出目录           |
| `LOCAL_DIR`  | `/home/omm/export_wsr` | 执行服务器保存目录         |
| `LOG_DIR`    | `$LOCAL_DIR/log`       | 日志目录              |
| `KEEP_DAYS`  | `30`                   | 日志保留天数            |
| `ZSQL_BIN`   | `zsql`                 | 目标机 zsql 命令名或绝对路径 |
| `WITH_SQL`   | `1`                    | 是否导出 SQL 全文（`0` = 不导，等价 `--no-sql`） |
| `SQL_BATCH`  | `100`                  | 每批 `IN` 查询的 SQL_ID 个数 |

例：把报告存到别处
```bash
LOCAL_DIR=/data/wsr ./export_wsr.sh smc 10.11.139.120 2026111000 2026111023
```

---

## 七、执行过程（脚本内部 8 步）

1. 校验参数（时间格式、标识字符集、IP、起止顺序）
2. 检查 ssh 连通（不通则提示 `ssh-copy-id`）
3. 探测目标机 `zsql` 绝对路径（登录 shell 里 `command -v zsql`）
4. 验证 `zsql / as SYSDBA` 能否登录（两种连接串写法自动适配）
5. 拉取 `ADM_HIST_SNAPSHOT` 全量，本地按时间定位起止快照号
6. 检查区间内是否重启过库、统计快照数
7. 执行 `wsr <起> <止> "<路径>"`，校验 `Generation Success`
8. 回传并校验（大小 → md5 → 内容含 `Workload Statistics`）

---

## 八、关于"覆盖时间"和预期不完全一致

日志里的覆盖时间会比参数略窄，比如：

```
开始 2026111000 -> 2026-11-10 00:00:00
[OK] 快照区间：SNAP 12035 ~ 12080
    起快照时间：2026-11-10 00:21:28
    止快照时间：2026-11-10 22:51:28
```

**这是正常的。** WSR 只能按快照号生成，脚本取的是"区间内第一个 ≥ 开始时间的快照"和
"最后一个 ≤ 结束时间的快照"。快照默认 30 分钟一个，所以起止点会有几十分钟偏移。

要精确控制端点，用 `--snap` 直接指定快照号。

---

## 九、报错对照表（都是实际踩过的）

| 报错 | 原因 | 处理 |
|---|---|---|
| `GS-00332 ... uds connection ... errno:111 Connection refused` | **目标机数据库实例没在服务**（没启动 / 已挂 / 是备机） | 不是脚本问题。到目标机查 `ps -ef \| grep zengine`、`ls -l .../uds_emerg.server`、`zctl status`，实例起来后重跑 |
| `ssh 互信不通` | 没建免密 | `ssh-copy-id omm@<IP>`，再 `ssh -o BatchMode=yes <IP> 'echo ok'` |
| `目标机找不到 zsql` | PATH 里没有 | `ZSQL_BIN=/opt/gaussdb/app/zengine/bin/zsql ./export_wsr.sh ...` |
| `GS-00843 ... SYS.DUAL does not exist` | 旧版脚本用 DUAL 探活，本实例无此表 | 当前版本已改用 `COUNT(*) FROM ADM_HIST_SNAPSHOT`，升级脚本即可 |
| `syntax error near unexpected token '<'` | 用 `sh` 跑，POSIX 模式禁用了进程替换 | 当前版本已去除，且会自动切到 `bash` 重入；升级脚本即可 |
| `scp: ... No such file or directory`（生成成功却回传失败） | 脚本就跑在库服务器上且本机/目标机目录相同，把自己刚生成的报告备份走了 | 当前版本已按"同一份文件"识别并跳过回传；升级脚本即可 |
| `GS-00601 ... start_snap_id is greater than end_snap_id` | 起快照号 ≥ 止快照号 | 调大结束时间或换区间 |
| `WSR Report Build failed` | 区间内重启过库 / 执行过 `ALTER SYSTEM RESET STATISTIC` / 客户端字符集不一致 | 缩小范围避开重启点，用 `--snap` 精确定位 |
| `没能从 ADM_HIST_SNAPSHOT 取到任何快照记录` | 时间范围在未来或快照已清理 | 先 `--list <IP> 30` 看实际有哪些快照 |
| 区间内快照数不足 2 个 | 范围太窄 | 放宽时间范围 |

**通用排查顺序**：`--list` 能不能列出来 → 能不能 `ssh` 上去手工跑一次 `wsr` → 再看脚本日志
（`/home/omm/export_wsr/log/`）。

---

## 十、WSR 本身的硬约束

这些是数据库侧的限制，脚本只能提前提示，不能绕过：

- 起快照号必须**小于**止快照号
- 两个快照之间**不能重启过数据库**
- 两个快照之间**不能执行过** `ALTER SYSTEM RESET STATISTIC`
- 输出文件必须**不存在**（脚本会自动改名备份）
- 默认只有 SYS 可用；普通用户需 `statistics` 或 `dba` 角色
- `zsql` 客户端字符集需与服务端一致，否则可能生成失败

---

## 十一、附：每天自动导出前一天的报告（可选）

```bash
# crontab -e
# 每天 01:10 导出前一天 00~23 点的报告
10 1 * * * /home/omm/scripts/export_wsr.sh csa 10.11.139.114 $(date -d yesterday +\%Y\%m\%d)00 $(date -d yesterday +\%Y\%m\%d)23 >> /home/omm/export_wsr/log/cron.log 2>&1
```

注意 crontab 里 `%` 要写成 `\%`，且 cron 的 PATH 很精简，
必要时在脚本前加 `PATH=/usr/local/bin:/usr/bin:/bin`。

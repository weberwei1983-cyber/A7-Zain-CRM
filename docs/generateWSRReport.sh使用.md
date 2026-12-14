# generateWSRReport.sh 使用说明

A7 ZAIN CRM 的 **WSR + DDL 日报编排脚本**：在 5 个 GaussDB 节点上批量导出前一天（00:00~24:00）的
WSR 报告与各实例的建表 DDL → 打包成 zip → 生成 HTML 正文 → 通过内网 SMTP 群发。
默认全量 5 个节点；需要时用 `-schema` 只导其中任意一个或几个（见 5.1）。

它本身不做导出，只做**编排 + 汇总 + 投递**；单库导出分别由 `export_wsr.sh`、`export_ddl.sh` 完成。

- 执行机：`10.11.139.85`（hostname `pr-k8s01`），用户 **`bservice`**
- 位置：`/home/bservice/scripts/generateWSRReport.sh`

---

## 一、整体链路

```
                   10.11.139.85 (bservice)
                   ┌──────────────────────────────────────────────┐
                   │ generateWSRReport.sh                         │
                   │  ① 算日期/建目录/加锁                         │
                   │  ② for 5 个库 ──► export_wsr.sh  ──► wsr/     │
                   │  ③ for 5 个库 ──► export_ddl.sh  ──► ddl/<库>/ │
                   │  ④ 汇总 status.tsv（WSR 段 + DDL 段）          │
                   │  ⑤ 生成 HTML 正文                              │
                   │  ⑥ 打包 zip（wsr/ + ddl/ + 巡检产物，不含 log/）│
                   │  ⑦ smtp_send_mail.sh ──► 10.11.200.212:25     │
                   └───────────────────────────────────────┼───────┘
                                                          │ ssh omm@
              ┌────────────────┬───────────────┬─────────┴─────┬───────────────┐
              ▼                ▼               ▼               ▼               ▼
        10.11.139.114    10.11.139.111   10.11.139.123   10.11.139.118   10.11.139.120
             csa              com             his             plt             smc
         （各库本机 zsql / as SYSDBA 生成 wsr 与 DDL，再 scp 回 .85）
```

> 上图是默认全量（5 个库）。`-schema` 只把 ②③ 两段收窄到选中实例，剩下的建目录、汇总、正文、打包、发信步骤不变。

导出的 5 个库（脚本内 `DB_LIST`，每行三个字段 `<WSR标识> <IP> <DDL别名>`；可用 `-schema` 收窄到其中任意一个或几个，见 5.1）：

| WSR 标识 | 实例 IP | DDL 别名 | 说明 |
|---|---|---|---|
| `csa` | 10.11.139.114 | `csa` | CSApp 主库 |
| `com` | 10.11.139.111 | `com` | 公共库 |
| `his` | 10.11.139.123 | `auto` | 历史库；`export_ddl.sh` 未登记，走 schema 自动发现 |
| `plt` | 10.11.139.118 | `platform` | 平台库；**DDL 别名是 `platform`，不是 `plt`** |
| `smc` | 10.11.139.120 | `smc` | SMC 库 |

> WSR 标识和 DDL 别名是两套命名：WSR 只用于文件名，DDL 别名决定 `export_ddl.sh` 导哪些 schema。
> 对不上就会走「自动发现」，虽然也能出结果，但 schema 范围不可控、耗时更长。

---

## 二、前置条件（缺一不可）

| 条件                            | 怎么确认                                                                                                                                   |
| ----------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| 以 `bservice` 身份运行             | `whoami` 必须是 `bservice`；root 跑会用到 `/root/.ssh` 的密钥，等于没建互信                                                                              |
| bservice → 5 台 `omm` 的 ssh 免密 | `ssh -o BatchMode=yes omm@10.11.139.114 'echo ok'` 必须静默返回 ok                                                                           |
| 目标机有 `zsql`、SYS 能本地登录         | `./export_wsr.sh --list 10.11.139.114 3` 能列出快照                                                                                         |
| 四个脚本都在 `BIN_PATH`             | `export_wsr.sh`、`export_ddl.sh`、`smtp_send_mail.sh` 必须在 `/home/bservice/scripts`；`generateWSRReport.sh` 可放别处 |
| .85 能访问 `10.11.200.212:25`    | `telnet 10.11.200.212 25` 有 220 欢迎语                                                                                                    |
| 服务器时区与库机一致                    | `date` 与 `ssh omm@10.11.139.114 date` 相差不超过几分钟                                                                                         |

免密建立见 `trust_bservice_to_nodes.sh`（同目录）。

### 换执行机时必须重验的三件事

这套链路**有三处按源 IP 授权**，换机器（哪怕只是换个网段内的另一台）就会静默失效：

| 授权点 | 现象 | 验证命令 |
|---|---|---|
| SSH 免密 | 5 个库全 `Permission denied (publickey)` | `ssh -o BatchMode=yes omm@10.11.139.114 'echo ok'` |
| **邮件中继白名单** | 连上但收不到 220 欢迎语，`rc=3` | `timeout 8 bash -c 'exec 3<>/dev/tcp/10.11.200.212/25; head -1 <&3'` |
| cron 用户白名单 | `You (xxx) are not allowed to use this program (crontab)` | `crontab -l` |

> 真实案例（2026-11-13）：脚本从 `10.11.139.85` 搬到 `10.11.139.82` 后，5 个库导出全部成功，
> 唯独发信失败——`.82` 不在 SMTP 服务器的准入名单里，TCP 握手能过、但服务端不发 banner 直接断开。
> 换回 `.85` 立即恢复。**结论：迁移执行机前，先拿这三条命令各验一次。**

---

## 三、部署

```bash
# 本地脚本一起上传（export_ddl.sh 是新增依赖，漏传会导致前置检查直接退出）
scp generateWSRReport.sh export_wsr.sh export_ddl.sh smtp_send_mail.sh trust_bservice_to_nodes.sh \
    bservice@10.11.139.85:/home/bservice/scripts/

ssh bservice@10.11.139.85
cd /home/bservice/scripts
chmod 755 *.sh
bash -n generateWSRReport.sh && echo "语法 OK"

# 部署后先确认 DDL 脚本自身能跑通（最省事的自检）
./export_ddl.sh com 10.11.139.111 -o /tmp/ddltest && ls /tmp/ddltest && rm -rf /tmp/ddltest
```

> 用 `chmod 755` 而不是 `chmod +x`：确保组和其他用户的读权限也在，避免以后换账号跑时读不到。

---

## 四、第一次运行：三段式

```bash
cd /home/bservice/scripts

# ① 干跑：只打印将要执行什么，不导出、不打包、不发信
./generateWSRReport.sh -n

# ② 真导出 + 打包，但不发信（确认 5 份报告都在）
./generateWSRReport.sh -m

# ③ 完整链路（导出 + 打包 + 群发）
./generateWSRReport.sh
```

每一段都看一遍 `导出结果 : 成功 5 / 失败 0` 这一行再进下一步。

---

## 五、参数

| 参数 | 作用 | 备注 |
|---|---|---|
| 无参数 | 导出「昨天」00:00~24:00 并**全部实例**发信 | 日常用法，cron 就用它 |
| `-schema a,b` | **只导指定实例**（逗号分隔，可一个或多个） | 不传 = 全部 5 个；名字拼错直接报错退出，详见 5.1 |
| `-d yyyyMMdd` | 指定数据日期 | 补跑历史用，如 `-d 20261110` |
| `-n` / `--dry-run` | 试运行 | 会建目录、生成正文，**不导出/不打包/不发信** |
| `-m` / `--no-mail` | 只导出 + 打包 | 不发信 |
| `-p N` / `--prune-old N` | 自定义保留天数 | 默认 3 天（`config.env` 的 `KEEP_DAYS`） |
| `--no-prune` | 不清理历史目录 | 补跑历史时用，避免删掉还想留的目录 |
| `--keep-old` | 不清空同名任务目录 | 想在旧目录里对比/保留文件时才用；旧 `.bak` 会被打进附件 |
| `--no-ddl` | 只导 WSR，不导 DDL | 想缩短耗时或 DDL 脚本没部署时用 |
| `--no-status` | 不做数据库巡检 | 巡检脚本没部署、或只想快速补发 WSR 时用 |
| `--no-tablespace` | 不做表空间巡检 | 表空间脚本没部署时用 |
| `--deep` | 巡检追加重查询（段排行/统计信息/Flowable） | **只手工用**，日报 cron 不要带 |
| `-h` / `--help` | 帮助 | 直接打印脚本头注释 |

### 5.1 `-schema`：只导部分实例

日常 cron 不加参数，导全部 5 个实例。只想看某几个库（例如只跟 com、smc）时用 `-schema`：

```bash
./generateWSRReport.sh -schema com               # 只导 1 个
./generateWSRReport.sh -schema csa,com           # 导 2 个
./generateWSRReport.sh -schema 'csa; com ,his'   # 分隔符混用也行
./generateWSRReport.sh -schema all               # 显式全量，等同不传
./generateWSRReport.sh -schema com -n            # 先干跑确认筛对了再真跑
```

解析规则（刻意做宽松，少一类"格式不对就退出"的手滑）：

| 项 | 行为 |
|---|---|
| 可用取值 | `csa` / `com` / `his` / `plt` / `smc`（即 `DB_LIST` 第 1 列）；`all` 或 `*` = 全部 |
| 分隔符 | 逗号 `,`、分号 `;`、空格都认 |
| 大小写 | 不敏感（`CSA` 等同 `csa`），前后空白自动忽略 |
| 重复项 | 自动去重 |
| 拼错（如 `csa1`） | **直接报错退出，退出码 2**，列出现有可选实例名；不静默跳过 |
| 输出顺序 | 永远按 `DB_LIST` 声明顺序 `csa→com→his→plt→smc`，不跟随输入顺序，多次运行可逐行对比 |

**生效范围是全链路，不只是 WSR**——因为后面每一段都是遍历 `DB_LIST`（或由它派生的
`ALIAS_ARR`），筛选一次，五段自动跟着收窄：

| 环节 | 是否收窄 |
|---|---|
| `wsr/` 下的 WSR 报告 | ✅ 只导选中实例 |
| `ddl/` 下的 DDL 子目录 | ✅ 只导选中实例 |
| `db_status/` 实例巡检 | ✅ 传给巡检脚本的 `GS_DB_TARGETS` 只含选中实例 |
| `db_tablespace_status/` 表空间巡检 | ✅ 同上 |
| `status.tsv` 的 `[WSR]`/`[DDL]`/`[STATUS]`/`[TABLESPACE]` 段 | ✅ 行数 = 选中数 |
| 邮件表格行 / `共 N 个` / 附件说明「N 份 WSR 报告」 | ✅ 按实际数量生成 |

**刻意没有改变的行为**（知道这几点就不会踩）：

| 项 | 说明 |
|---|---|
| 邮件标题 | 仍是 `A7 ZAIN CRM WSR <DDATE>`，不带"子集"标记。收件人靠正文「导出范围：N 个实例」和表格行数分辨；需要显式标注时临时覆盖 `EMAIL_TITLE="..."` |
| 任务目录 / 附件名 | 仍是 `A7_Zain_CRM_WSR_Report_<日期>00`，**不含实例名**。所以同一天用不同 `-schema` 重跑会命中同名目录并被**清空重建**；子集结果要留档，先 `cp -r` 备份或加 `--keep-old` |
| DDL 别名 | 仍取 `DB_LIST` 第 3 列（`plt`→`platform`、`his`→`auto`）。`-schema` 只按第 1 列筛选，**不改别名、不走自动发现** |
| 历史目录清理 | 仍按 `KEEP_DAYS` 清理所有任务目录，与 `-schema` 无关 |

---

## 六、环境变量（全部可覆盖默认值）

### 目录与任务

| 变量             | 默认值                                 | 说明                                                                 |
| -------------- | ----------------------------------- | ------------------------------------------------------------------ |
| `BIN_PATH`     | `/home/bservice/scripts`            | **辅助脚本目录**：`export_wsr.sh`、`export_ddl.sh`、`smtp_send_mail.sh` 在这里 |
| `SCRIPT_PATH`  | `/home/bservice/email`              | **任务目录的父目录**，与 `BIN_PATH` 解耦                                       |
| `EMAIL_BASE`   | `/home/bservice/email`              | 报告根目录                                                              |
| `DDATE`        | `date -d yesterday +%Y%m%d`         | 数据日期，被 `-d` 覆盖                                                     |
| `TASKNAME`     | `A7_Zain_CRM_WSR_Report_${DDATE}00` | 任务名，如 `A7_Zain_CRM_WSR_Report_2026111100`                          |
| `LOCAL_DIR`    | `${EMAIL_BASE}/${TASKNAME}`         | 报告与附件的落地目录                                                         |
| `WSR_DIR`      | `${LOCAL_DIR}/wsr`                  | WSR 报告（html）落地目录，传给 `export_wsr.sh` 的 `LOCAL_DIR`                  |
| `DDL_DIR`      | `${LOCAL_DIR}/ddl`                  | DDL 落地目录，每个实例一个子目录 `${DDL_DIR}/<库>`                                |
| `LOG_DIR`      | `${LOCAL_DIR}/log`                  | 日志目录                                                               |
| `WSR_LOG_FILE` | `${LOG_DIR}/${TASKNAME}.log`        | 主编排日志                                                              |
| `TASKDIR`      | `${SCRIPT_PATH}/${TASKNAME}`        | 任务目录，存 `status.tsv`                                                |

> **`SCRIPT_PATH` 与 `EMAIL_BASE` 相同时（默认配置），`TASKDIR` 与 `LOCAL_DIR` 就是同一个目录**，
> `status.tsv` 直接落在报告目录里，会被一起打进附件。启动横幅此时只打印一行「输出目录（任务目录与输出目录同一个）」。
>
> 辅助脚本的位置由 `BIN_PATH` 决定，查找顺序是 `BIN_PATH` → `SCRIPT_PATH` → 脚本自身所在目录，
> 所以把 `SCRIPT_PATH` 指到别处不会导致找不到 `export_wsr.sh`。

### ⚠️ 改名要点

`TASKNAME` 前缀和 `PRUNE_PATTERN` 是**强耦合**的。改前缀时必须同步改脚本里的：

```bash
PRUNE_PATTERN='A7_Zain_CRM_WSR_Report_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
```

否则「同名目录清空重建」的路径白名单会全部失配（`is_task_dir()` 返回假），
表现为**清空逻辑静默失效、`.bak` 又开始堆积，且 `KEEP_DAYS` 清理不再删除任何目录**。
脚本另保留 `LEGACY_PATTERN='generateWSRReport[0-9]{10}'`，改名前的旧目录仍会被 `KEEP_DAYS` 策略清掉。

### 快照区间

| 变量 | 值 | 说明 |
|---|---|---|
| `SNAP_STARTTIME` | `${DDATE}00` | 当天 00:00 |
| `DDATE_NEXT` | `${DDATE} + 1 day` | 次日 |
| `SNAP_ENDTIME` | `${DDATE_NEXT}00` | **次日 00:00**，等价于覆盖到当天 24:00 |

> **为什么不是 `${DDATE}24`**：`export_wsr.sh` 的时间校验只允许 `hh` 取 `00~23`，
> 写 `24` 会被判非法直接退出。所以右边界用"次日 00:00"表达 24:00。

### 邮件

| 变量 | 默认值 |
|---|---|
| `EMAIL_SERVER_IP` | `10.11.200.212` |
| `EMAIL_SERVER_PORT` | `25` |
| `EMAIL_FROM` | `MTN@mtn.com.sy` |
| `RECP_TO` | 见下（11 人，可用环境变量整体覆盖） |
| `EMAIL_TITLE` | `A7 ZAIN CRM WSR ${DDATE}` |
| `EMAIL_CONTENT` | `${LOCAL_DIR}/email_body_${DDATE}.html` |
| `EMAIL_ATTACHMENT` | `${LOCAL_DIR}/${TASKNAME}.zip` |
| `EMAIL_LOGPATH` | `${LOG_DIR}` |
| `CONFIG_ENV` | 共享配置文件路径，默认 `${BIN_PATH}/config.env` |

### 收件人：统一在 config.env 维护

收件人清单已从脚本内抽出，与 `generateServerCheck.sh`（磁盘巡检日报）**共用同一份配置**：

```
/home/bservice/scripts/config.env
```

改收件人只需编辑该文件的 `RECP_LIST`（一行一个，不要加逗号/引号/分号），**不必改脚本**，下次执行自动生效：

```bash
vi /home/bservice/scripts/config.env     # 编辑 RECP_LIST=( ... )
```

脚本启动时会打印配置来源，便于确认读到的是哪一份：

```
 配置文件   : /home/bservice/scripts/config.env（已加载）
 收件人     : 1 个（weberwei1983@163.com）
```

查找顺序与优先级：

| 顺序 | 来源 | 说明 |
|---|---|---|
| 1 | 显式 `CONFIG_ENV=/path/config.env` | 指定其他配置文件 |
| 2 | `${BIN_PATH}/config.env` | 默认，`BIN_PATH` 默认 `/home/bservice/scripts` |
| 3 | 脚本自身目录 `config.env` | 前两者都没有时回落 |
| 4 | 显式 `RECP_TO="a@x.com;b@y.com"` | 一次性临时覆盖，优先级最高 |

> **脚本内已不再保留收件人副本**：`RECP_LIST` 只在 `config.env` 里定义。
> 配置文件缺失或列表为空时，脚本会直接报错退出（退出码 2），不会悄悄改用别的地址：

```
错误：未从 /home/bservice/scripts/config.env 读取到 RECP_LIST（收件人清单只在 config.env 中定义）。
```

当前收件人（1 个）：

```
weberwei1983@163.com
```

> 163 走的是 MTN 邮件服务器的**公网出口**，投递链路与内网不同：
> 收不到时优先怀疑「被对方判垃圾邮件」或「出不了公网」，而不是脚本。
> 判定方法见 `smtp_send_mail使用.md` 第八节（限制）与第九节（报错对照）。

临时换收件人不必改任何文件：

```bash
RECP_TO="a@inspur.com;b@inspur.com" ./generateWSRReport.sh -m
```

---

## 七、目录与产出

以 `DDATE=20261111` 为例：

```
/home/bservice/email/                                        # EMAIL_BASE 同时也是 SCRIPT_PATH
├── cron.log                                                 # crontab 里重定向的输出
├── A7_Zain_CRM_WSR_Report_2026111100/                       # TASKDIR == LOCAL_DIR（保留 KEEP_DAYS=3 天）
│   ├── wsr/                                                 # ← WSR 报告（export_wsr.sh 产出）
│   │   ├── wsr_csa_2026111100_2026111200.html               # 默认 5 份（-schema 时只出现选中实例），每份 4~6 MB
│   │   ├── wsr_com_2026111100_2026111200.html
│   │   ├── wsr_his_2026111100_2026111200.html
│   │   ├── wsr_plt_2026111100_2026111200.html
│   │   └── wsr_smc_2026111100_2026111200.html
│   ├── ddl/                                                 # ← DDL（export_ddl.sh 产出，每实例一子目录）
│   │   ├── csa/
│   │   │   ├── ECAF                                       # 每个 schema 一个文件（可读 DDL 文本）
│   │   │   ├── ECAF_AUTH
│   │   │   ├── IBS_CSA
│   │   │   ├── MTN_CSA
│   │   │   ├── _objcount.txt                              # 对象数量基线（对账用）
│   │   │   ├── _summary.txt                               # 汇总摘要
│   │   │   └── _run.log                                   # export_ddl.sh 执行日志
│   │   ├── com/   his/   plt/   smc/                       # 同上，每库一套
│   ├── db_status/                                           # ← 巡检（check_GaussDB_status.sh 产出，与 wsr/、ddl/ 同级）
│   │   ├── db_status_csa.tsv                                # 单库明细（机读长表）
│   │   ├── db_status_all.tsv                                # 5 库合并明细
│   │   ├── db_status_20261111.html                          # 完整巡检报告（含正常项）
│   │   ├── db_status_email.html                             # 邮件正文用的巡检摘要片段
│   │   ├── summary.txt                                      # 巡检计数（CRIT/WARN/UNKNOWN/ROWS）
│   │   └── raw/                                             # 采集失败项的原始输出（排障用）
│   ├── db_tablespace_status/                                # ← 表空间巡检（check_GaussDB_tablespace.sh 产出，同级）
│   │   ├── db_tablespace_status_csa.tsv                     # 单库表空间明细（总/已用/剩余/使用率）
│   │   ├── db_tablespace_status_all.tsv                     # 5 库合并明细
│   │   ├── db_tablespace_status_20261111.html               # 表空间报告（含单位判定依据）
│   │   └── db_tablespace_status_email.html                  # 邮件用的表空间片段
│   ├── email_body_20261111.html                             # 邮件正文（动态生成，约 7 KB）
│   ├── A7_Zain_CRM_WSR_Report_2026111100.zip                # 附件（wsr/ + ddl/ + 两个巡检目录，**不含 log/**）
│   ├── status.tsv                                           # 本次运行的结构化结果（WSR + DDL + STATUS 三段）
│   └── log/
│       ├── A7_Zain_CRM_WSR_Report_2026111100.log            # 主编排日志（含 WSR/DDL 分块标记）
│       ├── smtp_send_mail_20261112.log                      # 发信日志（按天）
│       └── wsr_csa_2026111100_2026111200_210327.log         # export_wsr.sh 单库日志
│           wsr_com_... .log  ...
└── .prevlog/                                                # 隐藏目录，任务目录清空前的日志归档
    └── A7_Zain_CRM_WSR_Report_2026111100.20261113110942.log

/home/bservice/scripts/                                      # BIN_PATH：脚本本身放在这里
├── export_wsr.sh
├── export_ddl.sh
├── smtp_send_mail.sh
└── generateWSRReport.sh
```

> `export_ddl.sh` 的 `_summary.txt` / `_objcount.txt` / `_run.log` 是**元数据**，
> 脚本统计「schema 数」时会自动排除它们，不会把 3 个下划线文件算成 3 个 schema。

`status.tsv` 长这样，出问题时先看它（分 WSR、DDL 两段）：

```
TASKNAME  A7_Zain_CRM_WSR_Report_2026111100
DDATE     20261111
RANGE     2026111100_2026111200
HOST      pr-k8s01   bservice

[WSR]
ALIAS  IP              RC  SIZE      SNAP            COVER                                     FILE
csa    10.11.139.114   0   5242880   12154 ~ 12199   2026-11-11 00:21:28 ~ 2026-11-11 22:51:28  wsr_csa_...
his    10.11.139.123   1   0         -               -                                         wsr_his_...

[DDL]
ALIAS  IP              DDL_ALIAS  RC  SCHEMAS  SIZE    DIR
csa    10.11.139.114   csa        0   4        786432  /home/bservice/email/A7_..._2026111100/ddl/csa
his    10.11.139.123   auto       0   6        1048576 /home/bservice/email/A7_..._2026111100/ddl/his
plt    10.11.139.118   platform   8   4        655360  /home/bservice/email/A7_..._2026111100/ddl/plt
```

---

## 八、执行流程（13 步）

| # | 步骤 | 失败会怎样 |
|---|---|---|
| 1 | 参数解析（`-d` 校验日期真实性；`-schema` 校验实例名并收窄 `DB_LIST`） | 日期非法 / 实例名不存在 → 退出码 2 |
| 2 | `flock` 单实例锁 | 已有实例在跑 → 立即退出，不抢日志 |
| 3 | 归档上一轮日志 + 清空同名任务目录 | 归档失败不阻塞；路径不匹配则跳过清空 |
| 4 | 建 `LOCAL_DIR` / `wsr` / `ddl` / `log` / `TASKDIR` | 不可写 → 退出 2 |
| 5 | 前置检查（三个辅助脚本、zip 是否可用） | 缺 `export_wsr.sh` / `export_ddl.sh` → 退出 2；无 zip 自动降级 tar.gz |
| 6 | 循环所选实例（默认 5 个，`-schema` 可收窄）调用 `export_wsr.sh`（输出 `wsr/`） | **单库失败不中断**，继续下一个 |
| 7 | 从日志里抠每库的快照区间与覆盖时间 | 抠不到显示 `-`，不影响 |
| 8 | 循环所选实例调用 `export_ddl.sh`（输出 `ddl/<库>/`） | **单库失败不中断**；已产出的 schema 保留 |
| 9 | 统计 DDL 产物（schema 数 / 体积） | 统计不到记 0，不影响 |
| 10 | 写 `status.tsv`（WSR 段 + DDL 段） | 失败只告警 |
| 11 | 生成 HTML 正文 | 失败 → 退出 2 |
| 12 | 打包（zip 优先，回退 tar.gz） | 失败 → 退出 2 |
| 13 | 调 `smtp_send_mail.sh` 发信 | 失败 → 退出 3 |

**WSR 与 DDL 完全解耦**：WSR 全失败也照样跑 DDL，DDL 全失败也不影响已导出的 WSR 报告和邮件投递。

最后按保留策略清理历史目录。

---

## 九、容错设计（为什么它比你手敲 5 条命令可靠）

1. **单库失败不拖垮全局**：`his` 库 ssh 不通，其余 4 份照常导出、照常发信，
   邮件正文里 `his` 那行标红显示"失败"，顶部横幅写明失败列表。
2. **失败原因直接打屏**：失败时会从该库日志里挑出 `[FAIL]/ERROR` 行打印，
   不用去翻几十 KB 的日志文件。
3. **日志按库分块**：主编排日志里有

   ```
   ===== BEGIN csa 10.11.139.114 2026-11-12 21:03:24 =====
   ...该库完整输出...
   ===== END csa rc=0 cost=4s =====
   ```

   事后可以精准切出某一个库的过程。
4. **0 份成功时不发空附件**：改为发一封纯文字失败通知，避免收件人打开一个空 zip。
5. **打包失败不中止**：`zip`/`tar` 出错时降级为「只发正文」，并在正文末尾插入红色提示
   「本次附件打包失败，原始报告已保留在服务器 `<报告目录>`，请登录执行机自取」——
   报告目录本身是完整的，没必要因为压缩失败就整轮失败；退出码也不会变成 3。
6. **重跑不留垃圾**：同名任务重跑时先清空任务目录再重建，上一轮的 `.bak` 报告不会混进附件；
   上一轮日志被归档到 `${EMAIL_BASE}/.prevlog/`，排障线索不丢。
7. **单实例锁**：`/tmp/generateWSRReport.lock`，cron 与手工同时触发时后到的直接退出。
8. **汇总文案如实呈现**：DRY-RUN 显示「DRY-RUN，未打包 / 未发送」，发信失败显示
   「发送失败，rc=N」——不会出现「跑的是 dry-run 却写着已发送」这种误导。

---

## 十、保留与清理策略

### 10.1 同名任务重跑：目录先清空再重建

**默认行为**：如果 `LOCAL_DIR` 已存在，先把里面的内容整个清空，再重新建目录。

为什么必须清空——`export_wsr.sh` 遇到同名报告文件时会改名成 `xxx.html.<时间戳>.bak`
（WSR 硬约束要求输出文件不存在），这些 `.bak` 会跟着 `zip -r .` 一起打进附件：

```
A7_Zain_CRM_WSR_Report_2026111200/
├── wsr_csa_2026111200_2026111300.html
├── wsr_csa_2026111200_2026111300.html.20261113100000.bak    ← 上一轮残留
├── wsr_com_2026111200_2026111300.html.20261113100000.bak    ← 上一轮残留
└── ...
```

留着它们不只是"看着脏"，还会让附件从 1.8 MB 涨到 3 MB 以上，收件人解压后看到一堆重复报告。

清空时的保护：

| 保护 | 说明 |
|---|---|
| 路径白名单 | 只清 `${EMAIL_BASE}/` 下、且名字严格匹配 `A7_Zain_CRM_WSR_Report_[0-9]{10}` 的目录；不匹配就跳过 |
| `-n` 不清 | 干跑绝不动数据 |
| 锁 | 受 `flock` 保护，不会和另一实例互相踩 |

日志不会因此丢失：清空前会把上一轮的 `${TASKNAME}.log` 复制到 `${EMAIL_BASE}/.prevlog/`
（**任务目录之外**，SFTP 里以点号开头默认不显示），该目录同样按 `KEEP_DAYS` 清理。

| 需求 | 命令 |
|---|---|
| 默认（清空重建） | `./generateWSRReport.sh` |
| 保留旧文件不动 | `./generateWSRReport.sh --keep-old` |

### 10.2 历史任务目录：保留 3 天（`config.env` 的 `KEEP_DAYS`）

每次运行结束自动清理 `${EMAIL_BASE}` 下超过 `KEEP_DAYS`（默认 3）天的任务目录，三重保护：

1. **严格命名匹配**：只认 `A7_Zain_CRM_WSR_Report_` + 10 位数字；
   兼容旧前缀 `generateWSRReport` + 10 位数字（改名前的目录同样会被清掉），
   手工建的 `A7_Zain_CRM_WSR_Report_backup` 这类目录不会被误删；
2. **绝不删当前任务目录**：删除前用 `readlink -f` 再比一次；
3. **干跑只列不删**：`-n` 时打印 `[DRY-RUN] 将删除：<路径>（1.8M）`。

| 需求 | 命令 |
|---|---|
| 默认（3 天） | `./generateWSRReport.sh` |
| 改 30 天 | `./generateWSRReport.sh -p 30` |
| 完全不清理 | `./generateWSRReport.sh --no-prune` |
| 先看会删哪些 | `./generateWSRReport.sh -n` |

---

## 十一、退出码

| 码 | 含义 | 后续动作 |
|---|---|---|
| `0` | 全部成功 | — |
| `1` | **WSR 或 DDL 有失败项**（但邮件已发） | 查 `status.tsv` 的 `[WSR]` / `[DDL]` 段和对应日志块 |
| `2` | 前置检查失败 / 0 份 WSR 报告 | 查互信、`zsql`、时间区间、`export_ddl.sh` 是否在位 |
| `3` | 邮件发送失败 | 查 SMTP 段日志、`EMAIL_SERVER_IP` 连通性 |

cron 里想让失败发告警，可以接一层：

```bash
5 5 * * * /home/bservice/scripts/generateWSRReport.sh >> /home/bservice/email/cron.log 2>&1 || \
          echo "generateWSRReport 异常，rc=$?" | mail -s "WSR 失败" oncall@inspur.com
```

---

## 十二、crontab 配置

**必须配在 `bservice` 的 crontab 里**（密钥在它的 `~/.ssh` 下，root 的 crontab 跑等于没互信）。

```bash
su - bservice
crontab -e
```

```cron
# 每天 05:05 导出前一天 00:00~24:00 的 WSR 并群发
5 5 * * * /home/bservice/scripts/generateWSRReport.sh >> /home/bservice/email/cron.log 2>&1
```

一次性写入（可重复执行，不会重复加行）：

```bash
( crontab -l 2>/dev/null | grep -v 'generateWSRReport.sh'; \
  echo '5 5 * * * /home/bservice/scripts/generateWSRReport.sh >> /home/bservice/email/cron.log 2>&1' ) | crontab -
```

验证：

```bash
crontab -l
grep CRON /var/log/messages | grep generateWSRReport    # SUSE 的 cron 日志在 messages
tail -50 /home/bservice/email/cron.log
```

要点：

- 用**绝对路径**、直接执行（靠 shebang 走 bash），不要写 `sh /path/x.sh`；
- 用 `>>` 追加，不要 `>` 覆盖；
- **不要在 crontab 里写 `$(date …)`**，日期由脚本内部算；真要写，`%` 必须转义成 `\%`；
- 脚本内部已补全 `PATH`（`/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`），cron 的精简环境不影响；
- cron **不会补跑**：机器关机跳过的那天，手动 `./generateWSRReport.sh -d yyyymmdd` 补。

### 被 cron 访问控制挡住时

如果执行 `crontab -l` 报：

```
You (bservice) are not allowed to use this program (crontab)
```

这不是脚本问题，是 SUSE 的 cron 白名单机制：`/etc/cron.allow` 一旦存在，**只有名单内的用户**能用
`crontab`；名单外的一律拒绝（`/etc/cron.deny` 里点了名也一样拒绝）。

```bash
# 判断是哪种（不需要 root）
ls -l /etc/cron.allow /etc/cron.deny 2>/dev/null
cat /etc/cron.allow 2>/dev/null
grep -n bservice /etc/cron.deny 2>/dev/null
```

三种解法，按推荐顺序：

**A. 让 root 把 bservice 加进白名单（最小改动，推荐）**

```bash
# root 执行
echo "bservice" >> /etc/cron.allow
chmod 600 /etc/cron.allow
grep -n bservice /etc/cron.deny && sed -i '/^bservice$/d' /etc/cron.deny   # 若 deny 里也点了名
```

改完立刻生效，不用重启 crond。验证：`su - bservice -c 'crontab -l'`。

**B. 挂在 root 的 crontab 里，用 `su -` 降权执行**

```cron
# root crontab；重定向放在 su 的引号内，日志文件才不会变成 root 所有
5 5 * * * su - bservice -c '/home/bservice/scripts/generateWSRReport.sh >> /home/bservice/email/cron.log 2>&1'
```

要点：必须 `su -`（带减号）才会加载 bservice 的 `HOME` 与 `PATH`，否则 `~/.ssh` 指向 root 家目录，
ssh 免密直接失效。重定向必须写在引号里，否则 `cron.log` 属主是 root，bservice 后续追加会失败。

**C. 用 systemd timer 替代 cron（cron 被整体禁用时的正解）**

```ini
# /etc/systemd/system/wsr-report.service
[Unit]
Description=A7 ZAIN CRM WSR daily report
After=network-online.target

[Service]
Type=oneshot
User=bservice
WorkingDirectory=/home/bservice/scripts
ExecStart=/home/bservice/scripts/generateWSRReport.sh
```

```ini
# /etc/systemd/system/wsr-report.timer
[Unit]
Description=Run WSR report every day at 05:05

[Timer]
OnCalendar=*-*-* 05:05:00
Persistent=true

[Install]
WantedBy=timers.target
```

```bash
systemctl daemon-reload
systemctl enable --now wsr-report.timer
systemctl list-timers wsr-report.timer
journalctl -u wsr-report.service -n 50
```

`Persistent=true` 是比 cron 强的地方：关机错过的那次，开机后会补跑一次。

> **不要**用「把脚本改成 root 的身份跑」来绕过限制——ssh 免密建在 bservice 的 `~/.ssh` 下，
> root 跑会用 `/root/.ssh` 的密钥，5 个库全部 `Permission denied`，等于回到没建互信的状态。

---

## 十三、排错对照表（都是实际踩过的）

| 现象 | 根因 | 处理 |
|---|---|---|
| `[FAIL] 连接后未收到任何响应（端口假通 / 中间设备半开连接）`，`rc=3`，且**同一秒**返回 | 邮件中继按源 IP 准入，本机不在白名单：TCP 握手能过（所以不是 `TCP 连接失败`），但服务端不发 220 直接断开 | 见第二节「换执行机时必须重验的三件事」；把本机 IP 加进中继白名单，或换回 `.85` |
| 与上一条同样的日志，但**等待 60 秒**才失败 | 防火墙 `DROP`（报文被静默丢弃，没有 RST） | 查中间设备的策略，`traceroute -T -p 25 10.11.200.212` 定位在哪一跳丢 |
| `crontab -l` 报 `You (bservice) are not allowed to use this program (crontab)` | `/etc/cron.allow` 存在但没列 bservice，或 `/etc/cron.deny` 点了名 | 见第十二节；root 加白名单，或改用 `su - bservice -c`，或换 systemd timer |
| cron 触发了但 5 个库全 `Permission denied (publickey)` | 任务跑在 root 名下，用了 `/root/.ssh` | 必须 `su - bservice -c '...'` 降权执行 |
| 5 个库全 `rc=1`，日志里 `ssh 互信不通` | bservice → omm 没建免密，或密钥建在了 root 下 | 用 `bservice` 重跑 `trust_bservice_to_nodes.sh` |
| `[FAIL] -schema 指定的实例不存在：'csa1'（可选：csa/com/his/plt/smc；all=全部）` | 实例名拼错——`-schema` 只认 `DB_LIST` 第 1 列，不是 IP、也不是 DDL 别名 | 按报错里给的可选值改；要全部就别带 `-schema`，或写 `-schema all` |
| 邮件里只有一两个实例，怀疑漏导 | 本次执行带了 `-schema`，启动横幅会打印「实例范围：指定 N 个（csa,com）」 | 查日志首部即可区分「只导了子集」与「真的漏导」 |
| `GS-00332 ... uds connection ... errno:111` | 该节点是备机，或实例没起 | 换主机；备机不能生成 WSR |
| `目标机找不到 zsql` | omm 的登录 shell PATH 里没有 | `ZSQL_BIN=/opt/gaussdb/app/bin/zsql` 再跑 |
| `区间内快照不足（起 SNAP x，止 SNAP y）` | 时间范围太窄，或当天快照被清理 | 放宽区间，或 `--snap` 指定快照号 |
| `WSR Report Build failed` | 两快照间重启过库 / 执行过 `RESET STATISTIC` | 缩小范围避开 |
| `[FAIL] [xxx] DDL 部分失败：rc=8` | `export_ddl.sh` 里个别 schema 导出/回传失败，其余成功 | 看 `ddl/<库>/_run.log` 和 `<SCHEMA>.log`；通常是单表对象过大超时或权限不足，重跑该库即可 |
| `[FAIL] [xxx] DDL 失败：rc=2/3` | ssh 不通 / zsql 探测失败 / SYS 登录失败 | 与 WSR 同一套互信与环境；单独手工跑 `./export_ddl.sh <别名> <IP> -o /tmp/ddltest` 定位 |
| DDL 全部 rc=4 | schema 自动发现失败（`auto` 别名 + 查不到 `ADM_TABLES`） | 在 `DB_LIST` 里把该库第 3 字段写成明确的 schema 列表别名，或临时手工指定 schema |
| `ddl/<库>/` 目录是空的但 rc=0 | 别名拼错，`export_ddl.sh` 按自动发现跑成功了别的 schema | 核对 `DB_LIST` 第 3 字段（`plt` 必须写 `platform`） |
| `ddl/` 下出现了 6 个 schema 而预期只有 4 个 | 用了 `auto` 自动发现，把系统外的业务 schema 也带上了 | 改成登记别名，或显式传 schema 列表 |
| `EMAIL_ATTACHMENT 文件不存在` | 0 份成功时附件不生成 | 属预期，看邮件正文的失败原因 |
| 邮件到了但附件是空的 | 同上，或 zip 打包时目录为空 | 查 `LOCAL_DIR` 下有没有 html |
| `550 relay denied` / 全部收件人被拒 | SMTP 服务器不转发该域 | 找邮件管理员加白名单 |
| 报 `bad substitution` | 老版本脚本的 `${${DDATE}}` 写法 | 用当前版本 |
| 报 `syntax error near unexpected token '<'` | 用 `sh` 跑且脚本无自举 | 当前版本已内置 bash 自举 |
| 重跑后日志不见了 | 当前版本会清空任务目录，上一轮日志归档在 `${EMAIL_BASE}/.prevlog/` | 去 `.prevlog` 里找；不想清空加 `--keep-old` |
| 附件里出现一堆 `.html.xxx.bak` | 老版本不清目录，`export_wsr.sh` 的同名备份被一起打包 | 升级到当前版本（默认清空重建） |

---

## 十四、与 export_wsr.sh 的耦合点（改脚本前必看）

`generateWSRReport.sh` 通过**环境变量**把上下文传给 `export_wsr.sh`，三个变量被继承：

| 变量 | 传给 export_wsr.sh 后的效果 |
|---|---|
| `LOCAL_DIR` | 报告直接落在本任务目录，而不是默认的 `/home/omm/export_wsr` |
| `LOG_DIR` | 单库日志落在 `LOCAL_DIR/log`，从而被一起打进 zip |
| `SSH_USER` | 默认 `omm`；若目标用户不是 omm，需在本脚本里 `export SSH_USER=xxx` |

因此：**不要**在 `generateWSRReport.sh` 里给 `export_wsr.sh` 单独传 `LOCAL_DIR`，
否则报告会散落到别的目录、zip 里就少了文件。

另外 `export_wsr.sh` 的输出文件名规则是 `wsr_<标识>_<起>_<止>.html`，
本脚本用它反查文件是否存在、大小多少来判断成功与否——所以两边的参数必须完全一致，
这也是为什么改 `SNAP_ENDTIME` 会连带改变报告文件名。


---

## 十五、数据库巡检集成（check_GaussDB_status.sh）

### 15.1 位置与开关

```
WSR 导出（6）→ DDL 导出（6b）→ 【巡检采集（6c）】→ status.tsv → 邮件正文 → 打包 → 发信
```

- 默认**开启**；`--no-status` 关闭；`--deep` 打开重查询（只手工用）。
- 巡检脚本与 `export_wsr.sh` / `export_ddl.sh` 一样按 `BIN_PATH → SCRIPT_PATH → 脚本自身目录` 顺序查找。
- **找不到巡检脚本不会让日报失败**：只打一条 WARN 并跳过，WSR/DDL 照常发信。

### 15.2 传参方式

父脚本把 `DB_LIST` 拼成 `别名|IP;别名|IP` 通过环境变量 `GS_DB_TARGETS` 传下去，
并显式指定 `--out ${LOCAL_DIR}/status`、`--date ${DDATE}`，因此产物目录与日期和日报完全对齐。
用了 `-schema` 时，拼进去的只有选中实例——**不会出现「邮件里 2 个实例、巡检却采了 5 个」**。

```
GS_DB_TARGETS='csa|10.11.139.114;com|10.11.139.111;...' \
  bash check_GaussDB_status.sh --out <任务目录>/status --date 20261118
```

### 15.3 产物

随附件一起发出，目录 `db_status/` 与 `wsr/`、`ddl/` 平级：`db_status_<库>.tsv`、`db_status_all.tsv`、`db_status_<日期>.html`、`db_status_email.html`、`summary.txt`。
其中 `db_status_<日期>.html` 是完整报告（含正常项），邮件里只放异常项。

### 15.4 邮件里长什么样

在原「WSR / DDL」表格**下方**新增一个小节，**原表格一列不动**：

- 有告警时：橙色提示条（`N 个实例中 M 个存在告警：严重 x / 警告 y / 采集失败 z`）+ 表格
  `实例 | 检查项 | 对象 | 实测值 | 结论 | 建议`，**只列 CRIT / WARN / UNKNOWN**；
- 无告警时：一行绿字 `全部 5 个实例巡检正常（12 类检查 / N 项指标，无告警）`。

### 15.5 status.tsv 新增段

文件末尾多一段 `[STATUS]`，便于事后对账：

```
[STATUS]
ALIAS   CRIT  WARN  UNKNOWN  OK  ROWS
com     0     2     1        24  27
...
STATUS_RC       1
```

### 15.6 对退出码的影响

| 巡检结果 | 退出码 |
|---|---|
| 0（无告警） | 不影响（0） |
| 1（仅 WARN） | **不影响**，只在邮件里体现 |
| 2（CRIT）/ 3（有库采集失败） | 整条任务 `exit 1` |
| 巡检脚本异常 / 没产出 summary.txt | 只 WARN，不改退出码（避免巡检故障淹没 WSR 成败） |

### 15.7 耗时

12 项 × 5 库 ≈ **10~30 秒**（每条 `zsql` 一次往返，单项独立超时 `QUERY_TIMEOUT=60s`）。
`-schema` 只导部分实例时按实例数等比下降（2 个库约 4~12 秒）。
`--deep` 会到几分钟量级，不要放进 cron。

---

## 十六、表空间巡检集成（check_GaussDB_tablespace.sh）

### 16.1 位置与开关

```
WSR 导出（6）→ DDL 导出（6b）→ 实例巡检（6c）→ 【表空间巡检（6d）】→ status.tsv → 邮件 → 打包 → 发信
```

- 默认**开启**；`--no-tablespace` 关闭；`--deep` 会**同时**传给 6c 和 6d（重查询，只手工用）。
- 脚本查找顺序同其它辅助脚本：`BIN_PATH → SCRIPT_PATH → 脚本自身目录`。
- **找不到表空间脚本不会让日报失败**：只打 WARN 并跳过，WSR/DDL/实例巡检照常发信。

### 16.2 为什么单独拆一个脚本

表空间有一个别人没有的坑：**`ADM_TABLESPACES.TOTAL_SIZE` 的单位可能是字节，也可能是页（差 8192 倍）**，
判错不会报错，只会把使用率算成 0.01% 或 819200%。所以这套逻辑单独放一份，负责：

- 单位自动判定（已用之和 ÷ `ADM_SEGMENTS` 字节总量：≈1 是字节，≈1/8192 是页），判定依据写进报告；
- 剩余空间的**绝对值**（小表空间 90% 可能只剩几十 MB，只看百分比会误判）；
- `--deep` 下的碎片对账（已用 vs 段实际占用）。

实例巡检里的 G1 已随之移除，避免同一个指标两套阈值、邮件里两行表空间。

### 16.3 产物与邮件呈现

- 产物目录 `${LOCAL_DIR}/db_tablespace_status/`，与 `wsr/`、`ddl/`、`db_status/` 平级，随附件一起发出。
- 邮件里**不新开小节**：表空间片段拼进同一个「巡检摘要」单元格，顺序是「实例巡检」→「表空间容量」。
  - 有告警：`实例 | 表空间 | 使用率 | 剩余 | 结论 | 建议`，只列 **严重（红）/告警（橙）/关注（黄）/未采集** 四级；
    阈值三档：≥80% 关注（黄）、≥85% 或 剩余 <1024 MB 告警（橙）、≥95% 严重（红）；
  - 无告警：一行绿字 `2 个实例共 6 个表空间，无告警；最紧 com USERS（使用率 71.3%，剩余 86.0 GB）`。

### 16.4 status.tsv 新增段

```
[TABLESPACE]
ALIAS   CRIT  WARN  UNKNOWN  TABLESPACES
com     0     1     0        12
...
TS_RC   1
```

### 16.5 对退出码的影响

| 表空间结果 | 退出码 |
|---|---|
| 0（无告警） | 不影响 |
| 1（仅 WARN） | **不影响**，只在邮件里体现 |
| 2（CRIT，如使用率 ≥90% 或剩余 <1GB）/ 3（有库采集失败） | 整条任务 `exit 1` |
| 脚本异常 / 没产出 summary.txt | 只 WARN，不改退出码 |

### 16.6 耗时

常驻 4 条 SQL（表空间列表 + 数据文件 + ID 映射 + 段字节聚合）× 5 库 ≈ **5~15 秒**。
`-schema` 收窄后按实例数等比下降。
`--deep` 会增加 4 条 `ADM_SEGMENTS` 全库扫描 + 2 条数据文件聚合，视库大小到几十秒，不要放进 cron。

### 16.7 数据文件与表空间的关联

`DV_DATA_FILES` 只有 `TABLESPACE_ID`，所以 6d 里多查一条映射（`ADM_TABLESPACES` /
`DV_TABLESPACES` 依次尝试），本地按 ID 关联后：
- 报告「二、分实例明细」的每个实例下方，多一张 `表空间 | 序号 | 大小(MB) | 自动扩展 | 上限(GB) | 状态 | 文件路径` 表；
- `db_tablespace_status_all.tsv` 里多出 `DF1 … SIZE_MB` 行，路径在明细列；
- 附带一道**单位二次校验**（`DF9 UNIT_CHECK`）：Σ数据文件字节 ÷ Σ表空间总量，落在 0.5~2.0 视为一致。

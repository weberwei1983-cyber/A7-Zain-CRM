# generateServerCheck.sh 使用说明

A7 ZAIN CRM 的 **生产节点磁盘巡检日报编排脚本**：调用 `checkDiskUsage.sh` 逐一登录 41 台节点采集
`df -P` → 解析告警与失败 → 生成 HTML 正文 → 打包原始日志 → 通过内网 SMTP 群发。

它本身不采集数据，只做**编排 + 解析 + 排版 + 投递**；实际采集由 `checkDiskUsage.sh`（expect 密码登录）完成。

- 执行机：`10.11.144.85`（hostname `pr-k8s01`），用户 **`bservice`**
- 位置：`/home/bservice/scripts/generateServerCheck.sh`
- 产出：`/home/bservice/email/ServerCheck_<yyyyMMddHHmmss>/`

---

## 一、三个脚本的分工

| 脚本 | 职责 | 谁调用 |
|---|---|---|
| `checkDiskUsage.sh` | 纯采集：expect 登录 41 台，取 `df -P`，判定超阈值，写控制台 + `/tmp` 日志 | 本脚本；也可手工跑 |
| **`generateServerCheck.sh`** | 编排：调采集 → 解析 → HTML → 打包 → 发信 → 清理 | crontab 或手工 |
| `smtp_send_mail.sh` | 投递：纯 bash SMTP，支持 HTML 正文 + 附件 | 本脚本；WSR 日报复用 |

> 与 `generateWSRReport.sh`（数据库 WSR + DDL 日报）是**并列的两条日报线**，共用
> `smtp_send_mail.sh` 与 `config.env`（收件人、SMTP 服务器），互不干扰：
> 一条管「节点磁盘」，一条管「数据库性能快照」。

---

## 二、整体链路

```
                10.11.144.85 (bservice)
                ┌────────────────────────────────────────────────┐
                │ generateServerCheck.sh                         │
                │  ① 加锁 / 建目录 / 清理旧任务目录                │
                │  ② sh checkDiskUsage.sh -u bservice -T 85 -v   │
                │       ├── expect 逐台登录 41 个节点             │
                │       ├── 远端 df -P | grep -v 虚拟文件系统      │
                │       └── 输出告警行 / 失败行 / 汇总行           │
                │  ③ 解析成 告警明细 + 异常节点 + 四项汇总          │
                │  ④ 生成 HTML 正文（摘要卡 + 两张表）             │
                │  ⑤ 打包 log/ + raw + html → zip                │
                │  ⑥ smtp_send_mail.sh ──► 10.11.200.212:25      │
                │  ⑦ 清理 3 天前的 ServerCheck_* 目录             │
                └───────────────────────────┬────────────────────┘
                                            │ expect 密码登录 :22
        ┌───────────┬───────────┬───────────┴───────────┬───────────┐
        ▼           ▼           ▼                       ▼           ▼
      pr-web*    pr-ignite*   pr-k8m*                pr-k8s*     pr-db-*
      （41 台，web / ignite / k8s-master / k8s-node / k8s-proxy / db）
```

节点清单不在本脚本里，而在 `checkDiskUsage.sh` 的 `NODE_LIST` 数组（`IP + 空格 + 主机名`）。
增删节点改那里，本脚本无需改动。

---

## 三、前置条件（缺一不可）

| 条件 | 怎么确认 |
|---|---|
| 以 `bservice` 身份运行 | `whoami` 必须是 `bservice`；root 跑会找 `/root` 下的配置与密钥 |
| 本机装了 `expect` | `command -v expect`；缺失时脚本直接中止（RHEL/CentOS：`yum install -y expect`） |
| 到 41 个节点的 22 端口可达 | `timeout 3 bash -c 'cat < /dev/null > /dev/tcp/10.11.144.70/22' && echo ok` |
| 三个脚本 + 配置同目录 | `checkDiskUsage.sh`、`smtp_send_mail.sh`、`config.env` 在 `/home/bservice/scripts` |
| 被检账号密码正确 | 先手工 `ssh bservice@10.11.144.70` 验证一次，别等脚本报 41 个失败 |
| 执行机能访问 `10.11.200.212:25` | `telnet 10.11.200.212 25` 有 220 欢迎语 |
| `EMAIL_BASE` 可写 | `/home/bservice/email` 属主是 `bservice` |

> 巡检是**逐台串行**的（不做并发），耗时随节点数量与各节点 sshd 响应速度变化；
> 开 `-v` 采集 expect 会话会略慢、产物也更大，排障期建议开着，稳定后可 `--no-debug` 关掉。
> 实际耗时以编排日志末尾的「总耗时」为准。

---

## 四、部署

```bash
# 1) 上传（三个文件一起，config.env 只传一次）
scp generateServerCheck.sh checkDiskUsage.sh config.env \
    bservice@10.11.144.85:/home/bservice/scripts/

# 2) 权限：脚本可执行，config.env 含密码 → 600
ssh bservice@10.11.144.85 'cd /home/bservice/scripts \
  && chmod 755 generateServerCheck.sh checkDiskUsage.sh \
  && chmod 600 config.env'

# 3) 自检
ssh bservice@10.11.144.85 '/home/bservice/scripts/generateServerCheck.sh -h | head -5'
```

`config.env` 已存在时**不要覆盖**（里面有收件人和密码），改动请直接编辑服务器上那份。

---

## 五、第一次运行：三段式

别一上来就群发，按下面三步走：

```bash
# ① 只看命令，不执行、不建目录、不发信
./generateServerCheck.sh -n

# ② 真巡检、真出 HTML，但不发邮件
./generateServerCheck.sh -m
#    然后打开看：/home/bservice/email/ServerCheck_<时间戳>/server_check.html

# ③ 确认排版与数据都对，正式发信
./generateServerCheck.sh
```

第二步产出的 HTML 可以直接用浏览器打开（或拷回本地看），重点核对三处：

- 摘要卡四个数字是否与 `checkDiskUsage.sh` 控制台的「汇总」行一致
- 告警表里最长的那条路径有没有把表格撑破（已做 72 字符中段截断）
- 异常节点表是否为空；不为空时先解决登录问题，再发信

---

## 六、参数

| 参数 | 含义 | 默认 |
|---|---|---|
| `-T <阈值>` | 磁盘告警阈值（%），**大于**该值才告警 | `85`（`config.env` 的 `WARN_THRESHOLD`） |
| `-u <用户>` | 登录被检节点的用户名 | `bservice` |
| `-p <密码>` | 登录密码 | `config.env` 的 `CHECK_PASS` |
| `-t <秒>` | 单节点登录超时 | `15` |
| `--no-debug` | 关闭 expect 会话采集（默认是给 `checkDiskUsage.sh` 传 `-v`） | 默认开 `-v` |
| `--mail-on-alarm` | 仅在有告警/异常节点时才打包发信；无告警时静默出报告 | 关闭（每轮都发） |
| `-m` | 只巡检 + 出报告，不发邮件 | 发 |
| `-n` | 试运行：只打印将执行的命令 | — |
| `-f <文件>` | 用已有巡检输出离线渲染（见 8.3） | — |
| `-k <天数>` | 历史任务目录保留天数 | `15` |
| `--no-prune` | 不清理历史目录 | 清理 |
| `--keep-old` | 不清空同名任务目录 | 清空重建 |
| `-h` | 帮助（直接打印脚本头部注释） | — |

优先级：**命令行 > config.env > 脚本内置默认值**。

```bash
# 临时把阈值压到 70 看一眼，不发邮件
./generateServerCheck.sh -T 70 -m

# 换账号试（比如 root 已开放密码登录）
./generateServerCheck.sh -u root -p 'xxx' -m

# 关掉 expect 会话采集，跑得快些
./generateServerCheck.sh --no-debug
```

---

## 七、环境变量与 config.env

### 7.1 共享配置：config.env

收件人、SMTP 服务器、巡检账号统一放在这里，**与 `generateWSRReport.sh` 共用同一份**：

```
/home/bservice/scripts/config.env
```

| 分组 | 变量 | 影响 |
|---|---|---|
| 收件人 | `RECP_LIST` | 两个日报共用，改这一处两边同时生效 |
| SMTP | `EMAIL_SERVER_IP` / `EMAIL_SERVER_PORT` / `EMAIL_FROM` | 两个日报共用 |
| 巡检 | `CHECK_USER` / `CHECK_PASS` / `WARN_THRESHOLD` / `CHECK_TIMEOUT` / `CHECK_DEBUG` | 仅本脚本 |
| 通用 | `KEEP_DAYS` | 历史目录保留天数，**四个脚本共用**（Inventory / WSR / ServerCheck / LDAP），默认 3 |

改收件人：

```bash
vi /home/bservice/scripts/config.env     # 编辑 RECP_LIST=( ... )，一行一个
```

**加载顺序**（脚本启动时自动 source）：

| 顺序 | 来源 |
|---|---|
| 1 | 显式 `CONFIG_ENV=/path/config.env` |
| 2 | `${BIN_PATH}/config.env`（默认 `/home/bservice/scripts/config.env`） |
| 3 | 脚本自身所在目录的 `config.env` |
| 4 | 显式 `RECP_TO="a@x.com;b@y.com"`（一次性覆盖，优先级最高） |

> **脚本内已不再保留收件人副本**：`RECP_LIST` 只在 `config.env` 中定义。
> 配置文件缺失或列表为空时直接报错退出（退出码 2），不会悄悄改用其他地址。

启动横幅会打印实际读到哪一份，便于确认：

```
 配置文件   : /home/bservice/scripts/config.env（已加载）
 收件人     : 1 个
```

### 7.2 其他可覆盖的环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `BIN_PATH` | `/home/bservice/scripts` | 辅助脚本与 `config.env` 所在目录 |
| `EMAIL_BASE` | `/home/bservice/email` | 任务目录基底 |
| `EMAIL_TITLE` | `A7 ZAIN CRM Server Disk Check <日期>` | 邮件主题 |
| `RECP_TO` | 由 `RECP_LIST` 拼成 | 分号分隔，一次性覆盖收件人 |
| `TASKNAME` | `ServerCheck_<时间戳>` | 任务目录名 |
| `CONFIG_ENV` | 见 7.1 | 指定其他配置文件 |

---

## 八、目录与产出

### 8.1 目录结构

```
/home/bservice/email/
├── ServerCheck_20261115201100/          ← 本次任务目录（时间戳，一场巡检一个）
│   ├── server_check.html                邮件正文（也能直接用浏览器打开）
│   ├── raw_check_output.log             巡检脚本的完整控制台输出（排障第一现场）
│   ├── status.tsv                       结构化结果，便于对账
│   ├── ServerCheck_20261115201100.zip   附件（html + raw + status + log/）
│   └── log/
│       ├── disk_result_20261115201103.log    41 台的分区明细（含未告警项）
│       ├── expect_debug_20261115201104.log    expect 会话记录（-v 时产生）
│       └── ServerCheck_20261115201100.log     编排日志（含 SMTP 段）
├── log/
│   └── smtp_send_mail_20261115.log      SMTP 投递日志（按天，两个日报共用）
└── A7_Zain_CRM_WSR_Report_.../          ← WSR 日报，与本脚本无关
```

### 8.2 status.tsv

```
field       value
taskname    ServerCheck_20261115201100
start       2026-11-15 20:11:00
end         2026-11-15 20:11:52
threshold   85
total       41
ok          41
fail        0
alarm       3
```

对账用：`alarm` 与正文摘要卡、与 `checkDiskUsage.sh` 汇总行三者必须一致。

### 8.3 `-f` 离线渲染

用历史输出重新出报告，不重新采集：

```bash
./generateServerCheck.sh -f /home/bservice/email/ServerCheck_20261115201100/raw_check_output.log -m
```

典型用途：邮件发送失败后重发、改 HTML 样式后回放历史数据、本机无 `expect` 时预览排版。

> **注意**：`-f` 模式下 `-T` 只影响正文文案，**不会重新判定告警**——阈值判定发生在采集端
> （`checkDiskUsage.sh` 的 `-T`），离线渲染只是把既有告警行重新排版。要改口径必须重新采集。

---

## 九、邮件正文结构

```
┌──────────────────────────────────────────────────────────┐
│ A7 ZAIN CRM | Server Disk Usage Check                    │  深蓝品牌条
│ Production Nodes · Threshold 85% · 2026-11-15 20:11      │
├──────────────────────────────────────────────────────────┤
│ 需要关注：超阈值分区 3 个，异常节点 0 台                     │  状态横幅（绿/红）
├──────────────────────────────────────────────────────────┤
│   41         41          0           3                   │  四张摘要卡
│ 巡检节点   采集成功    采集失败   超阈值分区                 │
├──────────────────────────────────────────────────────────┤
│ 巡检区间 / 执行主机 / 告警口径                              │
├──────────────────────────────────────────────────────────┤
│ 一、超阈值分区明细（3 个）                                  │
│  节点 | 文件系统 | 挂载点 | 使用率 | 水位条                 │  按使用率降序
├──────────────────────────────────────────────────────────┤
│ 二、异常节点（0 台）                                        │
│  节点 | IP | 失败原因                                      │
├──────────────────────────────────────────────────────────┤
│ 附件说明 / 过滤规则 / 告警口径                                │
│ 本邮件由 generateServerCheck.sh 自动生成…                   │
└──────────────────────────────────────────────────────────┘
```

几个排版约定（都是为邮件客户端兼容性做的）：

1. **水位条用嵌套 table**，不用 flex/div 百分比——Outlook、企业微信邮箱对 `flex` 支持极差。
   颜色分档：`≥90%` 红、`≥阈值`（当前 85%）橙、其余蓝——门限跟随 `-T`，改阈值时水位条自动同步。
2. **超长路径中段截断到 72 字符**（`/a/b/c … /x/y/z`）。k8s 的 NFS/PVC 挂载点可达 120+ 字符，
   Outlook 用 Word 引擎渲染、不支持 `word-break`，不截断会横向撑破表格。完整路径在附件日志里。
3. **告警按使用率降序**，最危险的在最上面，不用翻页找。
4. 表格固定列宽（`width` 属性），避免内容把列宽挤变形。

---

## 十、告警口径与过滤规则

### 10.1 判定口径

- 只有使用率 **大于** 阈值才告警（默认 `-T 85`：`86%` 告警，`85%` 不告警）
- 逐分区判定，同一节点多个分区各自成行
- 采集失败的节点**不参与判定**，在「异常节点」表单列，并在页脚给出提示——不会伪装成「正常」

### 10.2 过滤的虚拟文件系统

```
containerd | tmpfs | devtmpfs | loop | udev
```

**在远端就过滤**（`sh -c 'df -P | grep -v -e …'`），不是采集回来再筛。原因见下一节。

### 10.3 为什么必须在远端过滤

k8s 节点上每个 Pod 都有 `shm` 挂载，路径形如

```
/var/lib/kubelet/pods/<uuid>/volumes/kubernetes.io~projected/kube-api-access-xxxxx
```

单行数百字符、整机数百行，`df -P` 输出可达数百 KB。expect 的匹配缓冲默认只有 **2000 字节**，
超了会滚动丢弃——表头、真实磁盘行乃至结束标记全丢，表现为「登录成功但无数据」或「会话提前结束」。

所以采集端做了两件事：远端先 `grep -v` 压到几 KB，同时把 `match_max` 提到 4 MB 兜底。
这是 `checkDiskUsage.sh` v5 的修复，本脚本依赖它——**别把远端过滤去掉**。

---

## 十一、执行流程（12 步）

| 步 | 动作 | 失败时 |
|---|---|---|
| 1 | 解析参数、加载 `config.env`、校验收件人非空 | 退出 2 |
| 2 | `flock` 单实例锁（`/tmp/.generateServerCheck.lock`） | 退出 2，提示已有实例在跑 |
| 3 | 清空同名任务目录（`--keep-old` 跳过） | 告警后继续 |
| 4 | `mkdir` 任务目录 / `log`；`: >` 编排日志 | 退出 2 |
| 5 | 打印横幅（配置文件、阈值、账号、收件人数） | — |
| 6 | 定位 `checkDiskUsage.sh` / `smtp_send_mail.sh`，检查 `expect` | 退出 2 |
| 7 | 选打包工具（`zip` 缺失回退 `tar.gz`） | — |
| 8 | 执行巡检，捕获 stdout+stderr 到 `raw_check_output.log` | 记录返回码后继续 |
| 9 | 归档 `/tmp` 下的分区明细日志，收走 expect 会话日志 | 告警后继续 |
| `10` | 解析汇总 / 告警 / 异常，写 `status.tsv` | 无汇总行时各项按 0 处理 |
| 11 | 生成 HTML；`--mail-on-alarm` 且无告警时跳过打包与发信 | 打包失败→只发正文并在正文插红字提示；发信失败→退出 3 |
| 12 | 清理超过 `KEEP_DAYS`（默认 3）天的 `ServerCheck_*` 目录，打印汇总 | — |

设计要点：**采集失败不中断**。哪怕 41 台全失败，脚本仍会把失败原因做成报告发出来——
这正是排查时最需要的信息。

---

## 十二、保留与清理

| 对象 | 策略 |
|---|---|
| 同名任务目录 | 默认先清空再重建（`--keep-old` 保留历史文件） |
| `ServerCheck_*` 历史目录 | 保留 `KEEP_DAYS`（默认 3 天，`config.env` 可调）天，每次运行结束清理更早的 |
| `/tmp/checkDiskUsage_result.log_*` | `checkDiskUsage.sh` 自带 7 天清理；本脚本复制一份进任务目录 |
| `/tmp/checkDiskUsage_debug_*.log` | 本脚本 `mv` 收进任务目录（原脚本不清理它，留着会无限堆积） |
| `email/log/smtp_send_mail_*.log` | 按天追加，不自动清理，需人工或另设清理 |

清理有路径白名单：只删 `${EMAIL_BASE}/ServerCheck_*` 且跳过当前任务目录，不会误伤 WSR 日报目录。

---

## 十三、退出码

| 码 | 含义 | 挂监控时怎么用 |
|---|---|---|
| `0` | 全部正常（无告警、无异常节点、邮件已发） | 静默 |
| `1` | 存在超阈值分区 **或** 采集失败节点 | **业务告警**，通知运维处理磁盘 |
| `2` | 前置检查失败 / 巡检无任何输出 / 收件人为空 / 锁冲突 | **脚本故障**，检查环境 |
| `3` | 邮件发送失败（报告已生成，只是没发出去） | **投递故障**，重发即可 |

监控配置示例：

```bash
/home/bservice/scripts/generateServerCheck.sh
case $? in
  0) : ;;                                              # 正常
  1) echo "磁盘告警，见最新 ServerCheck 目录" | mail -s ALERT ... ;;
  2) echo "巡检脚本执行失败" | mail -s FAIL ... ;;        # 脚本/环境问题
  3) echo "邮件投递失败，报告已生成" | mail -s MAILFAIL ... ;;
esac
```

---

## 十四、crontab

### 14.1 每天一次（默认场景）

```cron
MAILTO=""
# 每天 08:00 巡检并群发
0 8 * * * /home/bservice/scripts/generateServerCheck.sh >> /home/bservice/email/log/cron_servercheck_$(date +\%Y\%m\%d).log 2>&1
```

### 14.2 每 15 分钟一次（高频巡检）

```cron
MAILTO=""
# 每 15 分钟巡检；仅在有告警/异常节点时发信，保留 3 天
*/15 * * * * /home/bservice/scripts/generateServerCheck.sh --mail-on-alarm -k 3 >> /home/bservice/email/log/cron_servercheck_$(date +\%Y\%m\%d).log 2>&1
```

三个参数各自解决一个高频场景的副作用：

| 参数 | 不加会怎样 |
|---|---|
| `--mail-on-alarm` | 一天 **96 封**邮件 × 11 人 ≈ 1000 封/天，收件人很快会把日报拉进黑名单 |
| `-k 3` | 一天 96 个 `ServerCheck_*` 目录，15 天就是 **1440 个**，`ls` 都卡；按默认 3 天约 **288 个** |
| 日志按天分文件 | 单一 `cron_servercheck.log` 一天涨几千行，翻不动 |

> `--mail-on-alarm` 只跳过**打包与发信**，HTML 与原始日志照常落盘。
> 所以「不发信」不等于「没巡检」——出问题时可以去对应时间戳目录里翻现场。

若想「高频兜底 + 每天一份完整日报」，再加一条（用 `08:05` 避开 `*/15` 的整点，防止两条撞锁）：

```cron
5 8 * * * /home/bservice/scripts/generateServerCheck.sh >> /home/bservice/email/log/cron_daily_$(date +\%Y\%m\%d).log 2>&1
```

### 14.3 通用注意事项

脚本内部已补全 `PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`，cron 环境可直接跑。

cron 的四个坑：

1. **别在 crontab 里写密码**——`crontab -l` 任何人可读。密码放 `config.env`（600）。
2. **`>>` 重定向必须有**，否则脚本输出全丢，出问题无从下手。
3. **`%` 必须转义成 `\%`**——crontab 里 `%` 是换行符，`date +\%Y\%m\%d` 写错会静默失败。
4. **确认 cron 守护进程认 bservice 的 crontab**：`crontab -l` 有内容 ≠ 会执行，
   排查见 `generateWSRReport.sh使用.md` 第十二节「被 cron 访问控制挡住时」。

高频场景还有一个现象属正常：若上一轮尚未结束（41 台串行遇到慢节点），
下一轮会被 `flock` 挡掉，日志里出现一行「已有另一个 generateServerCheck.sh 在实例运行」。
这是保护，不是故障；频繁出现才说明单轮耗时超过了间隔。

手工验证 cron 环境是否等价：

```bash
env -i HOME=/home/bservice PATH=/usr/bin:/bin SHELL=/bin/sh \
  /home/bservice/scripts/generateServerCheck.sh -m
```

---

## 十五、排错对照表

### 15.1 脚本层面

| 现象 | 原因 | 处理 |
|---|---|---|
| `本机未安装 expect` | 缺依赖 | `yum install -y expect` |
| `找不到 checkDiskUsage.sh` | 脚本不在 `BIN_PATH` | 放同目录，或 `BIN_PATH=/path` |
| `已有另一个 generateServerCheck.sh 在实例运行` | 上一轮没跑完 / 卡住 | `ps -ef \| grep generateServerCheck`，确认后删 `/tmp/.generateServerCheck.lock` |
| `收件人为空` | `config.env` 的 `RECP_LIST` 被清空 | 补回收件人，或临时 `RECP_TO="a@x.com"` |
| 横幅显示「配置文件…（未找到）」 | `config.env` 位置不对或不可读 | 放到 `BIN_PATH` 下，`chmod 600`，属主 `bservice` |
| `打包失败` | 磁盘满 / 无 zip 且 tar 也失败 | 看 `df -h /home`；只发正文不影响告警信息，正文会自动插入「附件打包失败，原始数据在服务器」提示 |
| `邮件发送失败 rc=1` | SMTP 环境变量缺失 | 检查 `config.env` 的 `EMAIL_*` |
| `邮件发送失败 rc=2` | 连不上 `10.11.200.212:25` | `telnet 10.11.200.212 25` |
| `邮件发送失败 rc=4` | 收件人全被拒（白名单/域名） | 找邮件管理员加白名单 |

### 15.2 数据层面（问题在 checkDiskUsage.sh）

| 现象 | 原因 | 处理 |
|---|---|---|
| 41 台全 `认证失败` | 密码错 / 账号锁 / 禁密码登录 | 手工 `ssh` 验证；失败行里有「服务端回显」原文 |
| k8s 节点全 `会话提前结束` | `df` 输出撑爆 expect 缓冲 | 确认 `checkDiskUsage.sh` 是 v5+（远端过滤 + `match_max`） |
| 某台 `登录成功但无有效磁盘行` | 过滤后只剩表头 / `df` 被 wrapper 拦截 | 看 `raw_check_output.log` 里的「原始输出」提示 |
| 告警数为 0 但明显有盘快满 | 阈值过高 或 该分区被过滤规则误杀 | 用 `-T 60` 复跑；检查 `df` 输出是否含 `tmpfs` 等关键词 |
| 告警行显示错乱（`!!! Usage: 84%sholdAlarm`） | `\r` 残留被终端当回车 | `checkDiskUsage.sh` 需 v6+ |
| 摘要卡数字与汇总行不符 | 输出被截断 / 手工传了残缺的 `-f` 文件 | 看 `raw_check_output.log` 是否完整 |

---

## 十六、改脚本前必看

### 16.1 与 checkDiskUsage.sh 的耦合点

| 耦合 | 说明 | 改了会怎样 |
|---|---|---|
| 输出格式 | 解析依赖四条固定文案：`节点总数 … ｜ 成功 …`、`!!!DiskThresholdAlarm｜Node：…`、`>>> 节点 xxx(ip) 检查失败（…）`、`磁盘检查开始/结束时间：…` | 改文案 → 本脚本解析为 0，摘要卡全空 |
| 分隔符 | 告警行用全角 `｜` 分割 | 改成半角 `\|` → 告警表解析失败 |
| `-T/-u/-p/-t/-v` | 参数名与语义 | 改名 → 参数透传失效 |
| `日志 /tmp/checkDiskUsage_result.log_*` | 汇总行末尾带此路径，用于归档 | 去掉 → 附件里没有分区明细 |
| `expect 会话记录：/path` | 首行带此路径，用于收走 debug 日志 | 去掉 → `/tmp` 里 debug 日志堆积 |

### 16.2 改配置的正确姿势

| 想改什么 | 改哪里 | 不要改哪里 |
|---|---|---|
| 收件人 | `config.env` 的 `RECP_LIST` | 两个脚本里的兜底清单（只在 config 缺失时生效） |
| SMTP 服务器 | `config.env` 的 `EMAIL_*` | 脚本里的 `${EMAIL_SERVER_IP:-…}` 默认值 |
| 巡检账号/密码 | `config.env` 的 `CHECK_USER/CHECK_PASS` | 更不要写在 crontab 里 |
| 告警阈值 | `config.env` 的 `WARN_THRESHOLD` 或命令行 `-T` | — |
| 被检节点清单 | `checkDiskUsage.sh` 的 `NODE_LIST` | 本脚本（没有节点清单） |
| HTML 排版 | 本脚本第 8 节 heredoc | 别动解析逻辑 |

---

## 十七、修订记录

| 日期 | 变更 |
|---|---|
| 2026-11-15 v1 | 首版。仿 `generateWSRReport.sh` 骨架：bash 自举、`find_helper`、flock、分层退出码、保留天数清理；正文为「摘要卡 + 告警明细 + 异常节点」；告警降序 + 水位条 + 长路径截断；`/tmp` 卫生处理（复制 result 日志、收走 debug 日志） |
| 2026-11-15 v2 | 收件人与 SMTP 配置抽到共享 `config.env`（与 WSR 日报共用）；新增 `CONFIG_ENV` 三级查找与「配置文件」横幅行；`RECP_LIST` 改为条件赋值，内置清单降级为兜底 |
| 2026-11-15 v3 | 与 `generateWSRReport.sh` 对齐两处行为：①打包失败时在正文末尾插入红色提示（原先只有控制台告警，收件人看到「附件 xxx」却收不到包）；②汇总行的附件/邮件状态按实际结果呈现，发信失败不再显示「已发送」 |
| 2026-11-15 v4 | 告警阈值默认 80 → 85（`config.env` 与脚本兜底同步）；水位条配色门限改为跟随阈值；新增 `--mail-on-alarm`（无告警时跳过打包与发信），支撑「每 15 分钟巡检、只在异常时打扰」的用法 |

---

*本文件与 `generateServerCheck.sh` 同步维护。脚本行为变更后请一并更新第六、八、十一、十三节。*

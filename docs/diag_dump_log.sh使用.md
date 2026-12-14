# diag_dump_log.sh 使用说明

> 版本：v1.0.0（2026-12-13）
> 执行机：`10.11.139.85`（pr-k8s01），用户 `bservice`
> 取数目标：`omm@10.11.139.121`（pr-db-smc-b）的 `/opt/dump/log`
> 配套：`smtp_send_mail.sh`（发信）、`config.env`（收件人与 SMTP 参数）

一句话：**去 pr-db-smc-b 把最新日期的 dump 日志拉回 85，打包挂附件，用 163 邮箱发出来。**

---

## 一、整体链路

```
 10.11.139.85 (bservice)
 ┌──────────────────────────────────────────────┐
 │ ./diag_dump_log.sh                           │
 │   ① ssh 免密探测 + 主机名核对                 │
 │   ② 远端列举 /opt/dump/log/*.log（只读）      │
 │   ③ 选定日期（-d 指定，或自动取最大）          │
 │   ④ scp 回传 → 大小比对 → 双向 MD5 校验        │
 │   ⑤ 生成正文（文件清单）                       │
 │   ⑥ zip 打包（无 zip 回退 tar.gz）             │
 │   ⑦ 调 smtp_send_mail.sh 发信（失败重试）      │
 │   ⑧ 清理超期任务目录                           │
 └──────────────────────────────────────────────┘
        │ ssh/scp                      │ SMTP 10.11.200.212:25
        ▼                              ▼
 omm@10.11.139.121              收件人（config.env 的 RECP_LIST）
 /opt/dump/log/20261213.log     —— 当前为 weberwei1983@163.com
```

**只读保证**：全程只 `ls` / `stat` / `wc` / `md5sum` / `cat` 远端文件，**不删除、不修改、不移动**。

---

## 二、前置条件（缺一不可）

1. **ssh 互信**：`10.11.139.85` 的 `bservice` 能免密登录 `omm@10.11.139.121`。
   这是唯一脚本无法自愈的前提，部署前必须先验：

   ```bash
   ssh -o BatchMode=yes omm@10.11.139.121 'echo ok'
   ```

   失败则：`ssh-copy-id omm@10.11.139.121`

2. **远端目录可读**：`omm` 对 `/opt/dump/log` 有读权限（`ls -l` 能看到文件即可）。

3. **配套脚本就位**：`smtp_send_mail.sh` 与 `config.env` 在 `/home/bservice/scripts/` 下，
   且 `config.env` 里 `RECP_LIST` 非空。

4. **依赖命令**：`bash 4+`、`base64`、`ssh`、`scp`、`awk`、`sed`、`stat`、`md5sum`、`find`。
   `zip` 缺失不致命（自动回退 `tar.gz`）。

---

## 三、部署

```bash
# 1. 上传到 85（本机生成 → 人工拷贝，生产隔离，无直连）
#    Windows → 85：scp 或其他方式，落到 /home/bservice/scripts/
chmod 755 /home/bservice/scripts/diag_dump_log.sh

# 2. 语法自检（可选）
bash -n /home/bservice/scripts/diag_dump_log.sh && echo OK

# 3. 帮助
cd /home/bservice/scripts && ./diag_dump_log.sh -h
```

> ⚠️ **换行符**：脚本必须以 LF 保存。上传后自检
> `tr -cd '\r' < diag_dump_log.sh | wc -c` 必须为 `0`，
> 否则报 `bad interpreter: /bin/bash^M`。修复：`sed -i 's/\r$//' diag_dump_log.sh`。

---

## 四、第一次运行：三段式

```bash
cd /home/bservice/scripts

# ① 干跑：只做只读探测，打印将要回传的文件与将执行的命令，不建目录、不回传、不发信
./diag_dump_log.sh -n

# ② 真采集：回传 + 校验 + 打包，但不发信（确认 dump/ 里的文件对得上）
./diag_dump_log.sh -m

# ③ 完整链路：采集 + 打包 + 发信
./diag_dump_log.sh
```

第 ② 步做完，务必和远端对一下：

```bash
ls -l /home/bservice/email/Dump_Diag_<日期>/dump/
ssh omm@10.11.139.121 'ls -l /opt/dump/log/'
```

大小一致、`status.tsv` 状态为 `OK(md5)` 再进第 ③ 步。

---

## 五、参数

| 参数 | 说明 |
|---|---|
| `-d yyyyMMdd` | 取**指定日期**的日志（该日期全部分段文件一起取）。不传 = 取远端**日期最大**的一组 |
| `-n` | 试运行。只做只读探测 + 打印计划，不建目录、不回传、不发信 |
| `-m` | 只采集 + 打包，不发信 |
| `-r "a@x.com;b@y.com"` | 临时覆盖收件人（分号分隔，优先级高于 `config.env` 的 `RECP_LIST`） |
| `-k N` | 历史任务目录保留天数，默认继承 `config.env` 的 `KEEP_DAYS=3` |
| `--no-prune` | 本次不清理历史目录 |
| `--keep-old` | 不清空同名任务目录（默认清空重建） |
| `--send-empty` | 远端无匹配文件时仍发一封「未发现日志」邮件（默认不发信，退出码 2） |
| `--mail-retry N` | 发信失败最多重试 N 次，默认 5，`0` = 不重试 |
| `--mail-retry-interval S` | 重试间隔秒数，默认 300 |
| `--ssh-timeout S` | ssh 连接超时，默认 60 秒 |
| `-h` / `--help` | 打印脚本头部说明 |

### ⚠️ 与 generateWSRReport.sh 的参数差异（最易踩的坑）

| 参数 | generateWSRReport.sh | diag_dump_log.sh |
|---|---|---|
| `-t` | **最近 N 小时**（如 `-t 24`） | **无此参数**。传了会直接报错并提示改用 `-d` |
| `-d` | 数据日期 | 取数日期（语义相同） |
| `-p` / `-k` | `-p` 清历史目录 | **`-k N`** 设保留天数，`-p` 已取消 |

> 记法：本脚本只认**日期**，不认**小时**。`./diag_dump_log.sh -t 24` 会失败，
> 正确写法是 `./diag_dump_log.sh -d 20261213`。

---

## 六、环境变量（全部可覆盖，正常不用改）

| 变量 | 默认值 | 说明 |
|---|---|---|
| `BIN_PATH` | `/home/bservice/scripts` | 找 `smtp_send_mail.sh` 与 `config.env` 的目录 |
| `EMAIL_BASE` | `/home/bservice/email` | 任务目录的父目录 |
| `DUMP_HOST` | `10.11.139.121` | dump 日志所在节点 IP |
| `DUMP_HOSTNAME` | `pr-db-smc-b` | 用于主机名核对（不一致只警告，不中止） |
| `DUMP_USER` | `omm` | 远端登录用户 |
| `SSH_PORT` | `22` | ssh 端口 |
| `REMOTE_DUMP_DIR` | `/opt/dump/log` | 远端日志目录 |
| `SSH_BIN` / `SCP_BIN` | `ssh` / `scp` | 命令覆盖点（走跳板或自定义客户端时用） |
| `SSH_TIMEOUT` | `60` | ssh 连接超时秒数 |
| `KEEP_DAYS` | `3` | 历史目录保留天数（`-k` 优先） |
| `MAIL_RETRY_MAX` | `5` | 发信重试次数（`--mail-retry` 优先） |
| `MAIL_RETRY_INTERVAL` | `300` | 重试间隔秒（`--mail-retry-interval` 优先） |
| `EMAIL_SERVER_IP` | `10.11.200.212` | SMTP 服务器（`config.env` 覆盖） |
| `EMAIL_SERVER_PORT` | `25` | SMTP 端口 |
| `EMAIL_FROM` | `MTN@mtn.com.sy` | 发件人 |
| `RECP_LIST` | `config.env` 定义 | 收件人清单（数组） |
| `CONFIG_ENV` | 自动查找 | 指定配置文件路径 |

**收件人优先级**：`-r` 参数 > `RECP_TO` 环境变量 > `config.env` 的 `RECP_LIST`。
脚本内不保留收件人副本，改人只改 `config.env`。

---

## 七、日期口径与文件匹配

- 只认 `/opt/dump/log` **顶层**、文件名形如 `yyyyMMdd.log` 的文件；
  同时兼容分段命名 `yyyyMMdd.<序号>.log`（同日多个一起取走）。
- 忽略：子目录、`20261213.log.bak`、`.trc`、临时文件、非 8 位日期前缀的文件。
- **不传 `-d`**：取日期前缀最大的一组。
- **传 `-d`**：取该日期的一组；远端无此日期 → 退出码 2（除非 `--send-empty`）。
- 正在写入的当天文件按「取走瞬间的内容」快照处理，**不等待、不加锁**。
  若回传后大小与远端 `stat` 不一致，会打 `WARN` 但继续（dump 正在追加属于正常现象）。

---

## 八、目录与产出

```
/home/bservice/email/Dump_Diag_<yyyyMMdd>/
├── dump/20261213.log                      回传的原始日志
├── diag_dump_log_email_20261213.html      邮件正文（文件清单表格）
├── Dump_Diag_20261213.zip                 附件（日志打包；无 zip 时为 .tar.gz）
├── status.tsv                             结构化结果
└── log/Dump_Diag_20261213.log             编排日志（含 SMTP 完整输出段）
```

`status.tsv` 六列（TAB 分隔）：

| 文件 | 大小(B) | 行数 | 远端 mtime | MD5 | 状态 |
|---|---|---|---|---|---|
| `20261213.log` | 7392265 | 48213 | 1797146596 | `cc3d5e...` | `OK(md5)` |

状态取值：`OK`（回传成功待校验）、`OK(md5)`（校验通过）、`SCP_FAIL`（回传失败）、`MD5_FAIL`（校验不符）。

**邮件正文只含文件清单**（主机、IP、目录、采集日期、文件数、总大小、完整性、生成时间 + 明细表），
不做日志内容分析——要看内容请下载附件。

---

## 九、执行流程（9 步）

| # | 步骤 | 失败处理 |
|---|---|---|
| 1 | bash 自举（`sh`/POSIX 模式重入）+ PATH 补全 | — |
| 2 | 加载 `config.env`，取 `RECP_LIST`、SMTP 参数 | 发信场景下缺失即退出 2 |
| 3 | 参数校验 + `/tmp/diag_dump_log.lock` 防并发 + 建目录 | 锁占用退出 2 |
| 4 | ssh 连通性；远端 `hostname -s` 与 `pr-db-smc-b` 比对 | 不通退出 2；名字不符仅 WARN |
| 5 | 远端列举 `*.log`（输出 `@@FILE` 结构化行） | 目录不可进退出 2 |
| 6 | 选日期 → 建任务目录 → 清空同名旧目录（旧日志归档到 `.prevlog/`） | 建目录失败退出 2 |
| 7 | `scp` 回传 + 大小比对 | 单文件失败记 `SCP_FAIL`，继续其余 |
| 8 | 远端 `md5sum` ↔ 本地 `md5sum` 比对 | 不符记 `MD5_FAIL`；远端无 md5sum 则降级为大小比对 |
| 9 | 生成正文 → 打包 → 发信（重试）→ 清理超期目录 → 汇总 | 发信失败退出 3 |

---

## 十、容错设计（为什么比手敲 scp 可靠）

1. **远端通道走 base64 摆渡**
   DB 节点 `omm` 的登录 shell 是 **tcsh**，直接 `ssh host "bash 语法"` 会被 tcsh 抛错。
   脚本把本地 bash 代码 base64 编码后，远端用 `base64 -d | bash -s -- args` 执行，
   彻底规避 shell 方言与引号嵌套问题。

2. **ssh 输出按 marker 取，不按行号**
   sshd Banner、`Last login` 会插在输出前，脚本只认 `@@FILE` / `@@MD5` / `@@HOST` 前缀行。

3. **双向校验**
   回传后先比字节数，再比 MD5（远端算一次、本地算一次）。
   远端无 `md5sum` 时降级为大小比对，并在日志与正文里注明降级原因，不假装校验过。

4. **发信失败分类重试**
   仅对连接/传输类失败重试：`rc=2`（连不上）、`rc=3`（会话不走）、`rc=4`（收件人全被拒）。
   `rc=1` 参数/环境错误立即放弃——重试也不会成功。
   默认 5 次 × 300 秒，最坏占用 25 分钟（脚本串行，不影响其它任务）。

5. **拒绝发空邮件**
   正文文件缺失直接判失败，不发送；`--send-empty` 只用于「远端确实没有日志」这种业务级空结果。

6. **幂等**
   重跑默认清空同名目录后重建，附件与正文只对应本次采集；
   旧编排日志归档到 `/home/bservice/email/.prevlog/`，排障线索不丢。

---

## 十一、保留与清理

| 对象 | 策略 |
|---|---|
| 任务目录 `Dump_Diag_<yyyyMMdd>` | 保留 `KEEP_DAYS` 天（默认 3），更早的自动删除 |
| `.prevlog/*.log`（历次编排日志） | 同样按 `KEEP_DAYS` 清理 |
| 远端 `/opt/dump/log` | **永不清理**，脚本不碰 |

命名严格匹配 `Dump_Diag_[0-9]{8}` 才允许删除，手工建的相近目录不会被误删；
当前任务目录有二次保护，绝不自删。

---

## 十二、退出码

| 码 | 含义 |
|---|---|
| `0` | 全部成功 |
| `1` | 有文件回传失败或 MD5 不符（邮件已发出，正文里标红对应行） |
| `2` | 前置检查失败 / 无匹配文件 / 日期不存在 / 锁占用 |
| `3` | 邮件发送失败（日志与附件已保留，可手工补发） |

> 发信子流程内部还有一个 `90`（切到 `smtp_send_mail.sh` 目录失败），
> 它不会直接暴露给调用方，最终统一按 `3` 返回。

**补发方法**（rc=3 时不必重新采集）：

```bash
cd /home/bservice/scripts
EMAIL_TITLE="A7 ZAIN CRM DUMP LOG 20261213 @pr-db-smc-b" \
EMAIL_CONTENT=/home/bservice/email/Dump_Diag_20261213/diag_dump_log_email_20261213.html \
EMAIL_ATTACHMENT=/home/bservice/email/Dump_Diag_20261213/Dump_Diag_20261213.zip \
EMAIL_LOGPATH=/home/bservice/email/Dump_Diag_20261213/log \
RECP_TO="weberwei1983@163.com" \
sh ./smtp_send_mail.sh
```

---

## 十三、crontab（可选，当前未配置）

如需定时，在 `bservice` 的 crontab 加一行即可：

```bash
# 每天 07:20 取当天最新 dump 日志并发送（不要漏掉日志重定向）
20 7 * * * cd /home/bservice/scripts && ./diag_dump_log.sh >> /home/bservice/email/diag_dump_log.cron.log 2>&1
```

注意事项：

- cron 的 `PATH` 极简，脚本内部已补 `/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`；
- cron 下**不会**读 `.bashrc`，若互信依赖 `SSH_AUTH_SOCK`（agent），cron 里会失效——
  本方案用的是密钥免密（`BatchMode=yes`），不受影响；
- 建议先在 crontab 用 `-n` 跑一次确认环境，再改成正式模式。

---

## 十四、排错对照表（都是实际踩过的）

| 现象 | 原因 | 处理 |
|---|---|---|
| `bad interpreter: /bin/bash^M` | 脚本是 CRLF | `sed -i 's/\r$//' diag_dump_log.sh`，复检 `tr -cd '\r' | wc -c` = 0 |
| `ssh 互信不通：omm@10.11.139.121` | 未配公钥 | `ssh-copy-id omm@10.11.139.121` |
| `远端目录不可进入` | 路径错 / `omm` 无读权限 | 手工 `ssh omm@... ls -l /opt/dump/log` 核对 |
| `无可用日志文件，终止` | 目录里没有 `yyyyMMdd.log` | 加 `--send-empty` 只发通知，或确认远端是否真没产生日志 |
| `指定日期 ... 不存在（可用：...）` | `-d` 写错或该日无日志 | 按提示的可用日期重取；不带 `-d` 自动取最大 |
| `-t 参数已移除` | 照搬了 WSR 的 `-t` | 改用 `-d yyyyMMdd` |
| `已有另一个实例在运行` | 锁未释放（上一次被强杀） | `rm -rf /tmp/diag_dump_log.lock`（超 2 小时的锁会自动清） |
| `远端无 md5sum，已按文件大小比对` | 远端缺 `md5sum` | 非故障，看字节数一致即可；需要强校验就在远端装 `coreutils` |
| `MD5 不符` | 回传中文件被追加，或网络截断 | 重跑一次；连续不符则查链路 |
| `附件接近 10MB 上限` | 单日 dump 过大 | 用 `-d` 分日期取，或人工从远端下载 |
| `未安装 zip，回退 tar.gz` | 85 无 `zip` | 非故障；要 zip 就 `yum install -y zip` |
| 邮件 `rc=4 全部收件人被拒` | 中继未授权 / 灰名单 | 脚本会自动重试；持续失败查 SMTP 中继白名单 |
| `正文文件缺失，拒绝发送` | 采集阶段已失败 | 先看编排日志前面报什么错 |

---

## 十五、与 generateWSRReport.sh 的关系（改脚本前必看）

两者**结构同源**，但**互不依赖**：

| 项 | generateWSRReport.sh | diag_dump_log.sh |
|---|---|---|
| 取数目标 | 5 个 DB 实例（csa/com/his/plt/smc） | 单一节点 pr-db-smc-b 的 dump 目录 |
| 认证通道 | `ssh omm@<DB_IP>` + `bash -lc` | `ssh omm@10.11.139.121` + base64 摆渡 |
| 任务目录 | `A7_Zain_CRM_WSR_Report_<日期>00` | `Dump_Diag_<日期>` |
| 共用件 | `config.env`（收件人/SMTP）、`smtp_send_mail.sh` | 同左 |
| 发信重试逻辑 | 三段（`smtp_send_once` / `mail_retryable` / `probe_smtp_port`） | **逐字照搬**，改一处要同步另一处 |
| 锁文件 | `/tmp/generateWSRReport.lock` | `/tmp/diag_dump_log.lock` |

改动 `smtp_send_mail.sh` 或 `config.env` 会影响这两个脚本，务必一起验证。

---

## 附：常用命令速查

```bash
cd /home/bservice/scripts

./diag_dump_log.sh -h                    # 帮助
./diag_dump_log.sh -n                    # 干跑
./diag_dump_log.sh -m                    # 只采集不发信
./diag_dump_log.sh                       # 完整流程（自动最大日期）
./diag_dump_log.sh -d 20261213           # 指定日期
./diag_dump_log.sh -d 20261213 -r "a@x.com;b@y.com"   # 临时换收件人
./diag_dump_log.sh -k 7                  # 保留 7 天
./diag_dump_log.sh --mail-retry 0        # 交互调试时不重试

# 看本轮结果
tail -40 /home/bservice/email/Dump_Diag_<日期>/log/Dump_Diag_<日期>.log
cat /home/bservice/email/Dump_Diag_<日期>/status.tsv
```

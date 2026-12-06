# reset_os_pwd_expiry.sh 使用说明

> 版本：v1.3.1 · 2026-11-29
> 适用环境：A7 Zain CRM PR（`pr-k8s01` / 10.11.139.85，bservice 用户）
> 脚本位置：`/home/bservice/scripts/reset_os_pwd_expiry.sh`

---

## 1. 这个脚本干什么

批量处理网管 **`OS User Password Expires`** 告警（Alarm ID **60210003**）。

做法只有一件事：

```bash
sudo chage -d <今天> <账号>
```

把 **`/etc/shadow` 第 3 字段（上次改密日期）改成今天**，让密码有效期计时器重新开始计数。

| 动 | 不动 |
|---|---|
| `/etc/shadow` 第 3 字段（last change） | 密码哈希（第 2 字段） |
| 到期日 = 今天 + max（如 365 天） | `-M` / `-m` / `-W` / `-I` 策略字段 |
| | `/etc/login.defs`、`/etc/pam.d/*`、`pwquality.conf` |
| | 账号锁定状态 |

**明确不会做**：`chage -d 0`、`passwd -e`。这两个是「强制下次登录改密」，会打断服务账号的 expect/cron/SFTP 调用。脚本里只有一条写路径，位置在远端执行体 `ERR="$($SUDO chage -d "$TODAY" "$U" 2>&1)"`。

### 数据来源

从 `CurrentAlarms20261129145718617_major.xlsx` 的 `Location Info` 列解析，格式固定三段：

```
Hostname=CSApp-pr-k8s02, Host Ip=10.11.144.86, User=omcsftp
```

筛选结果：**41 台主机 / 124 组「主机+账号」**，账号只有 4 个 —— `omcsftp`、`sysomc`、`uniagent`（各 41 次）和 `cservice`（仅 `CSApp-pr-k8m01` 一台有）。

清单硬编码在脚本里，不联网、不读 Excel。要改范围只能改脚本内的 `INVENTORY` 段。

---

## 2. 环境前提（A7 PR 特有，别照搬到别的环境）

本环境有三条硬约束，脚本是按这三条设计的：

### 2.1 root 远程登录被禁

`ssh root@10.11.144.x` → **Permission denied**。唯一可用链路：

```
pr-k8s01 bservice  --ssh(密码)-->  目标机 bservice  --sudo -n-->  root
```

所以脚本 `SSH_USER` 默认 `bservice`，远端所有需 root 的动作（读 shadow、执行 chage）统一加 `sudo -n` 前缀。如果登录账号本身就是 root，会自动不加 sudo。

**这意味着：目标机的 bservice 必须配了 NOPASSWD sudo。** 没配的节点会整台报 `提权失败：bservice 无法免密 sudo`。目前已知例外见第 8 节。

### 2.2 一律用 IP 连通，不用主机名

本环境主机名解析不可靠。脚本全程 `ssh bservice@<Host Ip>`，不做任何 DNS 解析。

清单里的主机名带 `CSApp-` 前缀，实机 hostname 是 `pr-xxx`（不带前缀）。v1.3.1 起两者做归一化比对（去前缀 + 忽略大小写），只有真正指错机器才告警。

### 2.3 内置默认口令

`bservice` 默认口令已内置在脚本 `DEFAULT_SSH_PASS`。取值优先级：

```
OS_PWD  >  DISK_PASS  >  -p 参数  >  内置默认值
```

用内置默认值时终端会明确提示。**长期使用建议 `export OS_PWD` 覆盖，并把脚本里的默认值删掉**（见第 10 节）。

---

## 3. 三种模式

| 模式 | 参数 | 对系统做什么 | 用途 |
|---|---|---|---|
| **巡检** | `--status` | **纯只读**，只读 `/etc/shadow` | 一眼看全 124 个账号还剩几天 |
| **探活** | `--probe` | **纯只读**，只跑 `id` / `sudo true` / 读 shadow 权限 | 排查「为什么连不上 / 提不了权」 |
| **预演** | 无参数（默认 dry-run） | 只读 | 看会改什么、改前改后是什么值 |
| **重置** | `--apply` | **写** `/etc/shadow` 第 3 字段 | 真正执行 |

`--status` 优先级高于 `--apply`：即使两个都给，也强制只读，不会写系统。

---

## 4. 快速上手（推荐顺序，别跳步）

```bash
cd /home/bservice

# ① 探活：只验 ssh + sudo，不读不写任何账号
bash ./scripts/reset_os_pwd_expiry.sh --probe --host CSApp-pr-web01

# ② 巡检：看全量现状，确认 124 个账号到底什么情况
bash ./scripts/reset_os_pwd_expiry.sh --status

# ③ 预演：单机 dry-run，核对数值与 chage -l 是否一致
bash ./scripts/reset_os_pwd_expiry.sh --host CSApp-pr-web01

# ④ 单机试跑：真改一台，回网管确认告警在 5~15 分钟内清除
bash ./scripts/reset_os_pwd_expiry.sh --host CSApp-pr-web01 --apply

# ⑤ 全量
bash ./scripts/reset_os_pwd_expiry.sh --apply
```

> **用 `bash` 调用，不要用 `sh`。**
> RHEL 的 `/bin/sh` 是 bash 的 POSIX 模式，v1.3.1 已加守卫自动重入 bash，但少一层转换少一个变量。

---

## 5. 参数速查

| 参数 | 说明 |
|---|---|
| `--status` | 只读巡检全量有效期（别名 `--report` / `--audit`） |
| `--probe` | 只验 ssh 认证 + sudo 提权 |
| `--apply` | 实际执行 chage；**不加就是 dry-run** |
| `--host <名/IP>` | 只处理指定主机，可重复或逗号分隔 |
| `--user <账号>` | 只处理指定账号（必须在白名单内） |
| `--list` | 只打印清单（41 台 / 124 组）后退出 |
| `-p <口令>` | 登录口令；**不建议**，会进 history |
| `--ssh-user <账号>` | 远端登录账号，默认 `bservice` |
| `--log-dir <目录>` | 日志目录，默认 `/var/tmp/os_pwd_reset_<时间戳>` |
| `--conn-timeout <秒>` | ssh TCP 连接超时，默认 10 |
| `--auth-timeout <秒>` | 等密码提示的超时，默认 20 |
| `--timeout <秒>` | 认证后远端执行超时，默认 120 |
| `--fail-fast <n>` | 连续失败 n 台即中止，默认 3；`0` = 不中止 |
| `--no-tcp-check` | 跳过前置 TCP 22 探测 |
| `-h` / `--help` | 帮助 |

### 口令怎么传

```bash
# 推荐：环境变量
export OS_PWD='xxxxxx'

# 也可以：复用已有的巡检口令变量
export DISK_PASS='xxxxxx'

# 不推荐：命令行（会进 history 和 ps）
bash ./scripts/... -p 'xxxxxx'
```

口令含 `!` `@` 等字符，命令行传参**必须用单引号**，否则交互式 bash 的 history 展开会直接报错。

---

## 6. 输出怎么看

### 6.1 `--status` 巡检表

```
  HOST                 IP              USER      LAST-CHG   EXPIRES     DAYS  STATE
  CSApp-pr-web01       10.11.144.70    omcsftp   2025-12-04 2026-12-04     5  告警窗内  ← 需重置
  CSApp-pr-web01       10.11.144.70    sysomc    2025-12-04 2026-12-04     5  告警窗内  ← 需重置
  CSApp-pr-k8m01       10.11.144.80    cservice  2026-09-06 2026-12-05     6  告警窗内  ← 需重置
```

- `LAST-CHG` = shadow 第 3 字段换算的日期
- `EXPIRES` = `LAST-CHG + 最大有效期(max)`
- `DAYS` = 剩余天数，**负数代表已经过期**
- `STATE` = 分档结论

### 6.2 状态分档

| STATE | 判定条件 | 含义 / 动作 |
|---|---|---|
| `已过期 ← 立即处理` | 剩余 < 0 | 账号已进入过期态，`inactive` 天数后会被锁号 |
| `告警窗内 ← 需重置` | 剩余 ≤ 告警天数（默认 7） | **就是 60210003 告警的来源**，跑 `--apply` |
| `30天内到期` | 8 ~ 30 天 | 可提前安排 |
| `正常` | > 30 天 | 无需动作 |
| `无有效期策略(never)` | max ≤ 0 | 永不过期 |
| `上次改密未设置(0)` | last = 0 | 强制下次登录改密 |
| `账号不存在` | 目标机无此账号 | 清单与实机不符 |
| `无 shadow 记录` | 账号由 LDAP/SSSD 接管 | chage 无法处理，需走目录服务 |

### 6.3 产物文件

都在 `--log-dir` 下，默认 `/var/tmp/os_pwd_reset_<时间戳>/`：

| 文件 | 内容 |
|---|---|
| `reset.log` | 全流程日志 |
| `status.psv` | `--status` 明细，11 列：host / ip / user / state / last_change / expires / days_left / max_days / min_days / inactive / note |
| `result.psv` | `--apply` / dry-run 明细：重置前后 `last_change` 与 `expires`，**可直接当审计凭据** |
| `raw_<host>.log` | 失败时的原始 ssh 会话，排查用 |

---

## 7. 现场实测结果（2026-11-29）

`--status` 全量跑完：

```
采集范围: 主机 40 台（成功 40 / 失败 1）/ 账号 121 个
  告警窗内  ← 需重置：115 个
  正常：6 个
需要处理: 115 个
```

数字自洽：124 组 − 3（失败主机 k8s20 的 3 个账号）= 121；其中 6 个「正常」是 `pr-web01` / `pr-web02` 已先做过 `--apply`，`2026-11-29 → 2027-11-29`，剩 365 天 —— 这同时验证了「到期日 = 今天 + max」的口径正确。

**唯一失败节点：`CSApp-pr-k8s20`（10.11.144.104）**，报 `提权失败：bservice 无法免密 sudo（sudo: a password is required）`。

处理方式二选一：

```bash
# 方案 A（推荐）：给该节点补 NOPASSWD sudo，然后重跑
#   在 10.11.144.104 上以 root 执行：
echo 'bservice ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/bservice
chmod 440 /etc/sudoers.d/bservice
visudo -c          # 必须校验，写错会锁死 sudo

# 方案 B：人工登上去改
ssh bservice@10.11.144.104
sudo chage -d 2026-11-29 omcsftp
sudo chage -d 2026-11-29 sysomc
sudo chage -d 2026-11-29 uniagent
```

---

## 8. 常见问题

### Q1：满屏 `远端 hostname=pr-xxx 与清单对不上`

v1.3.0 及以前会这样，因为清单写 `CSApp-pr-xxx`、实机是 `pr-xxx`。**v1.3.1 已修**（去前缀 + 忽略大小写比对）。看到这条说明真的指错机器了 —— 但动作仍按 IP 走，不会改错。

### Q2：`提权失败：bservice 无法免密 sudo`

该节点没配 NOPASSWD。见第 7 节方案 A / B。

### Q3：`账号不存在`

清单与实机不符。可能是账号还没建，或名字对不上。先 `--host <该机>` + `--status` 单独确认，再决定是补账号还是从清单剔除。

### Q4：`无 shadow 记录（可能由 LDAP/SSSD 接管）`

账号不在本地 `/etc/shadow`，`chage` 管不了。需要到目录服务侧改密码策略。

### Q5：`已过期` 的账号，`chage -d` 能救回来吗

`chage -d 今天` 能把密码有效期计时器重置，但 **`Account expires`（shadow 第 8 字段）已过期的话救不回来**，那是账号级过期，需要 `usermod -E ''`。脚本遇到这类只告警、不擅自处理。

另外 `inactive`（第 7 字段，本环境 30 天）意味着密码过期后还有 30 天缓冲才锁号，锁了要 `usermod -U` 解锁，成本更高 —— 所以别拖到过期。

### Q6：跑完告警没消

`chage -d` 只改 OS 侧，网管要等**下一个采集周期（通常 5~15 分钟）**重新评估才会清告警。若采集侧有缓存，需手动确认/清除该 124 条告警（责任人 `wangjainye`）。

### Q7：`ssh 认证失败`

`bservice` 口令错了，或该节点 sshd 限制了这个账号。看日志里的「服务端回显」，那里是服务器的原话。

### Q8：`未出现可识别的密码提示`

服务器的认证交互不是标准 `Password:` 提示。日志会带出服务端原始回显，把它发出来才能定位。

### Q9：`TCP 22 不可达`

网络层问题，跟密码无关。别再去改口令，去查防火墙/路由。

---

## 9. 退出码

| 码 | 含义 |
|---|---|
| `0` | 全部成功（或无需处理） |
| `1` | 有主机失败、有账号处理失败，或被执行中止 |

失败计数与明细会写在 `reset.log` / `result.psv` / `status.psv` 里，可接 cron 告警。

---

## 10. 已知限制（务必知情）

### 10.1 只消警，不治根

`sysomc` / `omcsftp` / `uniagent` 是网管侧管理的 agent 账号，密码策略在网管那边。`chage -d` 让 OS 侧计时器归零，告警会清；但**密码没换，`max=365` 到期那天同一个账号还会再报一次**。

真正的解法是让网管侧把密码轮换做起来。这条建议要转给责任人，别让「每月手工擦一次」变成常态。

### 10.2 口令明文内嵌

`DEFAULT_SSH_PASS` 写在脚本里，任何能读该文件的人都能拿到 bservice 口令。跑完全量后建议：

```bash
# 1) 删掉脚本里的默认值
sed -i "s/^readonly DEFAULT_SSH_PASS=.*/readonly DEFAULT_SSH_PASS=''/" ./scripts/reset_os_pwd_expiry.sh
# 2) 改用环境变量
echo "export OS_PWD='xxxxxx'" >> ~/.bashrc
# 3) 收紧权限
chmod 700 ./scripts/reset_os_pwd_expiry.sh
```

### 10.3 清单是静态的

新增主机 / 账号变更，必须手工改脚本里的 `INVENTORY`。白名单从清单自动推导，**清单外的账号一律拒绝处理**（防手滑）。

### 10.4 不支持 LDAP/SSSD 账号

只处理本地 `/etc/shadow` 记录。目录服务账号会明确报 `无 shadow 记录`，不会被静默跳过。

### 10.5 全量耗时

41 台顺序执行，每台约 2~3 秒（ssh 握手 + sudo + 读 shadow），全量约 **2 分钟**。`--status` 同量级。别放在超时很短的管道或 cron 里。

---

## 11. 变更记录

| 版本 | 日期 | 变更 |
|---|---|---|
| v1.0.0 | 11-29 | 首版：expect + root 密码直连 |
| v1.1.0 | 11-29 | 重写传输层：base64 内联投递（不再占用 ssh stdin）、`match_max`、分级超时、失败保留原始会话、前置 TCP 探测、fail-fast |
| v1.2.0 | 11-29 | 改为 bservice 登录 + `sudo -n` 提权（root 直连被禁） |
| v1.2.1 | 11-29 | 内置 bservice 默认口令；ssh 加 `-t`；`\r` 清理；提权失败单独归类 |
| v1.2.2 | 11-29 | 修 `sh` 调用下的语法错误：守卫加判 POSIX 模式，删除进程替换 `<(...)` |
| v1.3.0 | 11-29 | 新增 `--status` 只读巡检（表 + `status.psv` + 汇总） |
| **v1.3.1** | **11-29** | hostname 比对归一化（去 `CSApp-` 前缀 + 忽略大小写），消除满屏误告警 |

---

## 12. 一页备忘

```bash
export OS_PWD='REPLACE_ME'                                  # 或删掉脚本内默认值后必须加这行

bash ./scripts/reset_os_pwd_expiry.sh --status               # 看现状（只读，约 2 分钟）
bash ./scripts/reset_os_pwd_expiry.sh --host CSApp-pr-k8s20 --status   # 单台确认
bash ./scripts/reset_os_pwd_expiry.sh --host CSApp-pr-k8s20 --apply    # 单台试跑
bash ./scripts/reset_os_pwd_expiry.sh --apply                # 全量重置（约 2 分钟）

# 跑完：等 5~15 分钟回网管看 60210003 是否清空
# 留证：/var/tmp/os_pwd_reset_<时间戳>/result.psv
```

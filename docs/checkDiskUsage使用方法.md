# checkDiskUsage.sh 使用方法

> 批量节点磁盘使用率巡检脚本 —— **expect 密码登录**模式。
> 脚本运行在跳板机/执行机上，按 `NODE_LIST` 顺序逐台登录目标节点执行 `df -P`，仅把超阈值分区输出到控制台，完整原始数据落日志。

---

## 1. 适用场景与工作原理

| 项 | 说明 |
|---|---|
| 巡检对象 | 生产环境 41 个节点（web / ignite / k8s-master / k8s-node / k8s-proxy / db），清单内置于脚本 |
| 执行位置 | 任意能访问目标网段的 Linux 机器（跳板机、`pr-k8s01` 等） |
| 本机依赖 | `bash`、`expect`、`ssh`、常用文本工具（`awk/grep/tail`） |
| 目标机依赖 | 仅需 `df`（普通用户即可，**不需要 sudo**） |
| 认证方式 | 交互式密码认证，全节点共用一套账号（`-u/-p` 传入） |

执行链路：

```
执行机                              目标节点 (IP:22)
  │  ① expect spawn ssh                  │
  ├─────────────────────────────────────►│
  │  ② 捕获 "password:" 提示              │
  │  ③ send 密码（环境变量下传）           │
  ├─────────────────────────────────────►│
  │  ④ sh -c 'df -P | grep -v …;          │
  │           echo __DSK_END__'           │
  │◄─────────────────────────────────────┤
  │  ⑤ 按标记截取输出（match_max = 4 MB）  │
  │  ⑥ 本地二次过滤 → awk 比对阈值        │
  │  ⑦ 原始数据追加到日志文件              │
  └─ 循环下一台
```

> **为什么用 expect 而不是免密 ssh**：目标环境未做 ssh 互信，且账号密码统一管理；expect 可在不落盘私钥的前提下完成登录。密码通过环境变量传给 expect 子进程，**不会出现在 expect / ssh 的进程命令行中**。
>
> **为什么远端用 `sh -c` 包裹**：目标账号登录 shell 可能是 csh/tcsh，`$?` 在 csh 中不合法，会让命令后半段直接报错；统一交给 `sh` 执行可屏蔽登录 shell 差异（现场实测为 bash，但该加固对混合环境同样有效）。
>
> **为什么远端先过滤**：k8s 节点的 Pod `shm` 挂载会把 `df` 输出撑到数百 KB、单行数百字符，足以撑爆 expect 的默认匹配缓冲，造成数据与结束标记丢失。详见 6.3。

---

## 2. 前置条件

1. **本机安装 expect**（必须，缺失时脚本直接退出）

   ```bash
   command -v expect || yum install -y expect      # CentOS / RHEL
   # Debian / Ubuntu: apt-get install -y expect
   ```

2. **网络可达**：执行机能访问 10.11.144.0/24 各节点 22 端口

   ```bash
   timeout 3 bash -c 'cat < /dev/null > /dev/tcp/10.11.144.70/22' && echo ok
   ```

3. **账号权限**：该账号能在目标机执行 `df -P`（普通账号即可），密码中若含 `$`、`!`、`*` 等，**命令行传参时务必用单引号包裹**

4. **必须用 bash 运行**（脚本含数组等 bash 特性）

   ```bash
   ./checkDiskUsage.sh -u root -p 'xxx'     # 有执行权限时
   bash checkDiskUsage.sh -u root -p 'xxx'  # 或无执行权限时显式指定
   ```

   > 万一误用 `sh checkDiskUsage.sh` 调用，脚本会**自动 exec 到 bash** 重新执行，不会因解释器差异报语法错误；若目标机无 bash 则明确报错退出。

---

## 3. 快速开始

```bash
# 最常用：默认阈值 80%，超时 15s，端口 22
./checkDiskUsage.sh -u root -p 'REPLACE_ME'

# 临时放宽阈值 + 缩短超时
./checkDiskUsage.sh -u root -p 'REPLACE_ME' -T 85 -t 10

# 非标准 SSH 端口
./checkDiskUsage.sh -u ops -p 'Xyz@2026' -P 2222

# 查看帮助
./checkDiskUsage.sh -h
```

控制台只输出告警行和汇总，全部结果在日志里：

```
===== 磁盘检查开始时间：2026-11-15 17:02:11，登录用户：root，Alarm Threshold：80% =====
===== 登录方式：expect 密码认证，单节点超时：15s =====
 !!!DiskThresholdAlarm｜Node：pr-k8s01(10.11.144.85)｜Filesystem：/dev/mapper/vg-root｜Mount：/｜Usage：86%
>>> 节点 pr-db-plt-b(10.11.144.118) 检查失败（exit=3，登录超时（15s），标记：TIMEOUT_15s），已跳过
>>> 节点 pr-web01(10.11.144.70) 检查失败（exit=2，认证失败，服务端提示：Permission denied, please try again.），已跳过

===== 磁盘检查结束时间：2026-11-15 17:03:02 =====
===== 汇总：节点总数 41 ｜ 成功 40 ｜ 失败 1 ｜ 超阈值告警 3 ｜ 日志 /tmp/checkDiskUsage_result.log_20261115170211 =====
----- 失败节点清单 -----
 - pr-db-plt-b(10.11.144.118)[登录超时（15s）]
```

---

## 4. 参数说明

### 4.1 命令行选项

| 选项 | 含义 | 默认值 | 备注 |
|---|---|---|---|
| `-u <用户名>` | 登录用户名（全节点共用） | 环境变量 `DISK_USER` | 未提供任一来源则报错退出 |
| `-p <密码>` | 登录密码 | 环境变量 `DISK_PASS` | 含特殊字符请用单引号 |
| `-T <阈值>` | 磁盘使用率告警阈值（%） | `80` | 整数，取值 0–100；判定条件为 **大于** 阈值。被 `generateServerCheck.sh` 调用时按 `config.env` 的 `WARN_THRESHOLD` 传值（当前 85），本脚本自身默认仍是 80 |
| `-t <秒>` | 单节点登录超时 | `15` | 同时作用于 `ConnectTimeout` 与 expect 超时 |
| `-P <端口>` | SSH 端口 | `22` | |
| `-v` | 调试模式 | 关闭 | 记录完整 expect 会话到 `/tmp/checkDiskUsage_debug_<时间戳>.log`，登录失败时优先使用 |
| `-h` | 显示帮助 | — | |

### 4.2 环境变量

| 变量 | 作用 | 优先级 |
|---|---|---|
| `DISK_USER` | 登录用户名 | `-u` 高于环境变量 |
| `DISK_PASS` | 登录密码 | `-p` 高于环境变量 |

不想让密码落入 shell history 时，用环境变量方式：

```bash
export DISK_USER=root
read -rs DISK_PASS && export DISK_PASS     # 交互输入，不回显、不进 history
./checkDiskUsage.sh
unset DISK_PASS
```

---

## 5. 节点清单维护

清单在脚本 `NODE_LIST` 数组内，格式为 **「IP + 空格 + 主机名」**，主机名仅用于日志和告警展示：

```bash
NODE_LIST=(
"10.11.144.70 pr-web01"
"10.11.144.85 pr-k8s01"
"10.11.144.123 pr-db-his-a"
)
```

增删节点直接改这段数组即可，其余逻辑无需调整。当前清单 41 台：

| 分组 | 节点 |
|---|---|
| web | pr-web01–02 |
| ignite | pr-ignite01–03 |
| k8s-master | pr-k8m01–03 |
| k8s-node | pr-k8s01–20 |
| k8s-proxy | pr-k8p01–03 |
| db | pr-db-com-a/b、pr-db-csa-a/b、pr-db-plt-a/b、pr-db-smc-a/b、pr-db-his-a/b |

> 排障时若只想验证单台，临时把 `NODE_LIST` 收敛到该节点再执行，验证完恢复。

---

## 6. 输出说明

### 6.1 控制台

- 头部两行：开始时间 / 登录用户 / 阈值，以及登录方式与超时值
- 超阈值分区逐条输出，格式固定，便于 grep 与告警规则匹配：

  ```
   !!!DiskThresholdAlarm｜Node：<主机名>(<IP>)｜Filesystem：<文件系统>｜Mount：<挂载点>｜Usage：<百分比>
  ```

- 失败节点逐条输出，含退出码、中文原因判定与**服务端回显原文**（认证失败、连接异常、会话提前结束时均会带上远端返回的关键片段，便于一眼定位）
- 尾部汇总：节点总数 / 成功 / 失败 / 超阈值告警数 / 日志路径；有失败节点时追加失败清单

### 6.2 日志文件

路径：`/tmp/checkDiskUsage_result.log_<yyyyMMddHHmmSS>`（每次运行生成一份，内容与控制台同源，**额外包含每台节点的完整 df 输出**）。

```
----- Node: pr-k8s01(10.11.144.85) | 2026-11-15 17:02:31 -----
Filesystem               1024-blocks    Used Available Capacity Mounted on
/dev/mapper/vg-root        104857600 90000000  14857600      86% /
/dev/sdb1                 209715200  5000000 194715200       3% /data
 !!!DiskThresholdAlarm｜Node：pr-k8s01(10.11.144.85)｜Filesystem：/dev/mapper/vg-root｜Mount：/｜Usage：86%
```

脚本每次启动会自动清理 `/tmp` 下 **7 天前**的历史日志：

```bash
find /tmp -maxdepth 1 -name "checkDiskUsage_result.log_*" -mtime +7 -delete
```

### 6.3 过滤规则

以下虚拟/容器文件系统不计入巡检，采用**远端预过滤 + 本地二次过滤**双保险：

```
containerd | tmpfs | devtmpfs | loop | udev
```

> **为什么要在远端先过滤**：k8s 节点上每个 Pod 都有 `shm` 挂载，路径形如
> `/var/lib/kubelet/pods/<uuid>/volumes/kubernetes.io~projected/kube-api-access-xxxxx`，
> 单行可达数百字符、整机数百行。这类输出会撑爆 expect 的匹配缓冲（默认 `match_max` 仅 2000 字节），
> 导致表头、真实磁盘行乃至结束标记丢失——v5 之前表现为 `empty` / `EOF_BEFORE_DATA` 且只出现在 k8s 节点上。
> 现在远端先 `grep -v` 压缩到几 KB，同时把 `match_max` 提升到 4 MB 兜底。

若 k8s 节点上 `overlay` 挂载噪音较多，可在**两处**过滤表达式中同时追加 `overlay`
（expect 脚本内的 `grep -v -e` 与 Shell 侧的 `grep -vE`）。

---

## 7. 退出码

便于挂监控/告警规则，脚本退出码分两层。

**脚本级（`$?`）**

| 码 | 含义 | 触发条件 |
|---|---|---|
| `0` | 全部正常 | 无失败节点、无超阈值分区 |
| `1` | 有磁盘告警 | 至少一个分区超阈值 |
| `2` | 有节点失败 | 至少一台节点登录/采集失败 |

**采集级（节点失败原因，体现在日志与清单中）**

| 码 | 原因判定 | 常见成因 |
|---|---|---|
| `2` | 认证失败 | 账号或密码错误、账号被锁、服务端禁止密码认证 |
| `3` | 登录超时 | 网络抖动、sshd 响应慢、交互提示语与正则不匹配 |
| `4` | 网络不可达 / 连接被拒 | 主机下线、防火墙、端口错误、会话被中断 |
| `6` | 会话提前结束，未取到数据 | 输出过大撑爆匹配缓冲（v5 已修）、登录后被踢、`nologin`/`ForceCommand` |
| `5` | ~~远端 `df` 返回非零~~ | v5 起不再产生（标记不再携带 `$?`），保留位不参与判定 |

> v5 起，节点成败改由「**是否存在有效数据行**」判定：远端 `df` 报错时错误文本会随数据回传，
> 出现在日志与「原始输出」提示中，比依赖退出码更直观。

---

## 8. 典型场景

### 8.1 定时巡检（crontab）

```bash
# 每天 08:00 巡检，结果追加到专用日志
0 8 * * * /opt/scripts/checkDiskUsage.sh -u root -p 'REPLACE_ME' >> /var/log/disk_check.log 2>&1
```

> crontab 中明文密码会以 root 可读形式留存。更稳妥的做法是把凭据写入权限 600 的环境文件，再在 crontab 中 source：

```bash
# /etc/disk_check.env  (chmod 600, owner root)
export DISK_USER=root
export DISK_PASS='REPLACE_ME'

# crontab
0 8 * * * . /etc/disk_check.env && /opt/scripts/checkDiskUsage.sh >> /var/log/disk_check.log 2>&1
```

### 8.2 变更前后对比

```bash
./checkDiskUsage.sh -u root -p 'REPLACE_ME'; echo "rc=$?"
# 变更后重跑，直接 diff 两份日志的告警行
diff <(grep Alarm /tmp/checkDiskUsage_result.log_<变更前>) \
     <(grep Alarm /tmp/checkDiskUsage_result.log_<变更后>)
```

### 8.3 单节点排障

```bash
# 收敛清单到单台，加 -t 5 快速失败，观察具体失败原因
./checkDiskUsage.sh -u root -p 'REPLACE_ME' -t 5
```

若返回 `6`（EOF_BEFORE_DATA），多为目标机登录 shell 的启动脚本输出异常或非 bash/sh 环境，先手工 `ssh` 验证一次。

### 8.4 巡检结果统计

```bash
awk '/Alarm/{print $0}' /tmp/checkDiskUsage_result.log_<时间戳> | \
  sed -n 's/.*Node：\([^｜]*\)｜.*Mount：\([^｜]*\)｜Usage：\(.*\)/\1 \2 \3/p' | sort -k3 -r
```

---

## 9. 故障排查

| 现象 | 可能原因 | 处理 |
|---|---|---|
| `syntax error near unexpected token '<'` / `'(' unexpected` | 用 `sh`（POSIX/ksh/dash）调用，不支持进程替换或数组 | 改用 `bash checkDiskUsage.sh`；当前版本已内置自动切换 bash，若仍报错说明脚本被裁剪过 |
| `错误：本脚本依赖 bash…` | 目标机无 bash（极简容器/嵌入式） | 换到有 bash 的执行机，或安装 bash |
| `错误：未找到 expect 命令` | 本机未装 expect | `yum install -y expect` |
| `错误：必须通过 -u 指定用户名` | 漏传账号 | 补 `-u/-p`，或 `export DISK_USER/DISK_PASS` |
| `错误：参数 -x 缺少取值` | 选项后未跟值（如 `-p` 后为空） | 检查命令行 |
| 全部节点 `exit=2 认证失败` | ①密码错误（最常见）②账号被 faillock 锁定 ③目标禁用密码认证（`PasswordAuthentication no`）④`PermitRootLogin prohibit-password` ⑤PAM 要求 keyboard-interactive/双因素 | 先看失败行里的「服务端提示」原文（见下方对照表），再跑一次 `-v` 取完整会话 |
| 全部节点 `exit=3 登录超时` | 目标提示语非 `password:` 样式（改造过 sshd banner） | 调整 expect 内 `([Pp]assword|[Pp]assphrase).{0,20}:` 正则 |
| 个别节点 `exit=4` | 主机下线 / 防火墙 / 端口 | 用 `-P` 校正端口，或从清单摘除 |
| `exit=6 EOF_BEFORE_DATA` | ①**`df` 输出过大撑爆 expect 匹配缓冲**（v5 前的真实主因，只出现在 k8s 节点）②登录即被踢 / `nologin`、`/bin/false` shell ③`ForceCommand` 限制 | v5 已改为远端预过滤 + `match_max` 提升到 4 MB；失败行会带「服务端回显」，若其中是 df 数据中间片段而非报错，说明仍是缓冲问题，检查脚本是否为 v5 |
| 告警行显示错乱（如 `!!! Usage: 84%sholdAlarm｜Node：…`） | 数据行尾残留 `\r`（pty 输出为 `\r\n`），被终端当作回车把光标拉回行首覆盖打印 | v6 起在 expect 与 Shell 两侧清除 `\r`；升级脚本即可，不影响实际判定结果 |
| 告警值为空或分区缺失 | 目标 `df` 输出列数异常 | 手工执行 `df -P` 核对；脚本已跳过非数字容量行 |
| 日志中缺少某节点原始数据 | 该节点采集失败 | 查同次日志里的失败行与失败清单 |
| 首次连接卡住 | 目标指纹未记录 | 脚本已加 `StrictHostKeyChecking=no`，不应卡住；若仍卡，检查 sshd banner |

### 9.1 认证失败原文对照（`认证失败，服务端提示：…`）

失败行会把 ssh/sshd 的原始提示带回来，按原文即可判定方向：

| 服务端提示原文 | 含义 | 处理 |
|---|---|---|
| `Permission denied, please try again.` | 密码提示已出现、密码被拒 | **密码错误**；或账号已锁定（查 `faillock --user <账号>`）；先手工 `ssh` 核对密码 |
| `Permission denied (publickey).` | 服务端**未发密码提示**，只接受公钥 | sshd 设了 `PasswordAuthentication no`；改用允许密码的账号，或改走免密 |
| `Permission denied (publickey,password)` 且无 `please try again` | 密码尝试已被拒（`PermitRootLogin prohibit-password` 时常见） | root 禁密码登录；换普通账号或改 sshd 策略 |
| `Account locked due to N failed logins` / `Password expired` | 账号锁定 / 密码过期 | 解锁或改密后再跑 |
| `Connection closed by ...` 且提示 `keyboard-interactive` | 目标要求 PAM 交互式认证/双因素 | 本脚本的 password 分支不适用，需扩展 expect 分支 |
| 会话无报错直接结束（`exit=6`），回显含 `Event not found` / `Subscript out of range` / `$?: Undefined variable` | 目标账号登录 shell 是 **csh/tcsh**，`$?` 不被支持，标记命令未执行 | v4 起远端命令改为 `sh -c 'df -P; echo __DSK_END__$?'`，已规避；确认脚本为 v4 及以上 |
| `登录成功但无有效磁盘行（表头之外为空）` | ①远端 `df` 输出被缓冲截断，只剩尾部 tmpfs 行（v5 前的 k8s 节点典型表现）②命令被 alias/wrapper 拦截 ③该机所有挂载均属虚拟文件系统 | 手工 `ssh <账号>@<IP> 'sh -c "df -P | head -5"'` 复现；脚本会打印「原始输出」前 3 行辅助判断 |

手工验证命令（在跳板机上直接执行，绕过脚本）：

```bash
# ① 只走密码认证，看服务端到底给什么提示
ssh -v -o PubkeyAuthentication=no -o PreferredAuthentications=password \
    -o NumberOfPasswordPrompts=1 root@10.11.144.70 'echo LOGIN_OK'

# ② 换实际运维账号对比（例：bservice）
ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password \
    bservice@10.11.144.70 'df -P | head -3'

# ③ 若已能登上某台，查服务端策略
grep -Ei '^\s*(PermitRootLogin|PasswordAuthentication|UsePAM|AuthenticationMethods)' /etc/ssh/sshd_config
```

---

## 10. 安全注意事项

1. **密码暴露面**：`-p` 明文会出现在 shell history、脚本自身进程的 `ps` 输出，以及**共享终端/录屏/截图**中；expect 与 ssh 子进程命令行**不含**密码。生产环境建议改用环境变量或 600 权限的凭据文件，且首轮调试用的临时密码应在正式巡检前更换。
2. **主机指纹**：脚本使用 `StrictHostKeyChecking=no` + `UserKnownHostsFile=/dev/null`，不写 `known_hosts`，适合批量内网巡检，但**不具备抗中间人能力**；对安全等级高的环境应改为预置 `known_hosts` 并开启严格校验。
3. **日志内容**：日志含全部节点文件系统布局信息，默认落在 `/tmp`（任何用户可读），如需收紧可改 `LOG_PREFIX` 到受限目录并配合 `umask 077`。
4. **不改动目标机**：远端仅执行只读的 `df -P`，不写文件、不提权。

---

## 11. 与其他巡检脚本的关系

| 脚本 | 维度 | 登录方式 |
|---|---|---|
| `checkDiskUsage.sh` | 磁盘使用率 | expect 密码登录（本脚本） |
| `generateServerCheck.sh` | 磁盘巡检日报编排：调本脚本采集 → 出 HTML → 发邮件（详见 `generateServerCheck.sh使用.md`） | 调用本脚本 |
| `func_check_ldaps.sh` | LDAPS 服务可用性 | 本机直连，无需登录 |
| `diag_zengine_cpu.sh` | 数据库高 CPU 线程定位 | 目标机本机执行 |
| `export_ddl.sh` | 数据库 DDL 导出 | ssh 免密 + scp 回传 |

---

## 12. 修订记录

| 日期 | 变更 |
|---|---|
| 2026-11-15 v1 | ssh 免密登录改为 expect 密码登录；账号密码参数化（`-u/-p`）；阈值/超时/端口参数化；失败节点跳过并汇总；新增双层退出码 |
| 2026-11-15 v2 | 分区解析由 `while read` + 进程替换 `<(…)` 改为 `awk`，消除 bash 专属语法；脚本开头增加 bash 自检与自动 `exec bash`，修复 `sh` 调用时报 `syntax error near unexpected token '<'`；`echo -e` 改 `printf`；节点数校正为 41 台 |

---

| 2026-11-15 v3 | 认证失败行增加「服务端提示：…」原文回显；新增 `-v` 调试模式（完整 expect 会话落 `/tmp/checkDiskUsage_debug_*.log`，失败时同时打印完整 stderr）；文档增补 9.1 认证失败原文对照表 |

---

| 2026-11-15 v4 | 远端命令改用 `sh -c '…'` 包裹，修复 csh/tcsh 登录 shell 下 `$?` 语法报错导致的 `EOF_BEFORE_DATA`；所有失败分支（认证/连接/超时/EOF）统一回传服务端回显；空数据处理改为「除表头外无有效行」判定并打印原始输出前 3 行；调试日志按节点分节 |

---

| 2026-11-15 v5 | 修复 k8s 节点大面积 `empty` / `EOF_BEFORE_DATA`：根因为 `df -P` 输出（Pod shm 挂载，单行数百字符、整机数百行）超出 expect 默认 `match_max`(2000B)，导致数据与结束标记丢失。改为远端 `grep -v -e …` 预过滤 + `match_max` 提升至 4 MB；结束标记不再携带 `$?`（管道后无意义），成败由有效数据行判定；空数据提示改为「无有效磁盘行」 |

---

| 2026-11-15 v6 | 清除数据中的残留 `\r`（expect 与 Shell 双侧），修复告警行被终端回车覆盖导致的显示错乱；现场实测 41/41 节点全部采集成功 |

---

*文档与脚本版本同步：2026-11-15（expect 登录版 v6）。脚本行为变更后请同步更新本文第 4、6、7 节。*

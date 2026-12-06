# export_ddl.sh 使用方法

> GaussDB T 数据库 DDL 导出脚本 —— **SSH 远程导出 + scp 回传**模式。
> 脚本运行在跳板机/执行机上，本机**不需要**安装 zsql；实际导出在数据库服务器本机完成。

---

## 1. 适用场景与工作原理

| 项 | 说明 |
|---|---|
| 目标库 | GaussDB T（单机 / 主备），zsql 客户端 |
| 执行位置 | 任意能 ssh 到数据库服务器的 Linux 机器（如 `pr-k8s01`，用户 `bservice`） |
| 本机依赖 | `bash`、`ssh`、`scp`（无需 zsql） |
| 目标机依赖 | 可用 zsql（omm 登录 shell 的 PATH 中，或用 `ZSQL_REMOTE` 指定绝对路径） |

执行链路：

```
执行机                DB 节点 (omm@IP)                    数据库实例
  │  ①ssh 免密登录        │                                  │
  ├──────────────────────►│                                  │
  │  ②探测 zsql 绝对路径   │                                  │
  │  ③exp 命令(stdin)     │  ④zsql '/ as SYSDBA'             │
  │                      ├─────────────────────────────────►│
  │                      │  ⑤生成 /home/omm/export_ddl/<SCHEMA>
  │  ⑥scp 回传 + 字节比对  │                                  │
  │◄──────────────────────┤                                  │
  │  ⑦删除远端工作目录     │                                  │
  └──────────────────────►│                                  │
```

> **为什么不在执行机直连数据库**：GaussDB T 的 `SYS` 只允许本地登录（`GS-01000`），且执行机通常不装 zsql；因此统一改为 ssh 到 DB 节点、以 `/ as SYSDBA`（os 认证）执行，**不再需要数据库用户名和密码**。

---

## 2. 前置条件

1. **SSH 免密互信**（必须，脚本用 `BatchMode=yes`，不会等待输入密码）

   ```bash
   ssh-copy-id -p 22 omm@10.11.139.111
   # 验证必须无密码返回 ok
   ssh -o BatchMode=yes omm@10.11.139.111 'echo ok'
   ```

2. **目标机 zsql 可用**（在 omm 的登录 shell 中）

   ```bash
   ssh omm@10.11.139.111 "bash -lc 'command -v zsql'"
   # 期望输出 /opt/gaussdb/.../bin/zsql
   ```

3. 脚本本身可执行

   ```bash
   chmod +x export_ddl.sh
   ```

---

## 3. 快速开始

```bash
# 最常用：按别名映射导出全部资产域 schema
./export_ddl.sh com 10.11.139.111

# 指定 schema（多个用空格，整体加引号）
./export_ddl.sh com 10.11.139.111 "IBS_COM MTN_COM IBS_FLOWABLE"

# 指定本机保存目录
./export_ddl.sh smc 10.11.139.120 -o /home/bservice/export_ddl/smc

# 保留目标机工作目录（默认会删）
./export_ddl.sh csa 10.11.139.114 --keep-remote

# 已在数据库服务器上运行时，跳过 ssh
./export_ddl.sh com 10.11.139.111 --local
```

执行成功后，本机得到：

```
<本机目录>/
├── IBS_COM               # 该 schema 的可读 DDL（TXT）
├── IBS_COM.log           # zsql EXP 日志（有则回传）
├── MTN_COM
├── MTN_COM.log
├── _objcount.txt         # 字典基线（TABLE/INDEX/VIEW 数量，用于对账）
├── _summary.txt          # 汇总摘要
└── _run.log              # 脚本运行日志（含每步时间戳）
```

---

## 4. 参数说明

### 4.1 位置参数（最多 3 个）

| 位置 | 名称 | 必填 | 说明 |
|---|---|---|---|
| 1 | 别名 | 是 | 资产域标识，如 `com`/`csa`/`platform`/`smc`/`order`；未登记的别名触发 schema 自动发现 |
| 2 | 数据库 IP | 是 | DB 节点 IP 或主机名，**不要带端口**（端口用 `-p`） |
| 3 | schema 列表 | 否 | 空格分隔，整体加引号；省略时按别名映射，未知别名则自动发现 |

> 与旧版差异：**不再有第 4/5 位用户名与密码**。若沿用旧命令会提示「多余位置参数」并给出正确写法。

### 4.2 选项

| 选项 | 说明 | 默认 |
|---|---|---|
| `-o, --outdir <目录>` | 本机保存目录（支持相对路径） | `$BASE/export_ddl<yyyyMMddHH24MISS>` |
| `-k, --keep` | 本机目录已存在时保留原内容，不清空 | 关闭（导出成功后清空重建） |
| `-u, --ssh-user <用户>` | ssh 登录用户 | `omm` |
| `-p, --ssh-port <端口>` | ssh 端口 | `22` |
| `--remote-dir <目录>` | 目标机工作目录（绝对路径） | `/home/omm/export_ddl` |
| `--keep-remote` | 回传后保留目标机工作目录 | 关闭（**默认删除**） |
| `--local` | 本机即数据库服务器，直接在本地执行 zsql | 关闭 |
| `-h, --help` | 显示帮助 | — |

### 4.3 环境变量

| 变量 | 说明 | 默认 |
|---|---|---|
| `BASE` | 本机保存根目录 | 脚本所在目录 |
| `OUTDIR` | 等同 `-o`（命令行优先） | 空 |
| `SSH_USER` | ssh 用户 | `omm` |
| `SSH_PORT` | ssh 端口 | `22` |
| `REMOTE_DIR` | 目标机工作目录 | `/home/omm/export_ddl` |
| `ZSQL_REMOTE` | 目标机 zsql（命令名或绝对路径） | `zsql` |
| `DB_LOGIN` | zsql 登录串 | `/ as SYSDBA` |
| `DDL_STANDBY_HOSTS` | 追加的备用目标机（空格分隔），按序在主 host 之后尝试 | 空 |
| `DDL_DEBUG` | `1` = 打印登录自测的原始输出 | 空 |

### 4.4 目标节点选择：候选链 + 自动切换

脚本不再"连不上就退"，而是按候选链逐个做**三连检**，第一个三项全过的胜出：

```
ssh 互信  →  zsql 存在  →  登录自测（SELECT 1 FROM sys_dummy）
```

任一环节失败 → 记一条 WARN，自动换下一个候选；全部失败才退出（保持原退出码语义：`2` 环境不通 / `3` 登录自测失败）。

候选链构成：

| 输入 | 候选链 |
|---|---|
| `plt 10.11.139.117`（a 节点） | `pr-db-plt-b` → `10.11.139.118` → `10.11.139.117` |
| `plt pr-db-plt-a` | `pr-db-plt-b` → `10.11.139.118` → `pr-db-plt-a` |
| `plt 10.11.139.118`（已经是 b） | `10.11.139.118`（不重复插入） |
| 其他库（`com`/`smc`/`his`/`csa`） | 只用你传入的那一个，行为不变 |

> **为什么 plt 固定优先 b**：`pr-db-plt-a` 是备节点，不开放本地 `sysdba` 应急连接，
> 探活必报 `GS-00332 ... uds_emerg.server, errno:111`。与其每轮撞一次墙，不如直接把 b 排最前。
> 注意：**a 的 ssh 是通的**，只按"ssh 能不能登"选节点会误判——所以判据必须包含"登录自测"。

---

## 5. 目录规则与安全护栏

### 5.1 本机目录（`-o` / `OUTDIR` / 默认）

- 未指定时：`$BASE/export_ddl<yyyyMMddHH24MISS>`，每次运行独立时间戳目录
- 不存在 → 自动 `mkdir -p`
- 已存在 → **导出成功后才**清空重建（若 ssh/导出失败，旧数据不受影响）；`-k/--keep` 跳过清空
- 拒绝清理：`/`、`$HOME`、脚本目录、`$BASE` 本身、层级 < 2 的浅路径（如 `/tmp`、`/data`）

### 5.2 目标机目录（`--remote-dir` / `REMOTE_DIR`）

- 必须是**绝对路径**，且不含引号、空格、`$`、反引号、`;`、`|`、`&` 等 shell 元字符
- 导出前逐文件覆盖（`rm -f <schema> <schema>.log`）
- 回传完成后默认删除；删除前校验：
  - 非 `/`，非 `/home`、`/home/omm`、`/tmp`、`/data`、`/opt`、`/var`、`/usr` 等保护区
  - 层级 ≥ 3（例如 `/home/omm/export_ddl` 通过，`/home/omm` 被拒）
  - 命中保护时**跳过清理并提示手工处理**，不影响导出结果

---

## 6. schema 映射表

未在第 3 位指定 schema 时，按别名取内置映射；未登记的别名会自动查询 `ADM_TABLES` 发现业务 schema。

| 别名 | schema 列表 |
|---|---|
| `com` | `IBS_COM` `IBS_FLOWABLE` `MTN_COM` |
| `csa` | `ECAF` `ECAF_AUTH` `IBS_CSA` `MTN_CSA` |
| `platform` | `DM` `IM_PLATFORM` `IM_RMW` `MTN_PLT` |
| `smc` | `BILL` `CRM_MAIN` `IBS_SMC` `IBS_UPC` `INGP_AUTH` `MTN_SMC` `NACOS` `XXL_JOB` |
| `order` | `IBS_COM` `IBS_FLOWABLE` `MTN_COM` |

> 自动发现会排除 `SYS`、`OMM`、`PUBLIC`、`GAUSSDB_OM`。

---

## 7. 退出码

| 码 | 含义 | 处理建议 |
|---|---|---|
| `0` | 全部成功 | — |
| `1` | 用法错误 / 必填参数缺失 | 看屏幕提示或 `-h` |
| `2` | ssh 不通 / 远端环境异常（zsql 探测失败、建目录失败） | 检查互信、`ZSQL_REMOTE` |
| `3` | 远端登录自测失败 | 多为 `GS-01000`、实例未启动、环境变量未加载 |
| `4` | schema 自动发现失败 | 直接在第 3 位显式传 schema 列表 |
| `5` | 参数位置/形态错误（含漏传别名、schema 名非法） | 按提示修正参数顺序 |
| `6` | 本机目录异常（非目录、不可写、拒绝清理） | 换 `-o` 路径或加 `-k` |
| `8` | 存在导出或回传失败项 | 看 `_run.log` 与 `<SCHEMA>.log` |

---

## 8. 典型场景

### 8.1 批量导出多个实例

```bash
for ip in 10.11.139.111 10.11.139.114 10.11.139.117 10.11.139.120; do
    ./export_ddl.sh auto "$ip" -o "/home/bservice/export_ddl/$ip" || echo "[FAIL] $ip"
done
```

> 别名写 `auto`（未登记）即走自动发现，省去记忆 schema 列表。

### 8.2 对比两个环境的 DDL 差异

```bash
diff -u /home/bservice/export_ddl/10.11.139.111/IBS_COM \
        /home/bservice/export_ddl/10.11.139.120/IBS_COM
```

### 8.3 只导单个 schema 做变更核对

```bash
./export_ddl.sh com 10.11.139.111 "IBS_COM" -o ./check_ibs_com
head -60 ./check_ibs_com/IBS_COM
```

### 8.4 zsql 报缺少动态库时（环境变量未加载）

```bash
# /home/omm/bin/zsql_wrap —— 在目标机上创建包装脚本
cat > /home/omm/bin/zsql_wrap <<'EOF'
#!/bin/bash
source ~/.bash_profile
exec /opt/gaussdb/app/bin/zsql "$@"
EOF
chmod +x /home/omm/bin/zsql_wrap

ZSQL_REMOTE=/home/omm/bin/zsql_wrap ./export_ddl.sh com 10.11.139.111
```

---

## 9. 故障排查

| 现象 | 原因 | 处置 |
|---|---|---|
| `ssh 互信不通：omm@x.x.x.x` | 未做 `ssh-copy-id`，或目标机关闭了密钥登录 | 建互信后先用 `BatchMode=yes` 验证 |
| `目标机找不到 zsql` | omm 登录 shell PATH 没有 GaussDB 环境 | `ZSQL_REMOTE` 指绝对路径或包装脚本 |
| `GS-01000` | 用 `sys` 远程登录 | 保持默认 `DB_LOGIN="/ as SYSDBA"` 并 ssh 到本机 |
| `GS-00329` | 连接串密码错（仅在自定义 `DB_LOGIN` 时出现） | 修正 `DB_LOGIN` |
| `zsql: command not found` | 在**执行机**上装了脚本但未走 ssh（或误用 `--local`） | 去掉 `--local`；或确认当前就是 DB 节点 |
| 会话卡住、无输出 | 历史问题：`zsql_do` 被 `bash -lc` 包住导致 stdin 被占用 | 当前版本已修（绝对路径直执行） |
| 回传字节不一致 | 传输中断 / 远端文件被并发改写 | 重跑；避免同实例并发导出到同一 `--remote-dir` |
| 远端目录未删除，提示「跳过清理」 | 目录层级 < 3 或命中保护区 | 手工清理，或用完整路径如 `/home/omm/export_ddl` |
| `多余位置参数` | 沿用旧版命令，仍带用户名/密码 | 删掉第 4/5 位，schema 放第 3 位 |

---

## 10. 与 export_wsr.sh 的关系

两个脚本采用同一套「执行机 → ssh → 目标机本机执行 → 回传」模式，配置项命名一致（`SSH_USER`、`SSH_PORT`、`REMOTE_DIR`、`ZSQL_REMOTE`），可以放在同一目录下用同一份互信关系运行。

| 脚本 | 用途 | 产物 |
|---|---|---|
| `export_wsr.sh` | 导出 WSR 性能报告（zsql 内置 `wsr` 命令） | `<本地目录>/wsr_<标识>_<起>_<止>.html` |
| `export_ddl.sh` | 导出库表结构 DDL（`EXP ... METADATA_ONLY`） | `<本机目录>/<SCHEMA>` 等 |

---

*本文档对应 `export_ddl.sh`（SSH 远程导出版）。脚本内 `-h/--help` 输出即本文档第 4 节的精简版。*

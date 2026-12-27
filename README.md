# A7-Zain-CRM · GaussDB 运维脚本集

面向 GaussDB 100 / GaussDB T（Zengine）数据库集群与 K8s 应用环境的**运维与巡检脚本集合**，来源于 A7 Zain CRM 项目交付现场。

定位：**纯 Bash 实现，无 Python、无额外依赖**，可直接在受限的 Linux 跳板机 / 数据库节点上运行。脚本以「跨机 ssh + 远端本机 zsql」为基本执行模型，将采集结果渲染为 HTML 报告并通过 SMTP 发信。

---

## 目录结构

```
.
├── scripts/            # 主体脚本（29 个）
├── scripts-extra/      # 附属工具（3 个，按需使用）
├── docs/               # 使用说明（Markdown，与脚本一一对应或补充说明）
└── tests/
    └── suse12_sim/     # 模拟环境测试夹具（mock ssh/scp/zsql）
```

## 环境要求

| 项 | 要求 |
|---|---|
| Shell | Bash 4.x（脚本内已做 `BASH_VERSION` 自检，非 bash 会自动 re-exec） |
| 目标机 | GaussDB 100/T 数据库节点，`omm` 用户可用 `zsql '/ as SYSDBA'` |
| 执行机 | 能 ssh 到目标机；与目标机建立**免密互信**（`ssh-copy-id`） |
| 邮件 | 现场 SMTP 服务器可达（`smtp_send_mail.sh` 纯 bash 实现，不依赖 curl/python） |
| 可选 | `expect`（部分老脚本用于密码登录）、`sshpass`（批量推送互信） |

## 脚本索引

### 导出类

| 脚本 | 用途 |
|---|---|
| `export_ddl.sh` | 库表结构 DDL 导出（`EXP ... METADATA_ONLY`）；ssh 到 DB 节点本机执行，scp 回传；SYS 走「按表分批 + 逐表 CSV」专用分支 |
| `export_wsr.sh` | WSR 性能报告导出（zsql 内置 `wsr` 命令），按时间或快照号区间生成 HTML 并回传 |

### 巡检类

| 脚本 | 用途 |
|---|---|
| `check_GaussDB_status.sh` | 多库巡检主体：实例/表空间/HA 主备/redo 与归档/内存/会话等指标采集 |
| `check_GaussDB_tablespace.sh` | 表空间与数据文件巡检（三档阈值：80% 关注 / 85% 或小容量告警 / 95% 严重） |
| `checkDiskUsage.sh` | 批量节点磁盘使用率巡检（expect 密码登录版） |
| `check_ldap_status.sh` | LDAP（389/636）服务可用性巡检，逐地址探测并生成 HTML |
| `func_check_ldaps.sh` | LDAPS 三层递进检测能力（TCP / TLS 握手 / Bind），供上层调用 |
| `check_email_server.sh` | 到现场 SMTP 服务器的连通性与可达性检查 |
| `generateInventoryStatus.sh` | Client Inventory 接口可用性巡检（状态机驱动） |
| `check_3rdservice.sh` | 第三方服务（Redis / Sentinel 等）可用性巡检，逐实例探测并生成 HTML |

### 报告与日志类

| 脚本 | 用途 |
|---|---|
| `generateWSRReport.sh` | A7 ZAIN CRM 多库 WSR 日报（导出 → 打包 → 邮件，含发信重试）；`-t` 选时间窗口、`-schema` 只导指定实例 |
| `generateCRMCapacity.sh` | A7 CSApp 系统容量评估日报（csa/com/smc 三库并行：用户/SIM/API TPS/订单/Shop/Offer → HTML 报告 + 邮件）；`--api-days` 控制 API 明细窗口（默认 3 天），`-r` 覆盖收件人 |
| `generateServerCheck.sh` | 生产节点磁盘巡检日报（巡检 → HTML → 邮件） |
| `generatePRk8sLog.sh` | CSAPP PR 环境 K8s 错误日志采集与分析（日报 / 按需） |
| `collect_k8s_ibs_err.sh` | K8s 应用错误日志采集（原始采集，供分析流水线使用） |

### 互信与配置类

| 脚本 | 用途 |
|---|---|
| `omm_ssh_trust.sh` | DB 服务器 `omm` 用户 SSH 全网状互信建立 |
| `trust_bservice_to_k8s.sh` | `bservice` → K8s 节点互信 |
| `trust_bservice_to_nodes.sh` | `bservice` → 业务节点批量互信（支持 sshpass 密码推送） |
| `set_omm_hosts.sh` | DB 集群主机名映射写入 `/etc/hosts` |
| `reset_os_pwd_expiry.sh` | 批量重置 OS 账号密码有效期（`chage -d`，按 NOPASSWD sudo 提权） |

### 调度与通知类

| 脚本 | 用途 |
|---|---|
| `setup_ldap_cron.sh` | 刷新 `bservice` crontab，登记 LDAP 巡检任务 |
| `setup_k8s_report_cron.sh` | 登记「K8s 错误日志日报」定时任务 |
| `smtp_send_mail.sh` | 通用 SMTP 发信工具（纯 bash，支持附件、HTML 正文、重试） |

### 诊断与自检类

| 脚本 | 用途 |
|---|---|
| `diag_ssh_trust.sh` | `omm` 互信链路诊断（只读，不修改配置） |
| `diag_zengine_cpu.sh` | Zengine 进程 CPU 占用诊断 |
| `verify_mail_retry.sh` | `generateWSRReport.sh` 发信重试逻辑自检（假 SMTP 桩，7 个场景） |
| `check_GaussDB_longsql.sh` | 长 SQL 会话诊断（`DV_SESSIONS` LEFT JOIN `DV_SQLS`，60s 命中 / 120 WARN / 300 CRIT，`-schema` 选实例） |
| `diag_dump_log.sh` | dump 日志诊断（定位转储过程卡点与异常堆栈） |
| `diag_reverse_order_4.sh` | 冲正订单（Reverse Order）链路专项诊断（问题单 #4） |

### scripts-extra/

| 脚本 | 用途 |
|---|---|
| `check_GaussDB_ha_all_nodes.sh` | 全节点 HA 状态核查（比主巡检更细） |
| `export_sys_catalog.sh` | SYS 字典导出（表/列元数据，供结构比对与 GDPR 类清查） |
| `analysisAuth_grabData.sh` | 授权数据抓取与分析（按授权口径取数、比对、出结论） |

## 文档索引（docs/）

| 文档 | 对应脚本 |
|---|---|
| `export_ddl使用方法.md` | `export_ddl.sh`（参数、目录规则、退出码、故障排查） |
| `export_wsr_使用说明.md` | `export_wsr.sh` |
| `check_GaussDB_status.sh使用.md` | 巡检主体指标口径与阈值 |
| `check_GaussDB_tablespace.sh使用.md` | 表空间三档阈值说明 |
| `checkDiskUsage使用方法.md` | 磁盘巡检用法 |
| `generateServerCheck.sh使用.md` | 巡检日报流水线 |
| `generateInventoryStatus.sh使用.md` | Inventory 接口巡检 |
| `generateWSRReport.sh使用.md` | WSR 日报流水线与发信重试 |
| `generateCRMCapacity.sh使用.md` | 系统容量评估日报：窗口规则、参数、产物、SQL 编号与全文、crontab（每天 08:15） |
| `smtp_send_mail使用.md` | 发信工具参数与退回码 |
| `reset_os_pwd_expiry_说明.md` | 密码有效期批量重置 |
| `check_GaussDB_longsql.sh使用.md` | 长 SQL 会话诊断：阈值、`-schema` 用法与报告判读 |
| `diag_dump_log.sh使用.md` | dump 日志诊断方法 |
| `analysisAuth_grabData使用说明.md` | 授权数据抓取分析用法 |
| `check_GaussDB_ha_all_nodes.md` | 全节点 HA 核查 |
| `FAQ_OS_User_Password_Expires_zh.md` / `_en.md` | OS 口令过期问题 FAQ（中/英） |

## 安全说明（重要）

1. **本仓库不含任何真实凭据**。原始脚本中的内置口令已全部替换为占位符 `REPLACE_ME`，且对「有默认值」的脚本改为 **fail-fast**：

   ```bash
   SSH_PASS="${SSH_PASS:?未设置，请通过环境变量或参数提供}"
   ```

   即未显式提供口令时脚本**立即报错退出**，不会用字面占位符去登录、避免触发账号锁定。

2. 运行时通过环境变量或命令行参数注入凭据，例如：

   ```bash
   SSH_PASS='***' ./scripts/omm_ssh_trust.sh
   DISK_PASS='***' ./scripts/checkDiskUsage.sh
   CHECK_PASS='***' ./scripts/generateServerCheck.sh
   ```

3. 仓库内保留了现场环境的**内网 IP / 主机名 / 库名映射**（如 `pr-db-*-a/b`、`10.11.139.x`），这是脚本可直接复用的前提。**复用到其他环境时必须修改**：各脚本头部的 IP 列表、`node_pair`/`target_k8s` 等映射函数、`/etc/hosts` 写入清单。

4. 若仓库转为公开，请先评估内网拓扑与客户名称的暴露风险。

## 使用约定

- 所有脚本以 `bash -n` 做过语法校验；上传到 Linux 前请确认**行尾为 LF**：

  ```bash
  tr -cd '\r' < script.sh | wc -c   # 必须为 0
  sed -i 's/\r$//' script.sh        # 需要时修正
  ```

- 脚本默认输出到各自约定的目录（多为 `/home/<user>/...`），按需用参数覆盖。
- 破坏性操作（批量改密码有效期、写 `/etc/hosts`、删除远端临时目录）均内置护栏，但仍建议先在单节点验证。

## 许可

内部交付资产，未附开源许可。如需对外发布，请先补充 LICENSE 并复核安全说明第 4 条。

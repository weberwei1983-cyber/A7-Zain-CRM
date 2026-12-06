# FAQ：OS User Password Expires 告警 —— 定位与处理指导

适用：A7 ZAIN CRM 项目 PR / UAT / PROD 各节点（Linux，RedHat/CentOS/Kylin 系）
告警样例：`Hostname=CSApp-pr-k8p03, Host Ip=10.11.144.109, User=omcsftp`
最后更新：2026-11-29
语言版本：**中文**（English version: [`FAQ_OS_User_Password_Expires_en.md`](./FAQ_OS_User_Password_Expires_en.md)）

---

## 0. 一分钟结论

**这条告警 99% 不是误报。** 它是「某个系统账号的密码将在 N 天内到期」的提前通知（通常是提前 7 天），
不处理会演进成「密码过期 → 宽限期结束 → 账号被锁」的硬故障流程。

处理原则：

1. **先读，不改** —— 用 `chage -l` / `/etc/shadow` 确认「到底几天后到期」。
2. **能延期就延期** —— `chage -d $(date +%F)` 重置计时器，不降基线、不断链路。
3. **确认必须轮换时才改密码** —— 改密码会打断所有调用该账号的脚本，必须全量同步。

---

## 1. 这条告警是什么

| 项 | 说明 |
|---|---|
| 触发条件 | 密码到期日 − 今天 ≤ `warn` 天数（本例 `warn=7`，即提前 7 天开始报） |
| 底层依据 | `/etc/shadow` 第 5 字段（`PASS_MAX_DAYS`）+ 第 3 字段（`PASS_CHANGE` 上次改密日） |
| 直接影响 | 到期后登录/认证被强制要求改密，非交互场景（SFTP/expect/cron/应用连接）直接失败 |
| 连锁影响 | 再过 `inactive` 天（本例 30 天）账号被锁定，需 root 手动解锁 |
| 典型账号 | `omcsftp`（日志采集/SFTP 通道）、`bservice`（运维执行）、数据库 OS 用户 |

> 别把它当成「密码策略配错了」。`max=365` 本身是正常基线，告警只是计时器走到了尾巴上。

---

## 2. 定位：当前用户的密码策略到底是什么

### 2.1 方式一：`chage -l`（人读，最直观）

```bash
sudo chage -l omcsftp
```

关注这几行：

```
Last password change                                    : Dec 04, 2025
Password expires                                        : Dec 04, 2026
Password inactive                                       : Jan 03, 2027
Account expires                                         : never
Minimum number of days between password change          : 7
Maximum number of days between password change          : 365
Number of days of warning before password expires       : 7
```

- `Password expires` 是**算出来的结果**，显示 `never` = 永不过期。
- `Password inactive` 之后账号被锁。
- 非 root 查其他用户会报权限错误，**必须 `sudo`**。

### 2.2 方式二：直接读 `/etc/shadow`（最准，脚本用）

```bash
sudo awk -F: '$1=="omcsftp"{print "last_change="$3, "min="$4, "max="$5, "warn="$6, "inactive="$7, "acct_expire="$8}' /etc/shadow
```

字段含义（`/etc/shadow`，冒号分隔）：

| 字段 | 示例 | 含义 |
|---|---|---|
| 1 | `omcsftp` | 用户名 |
| 2 | `$6$...` | 加密口令；`!!` / `*` = 未设密码或已锁 |
| **3** | `20426` | **上次改密日**，单位是「1970-01-01 起的天数」 |
| 4 | `7` | 两次改密最小间隔（`min`），当天内不能连改两次 |
| **5** | `365` | **密码最长有效期（`max`）**，策略本体 |
| **6** | `7` | 到期前提前多少天告警（`warn`） |
| 7 | `30` | 过期后宽限天数（`inactive`），用完即锁号 |
| 8 | 空 | 账号本身到期日；空 = 永不过期 |

**关键公式：**

```
密码到期日 = 上次改密日(字段3) + 最大有效天数(字段5)
```

所以「改 max 不改 last_change」≠「从今天开始重新算」，这是最容易踩的坑。

### 2.3 把 epoch 天数换算成日期

```bash
# 字段3 = 20426 时：
date -u -d @$((20426*86400)) +%F
# → 2025-12-04

# 顺带算到期日和剩余天数：
LC=20426; MAX=365
echo "上次改密: $(date -u -d @$((LC*86400)) +%F)"
echo "到期日  : $(date -u -d @$(((LC+MAX)*86400)) +%F)"
echo "剩余天数: $(( LC+MAX - $(date -u +%s)/86400 ))"
```

> 用 `date -u`。用本地时区会差 8 小时，跨日边界时会算错一天。

### 2.4 查全系统默认策略（判断是「个例」还是「全线」）

```bash
grep -E '^PASS_(MAX|MIN|WARN)_DAYS' /etc/login.defs
```

注意：`/etc/login.defs` **只对新建用户生效**，存量用户已在 `/etc/shadow` 里定死，必须逐个 `chage -M`。

---

## 3. 修复：三条路径，按副作用从小到大选

### 方案 A（推荐）：重置计时器，不动密码、不降基线

```bash
# 把"上次改密日"拨到今天 → 到期日自动变成 今天+365
sudo chage -d $(date +%F) omcsftp
```

- **优点**：不改密码 → SFTP / expect / cron 采集链路**完全不受影响**；`max=365` 保留，安全基线没被削弱。
- **代价**：等于「假改密」，真实密码没换。符合策略要求「定期轮换」的本意有折扣，但审计上属于可解释操作（比 99999 好得多）。
- **适用**：生产/UAT 的通道账号、采集账号，改密码成本高。

### 方案 B（可用但需审批）：拉长有效期

```bash
# 拉到 2 年
sudo chage -M 730 omcsftp

# 或者永不过期（等于放弃轮换，客户安全审计会挑）
sudo chage -M 99999 omcsftp
```

- **注意**：改 `max` 后到期日 = 原 last_change + 新 max，**仍然可能已经过期**。若账号已过期，必须再配 `chage -d`。
- **不建议**在客户生产环境用 99999，除非有书面豁免。

### 方案 C（合规但风险最高）：真正轮换密码

```bash
sudo passwd omcsftp
```

- 改完 `last_change` 自动置为今天，到期日重算为 今天+365。
- **副作用**：所有调用该账号的凭据全部失效。执行前必须列出调用方并同步更新：
  - 41 台节点的 expect 巡检脚本
  - crontab 里的采集/推送任务
  - 应用侧连接串、SFTP 对端白名单、密钥库
- **一次改不全 = 一片采集中断**。没有清单就不要动。

### 方案对比速查

| 方案 | 命令 | 到期日结果 | 断链路风险 | 降基线 | 推荐度 |
|---|---|---|---|---|---|
| A 重置计时器 | `chage -d $(date +%F)` | 今天 + max | 无 | 否 | ★★★★★ |
| B 拉长有效期 | `chage -M 730` / `99999` | 原改密日 + 新 max | 无 | 是 | ★★☆ |
| C 改密码 | `passwd` | 今天 + max | **高** | 否 | ★★★（合规要求时） |

### 附：账号本身到期（跟密码有效期不是一回事）

```bash
sudo chage -E -1 omcsftp     # 账号永不过期（字段8 置空）
```

若 `chage -l` 里 `Account expires` 是某天而非 `never`，那是账号级过期，改密码有效期没用，要用 `-E`。

---

## 4. 验证：改完必须回读，不许靠猜

```bash
sudo chage -l omcsftp | grep -Ei 'last password|maximum|password expires|inactive'
```

**期望输出（以 2026-11-29 执行方案 A 为例）：**

```
Last password change                                    : Nov 29, 2026
Maximum number of days between password change          : 365
Password expires                                        : Nov 29, 2027
Password inactive                                       : Dec 29, 2027
```

再补一条 shadow 复核：

```bash
sudo awk -F: '$1=="omcsftp"{print $3, $5}' /etc/shadow
# 第1列应等于今天的 epoch 天数：
date -u +%s | awk '{print int($1/86400)}'
```

两处一致才算改成功。**只看 `chage -l` 不够**，有些加固脚本会回写 `/etc/shadow`。

---

## 5. 实战案例（2026-11-29）

**告警**：`Hostname=CSApp-pr-k8p03, Host Ip=10.11.144.109, User=omcsftp`

**定位结果**：

```
last_change=20426  min=7  max=365  warn=7  inactive=30  acct_expire=
```

换算：上次改密 2025-12-04，到期 **2026-12-04**，剩余 **5 天**；11-27 起进入 7 天告警窗口 → 告警真实有效。
若不处理，2026-12-04 密码过期，2027-01-03 账号被锁。

**处置**：走方案 A

```bash
sudo chage -d $(date +%F) omcsftp
sudo chage -l omcsftp | grep -Ei 'password expires|maximum'
```

**结果**：到期日推至 2027-11-29，`max` 仍为 365，采集链路零影响。

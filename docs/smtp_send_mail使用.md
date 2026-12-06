# smtp_send_mail.sh 使用说明

纯 bash 实现的 SMTP 发信工具。只依赖 `/dev/tcp`、`base64`、`sed`、`cat`、`tr`，
**不需要 python / curl / mailx / sendmail**，适合在没外网、没装邮件客户端的内网服务器上发带附件的邮件。

- 位置：`/home/bservice/scripts/smtp_send_mail.sh`（任意目录均可，脚本内无硬编码自身路径）
- 调用方式：`sh smtp_send_mail.sh` 或 `./smtp_send_mail.sh`（会自我重入到 bash）
- 配置方式：**全部通过环境变量**，不读配置文件、不接受命令行参数

---

## 一、最快上手

```bash
export EMAIL_SERVER_IP=10.11.200.212
export EMAIL_SERVER_PORT=25
export EMAIL_FROM=MTN@mtn.com.sy
export RECP_TO="weiyi@inspur.com;weberwei1983@163.com"
export EMAIL_TITLE="A7 ZAIN CRM WSR 20261111"
export EMAIL_CONTENT=/home/bservice/email/body.html
export EMAIL_ATTACHMENT=/home/bservice/email/report.zip
export EMAIL_LOGPATH=/home/bservice/email/log

sh smtp_send_mail.sh
echo "rc=$?"
```

成功时最后两行是：

```
[OK] 投递成功: 250 Queued (12.536 seconds)
[OK] ================= 发送完成 =================
```

---

## 二、环境变量

### 必填（缺一个直接 `exit 1`）

| 变量 | 说明 |
|---|---|
| `EMAIL_SERVER_IP` | SMTP 服务器地址（IP 或域名） |
| `EMAIL_FROM` | 发件人地址，写什么信头就显示什么，不校验存在性 |
| `RECP_TO` | 收件人，**分号分隔**，自动去空格、去重、保序 |

### 可选

| 变量 | 默认值 | 说明 |
|---|---|---|
| `EMAIL_SERVER_PORT` | `25` | SMTP 端口 |
| `EMAIL_TITLE` | `(no subject)` | 邮件标题；含中文时自动做 RFC2047 Base64 编码 |
| `EMAIL_CONTENT` | 空 | 正文文件路径，按扩展名决定 `text/html` 还是 `text/plain` |
| `BODY` | 空 | 不设 `EMAIL_CONTENT` 时用它作纯文本正文 |
| `EMAIL_CONTENT_TYPE` | 按扩展名推断 | 强制指定 `text/plain` / `text/html` |
| `EMAIL_ATTACHMENT` | 空 | 附件路径，**只能一个**；多个请先打包 |
| `EMAIL_LOGPATH` | 空 | 日志目录；不设则只打屏幕 |
| `EMAIL_TIMEOUT` | `60` | 每一步等待服务器响应的秒数 |
| `EHLO_NAME` | `hostname` | EHLO 时报的本机名 |
| `EMAIL_LOG_KEEP` | `0` | 设 `1` 则保留整封 `.eml` 报文副本，排障用 |

### 旧变量名兼容（老脚本可无缝迁移）

| 旧名 | 等价于 |
|---|---|
| `SMTP_HOST` | `EMAIL_SERVER_IP` |
| `SMTP_PORT` | `EMAIL_SERVER_PORT` |
| `MAIL_FROM` | `EMAIL_FROM` |
| `MAIL_TO` | `RECP_TO` |
| `SUBJECT` | `EMAIL_TITLE` |

---

## 三、正文的三种给法

**1. HTML 文件（最常用）**

```bash
export EMAIL_CONTENT=/home/bservice/email/email1.html
```

按扩展名 `.html` / `.htm` 判为 `text/html`，客户端直接渲染。

**2. 纯文本文件**

```bash
export EMAIL_CONTENT=/tmp/alert.txt
```

**3. 直接用变量塞一段文字**

```bash
export BODY="WSR 导出失败：his 库 ssh 互信不通，请检查 omm@10.11.139.123"
```

不设 `EMAIL_CONTENT` 时才会用 `BODY`。文件没有扩展名、或扩展名不认识时按 `text/plain` 处理，
想强行按 HTML 发就加 `export EMAIL_CONTENT_TYPE=text/html`。

正文统一按 UTF-8 + Base64 编码传输（`Content-Transfer-Encoding: base64`），中文不会乱码。

---

## 四、附件规则

| 情况 | 行为 |
|---|---|
| `EMAIL_ATTACHMENT` 不设 | 不发附件，单个 text/html 或 text/plain 报文 |
| 设了但文件不存在 | 直接 `[FAIL] EMAIL_ATTACHMENT 文件不存在`，`exit 1` |
| 文件存在但 0 字节 | `[WARN] 是空文件，本次不带附件`，继续发 |
| 大小 > 9.5 MB | 警告「接近常见 10MB 上限，可能被拒收（550/552）」，仍然发 |
| 中文文件名 | 自动 RFC2047 编码 |

附件类型按扩展名猜，仅影响客户端显示的图标和打开方式，不影响投递：

`zip → application/zip`、`tar.gz/tgz/gz → application/gzip`、`pdf`、`txt/log → text/plain`、
`csv`、`html → text/html`、`xls*`、`doc*`，其余 `application/octet-stream`。

> 注意：附件是整份 base64 后再拼进报文，内存里会有一份 1.33 倍大小的副本。
> 几百 MB 的附件别用它，改用共享链接。

---

## 五、退出码

| 码 | 含义 | 典型场景 |
|---|---|---|
| `0` | 成功 | 至少一个收件人被接受，且 DATA 返回 250 |
| `1` | 参数/环境错误 | 必填变量没设、附件不存在、缺 `base64`/`sed` 命令 |
| `2` | 连接失败 | 端口不通、`/dev/tcp` 不可用、防火墙 DROP |
| `3` | SMTP 协议失败 | 非 220 欢迎语、MAIL FROM 被拒、DATA 被拒、写入超时 |
| `4` | 收件人全部被拒 | 9 个人全 550，一个都没进去 |

**部分收件人被拒仍返回 0**，被拒详情在日志里。判断"是否所有人都收到"要看这一行：

```
[INFO] 结果: 接受 9 / 9，被拒 0
```

---

## 六、日志

- 位置：`${EMAIL_LOGPATH}/smtp_send_mail_YYYYMMDD.log`（**按天分文件**，自动 append）
- 同时输出到屏幕，方便 cron 抓取
- `EMAIL_LOGPATH` 目录不存在会自动 `mkdir -p`；创建失败则只打屏幕，不影响发信
- `EMAIL_LOG_KEEP=1` 时额外把整封 MIME 报文存成 `${EMAIL_LOGPATH}/message_<时间戳>.eml`，
  用邮件客户端打开就能看到"到底发了什么"，排查编码/附件问题很有用

---

## 七、典型用法

### 1. HTML 正文 + zip 附件（WSR 日报就是这种）

```bash
export EMAIL_SERVER_IP=10.11.200.212
export EMAIL_FROM=MTN@mtn.com.sy
export RECP_TO="a@inspur.com;b@inspur.com"
export EMAIL_TITLE="A7 ZAIN CRM WSR 20261111"
export EMAIL_CONTENT=/home/bservice/email/wsr_email.html
export EMAIL_ATTACHMENT=/home/bservice/email/wsr.zip
export EMAIL_LOGPATH=/home/bservice/email/log
sh smtp_send_mail.sh
```

### 2. 一句话告警（无附件）

```bash
EMAIL_SERVER_IP=10.11.200.212 \
EMAIL_FROM=MTN@mtn.com.sy \
RECP_TO="oncall@inspur.com" \
EMAIL_TITLE="[告警] his 库 WSR 导出失败" \
BODY="10.11.139.123 ssh 互信不通，请检查 omm 用户 authorized_keys。" \
EMAIL_LOGPATH=/home/bservice/email/log \
sh smtp_send_mail.sh
```

变量直接写在命令前面时，注意它们对 `sh smtp_send_mail.sh` 是有效的（同一命令的环境）。

### 3. 排障：把报文留下来

```bash
EMAIL_LOG_KEEP=1 ... sh smtp_send_mail.sh
```

然后 `cat /home/bservice/email/log/message_*.eml | less`，或在 Outlook/Thunderbird 里打开。

### 4. 多收件人

```bash
export RECP_TO="a@x.com;b@y.com;c@z.com"
```

分号或行尾多写的空格都会被清掉，重复地址自动只发一次。

---

## 八、限制（务必知道）

| 限制 | 说明 | 影响 |
|---|---|---|
| **不支持 TLS/SSL** | 不发送 `STARTTLS`，也不支持 465 端口的 SMTPS | 只能连**明文 25 端口**；服务器强制 TLS 就用不了 |
| **不支持 AUTH 认证** | 不发 `AUTH LOGIN/PLAIN` | 服务器必须允许匿名中继，或按来源 IP 做白名单 |
| 不能发 CC / BCC | 只发 `To:` | 需要抄送就把地址塞进 `RECP_TO` |
| 一次只能一个附件 | `EMAIL_ATTACHMENT` 是单文件 | 多附件先打包 |
| 不做 SPF/DKIM 签名 | 只是 SMTP 客户端 | 发到 Gmail 等外部域容易进垃圾箱 |

最后一条在实战里最容易踩：`From: MTN@mtn.com.sy` 直投 Gmail，收件方看到的是"未认证发件人"，
大概率进垃圾箱甚至被静默丢弃。只发内网（`@inspur.com`）基本不受影响。

---

## 九、常见报错对照

| 输出 | 原因 | 处理 |
|---|---|---|
| `TCP 连接失败（/dev/tcp 不可用或端口拒绝）` | 端口不通 / 防火墙 | `telnet 10.11.200.212 25` 先确认 |
| `连接后未收到任何响应` | 端口"假通"（中间设备半开） | 换端口或找网络排查 |
| `非 220 响应，服务端拒绝连接` | 服务器不接受本机 IP | 让邮件管理员加中继白名单 |
| `EHLO 未成功(nnn)，回退 HELO` | 服务器老或拒 EHLO | 自动降级，一般不影响投递 |
| `发件人被拒` | `MAIL FROM` 域名不被信任 | 换成服务器认可的域名，或加白名单 |
| `RCPT TO:<x> -> 550 ... 中继未授权该域` | 服务器不给外部域转发 | 加 relay 白名单 |
| `RCPT TO:<x> -> 452/552` | 邮箱满或超单封大小限制 | 减少附件体积 |
| `全部 N 个收件人被拒，终止发送` | 地址全错或全被拦 | 核对地址拼写 |
| `整封邮件大小 ... 警告接近 10MB` | 附件太大 | 拆分或改发链接 |
| `等待 DATA 结果超时` | 服务器处理慢 / 网络抖动 | 加大 `EMAIL_TIMEOUT` |

---

## 十、为什么不用 mailx / mutt

- 目标机常常没装，或者装了但 `sendmail` 没配（`mailx` 只是前端，底层还是要 MTA）
- 中文附件名在不同版本 `mailx` 上编码行为不一致，客户端显示乱码
- 这个脚本只依赖 coreutils + sed，SUSE / RHEL / Debian 全都自带，拷过去就能跑
- 全程可控：每一步 SMTP 交互都打在日志里，出问题一眼看出卡在哪一句

---

## 十一、实现要点（给要改它的人）

1. **自我重入 bash**：`sh` 调用时进程里没有 `/dev/tcp`（dash 不支持），脚本用
   `SMTP_MAIL_BASH_REEXEC` 标记位 `exec bash "$0"` 重入一次。
2. **逐行读响应**：`read -r -t $REPLY_TMO <&3`，按第 4 个字符是不是 `-` 判断多行响应结束。
3. **base64 换行**：优先 `base64 -w 76`，老系统不支持 `-w` 时退回 `base64 | fold -w 76`，
   并统一补 `\r`（MIME 要求 CRLF）。
4. **收件人去重保序**：`tr ';' '\n' | awk '!seen[$0]++'`。
5. **临时目录**：`mktemp -d`，`trap` 在 EXIT 时清理；`EMAIL_LOG_KEEP=1` 时不清理。

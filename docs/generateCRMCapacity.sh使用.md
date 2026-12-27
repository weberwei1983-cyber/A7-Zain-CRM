# generateCRMCapacity.sh 使用说明（A7 CSApp 系统容量评估日报）

在 GaussDB 100 上采集 A7 ZAIN CRM（CSApp）的**用户 / SIM / API TPS / 订单 / Shop / Offer** 容量指标，
生成 HTML 评估报告并附明细 TSV，经内网 SMTP 发送邮件。

- 执行机：`10.11.139.85`（`pr-k8s01`），用户 **`bservice`**
- 脚本位置：`/home/bservice/scripts/generateCRMCapacity.sh`
- 依赖：`smtp_send_mail.sh`、`config.env`（`RECP_LIST` / SMTP 参数 / `KEEP_DAYS`）；目标机 `omm` 免密 ssh 与 `zsql`
- 行为：三库（csa / com / smc）**并行**采集；每库按 SQL 编号顺序执行；HTML 报告 + zip 附件 + 邮件；发信失败自动重试
- 退出码：`0` 全部成功（无数据不算失败）｜`1` 部分检查项报错或采集会话中断｜`2` 全部库失败｜`3` 发信失败

---

## 一、采集范围与库

| 库别名 | 默认节点（b 节点） | 承载检查项 |
|---|---|---|
| `csa` | `10.11.139.115` | `C1A`（一次扫描拆 C11~C14） |
| `com` | `10.11.139.112` | `E15`、`T211`、`T212`、`P12`（按天分片）、`T271`、`T272`、`T28`、`T29`、`T30` |
| `smc` | `10.11.139.121` | `S31`、`S32`、`O41`、`O42` |

- 连接方式：`ssh omm@<IP>` → 目标机本机 `zsql '/ as SYSDBA'`（SQL 带全限定 schema：`IBS_CSA.` / `IBS_COM.` / `IBS_SMC.` / `IBS_UPC.`）
- 覆盖节点：`--db "别名|IP"`（可多次）；只采集部分库：`--schema csa,com`
- 采集过程：脚本生成每条 SQL 的 `.sql` 文件（压缩成单行，首行 `-- @ID: <检查项编号>`），远端 runner 逐条执行并输出 `@@BEGIN:<ID>@@` / 数据行 / `@@END:<ID>@@` / `@@TIME:<ID>|秒@@`
- 单库超时：每条 SQL `QUERY_TIMEOUT`（默认 1800s）；ssh 带 `ServerAliveInterval=30` 保活

---

## 二、检查项编号与 SQL 一览

| 编号 | 库 | 名称 | 取数窗口 | 输出/落地 |
|---|---|---|---|---|
| `C1A` | csa | 用户数 / SIM 一次扫描（GROUP BY 分类+状态+原始 SIM_TYPE） | 当前快照 | 本地 `derive_csa.awk` 拆为 **C11** 用户总览 / **C12** STATUS 分布 / **C13** SIM 分类 / **C14** SIM 原始取值 Top50 |
| `E15` | com | eSIM 二维码校验（`COUNT(DISTINCT subscriber_id)`） | 无 | 报告 1.5 |
| `T211` | com | API 各接口总览（请求/成功/成功率/平均TPS/并发/平均/P95 耗时） | API 窗口 | 报告 2.1 表一 |
| `T212` | com | API 全量合计（ALL 行） | API 窗口 | 报告 2.1 表二 / 指标卡片 |
| `P12` | com | API 分钟桶 + 当日秒级 Top5（**按自然日分片**，一条 SQL 物化一次扫描） | API 窗口逐日 | 本地 `derive_api.awk` 推导 2.2~2.6（`P1`/`P2` 行分流） |
| `T271` | com | 订单交叉校验：全渠道 `ChangeSupplementOffering` 汇总 | API 窗口 | 报告 2.7 |
| `T272` | com | 订单交叉校验：秒级峰值 Top5 | API 窗口 | 报告 2.7 |
| `T28` | com | 订单数量分布（按天 × 12 类 `BUSINESS_CODE` + 其他 + 成功率） | API 窗口 | 报告 2.8 |
| `T29` | com | 订单渠道分布（按天 × 14 类 `CHANNEL` + 未知/空） | API 窗口 | 报告 2.9；2.9.1 为窗口合计 TOP10 |
| `T30` | com | 各渠道 TOP10 业务类型（`BUSINESS_CODE(单量, 占比%)`） | **固定当天**（`TRUNC(SYSDATE) ~ +1`） | 报告 2.10 + 邮件表 |
| `S31` | smc | Shop 总览 | 当前快照 | 报告 3.1 |
| `S32` | smc | Shop 状态分布 | 当前快照 | 报告 3.2 |
| `O41` | smc | Offer 总览（`stateflag='0'`，未加 `be_id` 过滤） | 当前快照 | 报告 4.1 |
| `O42` | smc | Offer 分布（状态/主附/业务类型/付款方式） | 当前快照 | 报告 4.2 |

> SQL 文本中的占位符：`${API_START}` / `${WIN_END}` = API 明细窗口起止；`${API_WINSEC}` = 该窗口秒数；
> `${BE_ID}` = BE_ID（默认 101）；`${cs}` / `${ce}` = P12 单个日分片起止；`${SQL_DT_FMT}` = `YYYY-MM-DD HH24:MI:SS`。

### 2.1 SQL 明细（按编号）

#### `C1A`（csa，一次扫描，本地拆 C11/C12/C13/C14）
```sql
-- 1.x csa 一次扫描：GROUP BY (sim_type_class, status, sim_type 原值)
--     本地 derive_csa.awk 拆分出 C11 总览 / C12 状态分布 / C13 SIM 分类 / C14 原始取值 Top50
SELECT 'C1A|' || sim_type_class || '|' || NVL(REPLACE(status, '|', '/'), '(null)')
    || '|' || NVL(REPLACE(sim_type_clean, '|', '/'), '(null)')
    || '|' || TO_CHAR(COUNT(*))
  FROM (
    SELECT status, sim_type_clean,
           CASE
             WHEN sim_type_clean IS NULL OR sim_type_clean = '' THEN '0_UNKNOWN'
             WHEN UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(sim_type_clean, '-', ''), '_', ''), ' ', ''), '.', ''), '/', '')) IN ('ESIM', 'FREEESIM') THEN '1_ESIM'
             WHEN UPPER(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(sim_type_clean, '-', ''), '_', ''), ' ', ''), '.', ''), '/', '')) IN ('SIM', 'USIM', 'FREESIM', 'SIMCARD', 'PHYSICALSIM') THEN '2_PHYSICAL_SIM'
             ELSE '9_OTHER'
           END AS sim_type_class
      FROM (
        SELECT status, TRIM(sim_type) AS sim_type_clean
          FROM IBS_CSA.INF_SUBSCRIBER
         WHERE be_id = ${BE_ID}
      ) s1
  ) t
 GROUP BY sim_type_class, status, sim_type_clean
 ORDER BY 1;
```

#### `E15`（com）
```sql
-- 1.5 eSIM 二维码校验（仅统计生成过二维码的订阅者，用于核对覆盖率）
SELECT 'E15|' || TO_CHAR(COUNT(DISTINCT subscriber_id))
  FROM IBS_COM.COM_SUBSCRIBER_ESIM_QR
 WHERE status = 'A';
```

#### `T211`（com，API 各接口）
```sql
-- 2.1 各接口总览：请求量、成功率、24x7 平均 TPS、平均并发、平均/P95 耗时
WITH req AS (
    SELECT service_name,
           CASE WHEN status = 'success' THEN 1 ELSE 0 END AS is_success,
           CASE WHEN regexp_like(cost_milliseconds, '^[0-9]+\$')
                THEN TO_NUMBER(cost_milliseconds) END AS cost_ms
      FROM IBS_COM.API_MESSAGE_LOG
     WHERE service_name IN ('getSubscriberMask','changeSupplementaryOffering')
       AND create_time >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND create_time <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
),
p AS (
    SELECT service_name, is_success, cost_ms,
           PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY cost_ms) OVER (PARTITION BY service_name) AS p95
      FROM req
)
SELECT 'T211|' || NVL(service_name, '-')
    || '|' || TO_CHAR(COUNT(*))
    || '|' || TO_CHAR(NVL(SUM(is_success), 0))
    || '|' || TO_CHAR(ROUND(100.0 * SUM(is_success) / NULLIF(COUNT(*), 0), 2))
    || '|' || TO_CHAR(ROUND(COUNT(*) / NULLIF(${API_WINSEC}, 0), 4))
    || '|' || TO_CHAR(ROUND(NVL(SUM(cost_ms), 0) / 1000.0 / NULLIF(${API_WINSEC}, 0), 3))
    || '|' || TO_CHAR(ROUND(AVG(cost_ms), 1))
    || '|' || TO_CHAR(ROUND(MAX(p95), 1))
  FROM p
 GROUP BY service_name
 ORDER BY service_name;
```

#### `T212`（com，API 全量合计）
```sql
-- 2.1 全量合计（ALL 行）
WITH req AS (
    SELECT service_name,
           CASE WHEN status = 'success' THEN 1 ELSE 0 END AS is_success,
           CASE WHEN regexp_like(cost_milliseconds, '^[0-9]+\$')
                THEN TO_NUMBER(cost_milliseconds) END AS cost_ms
      FROM IBS_COM.API_MESSAGE_LOG
     WHERE service_name IN ('getSubscriberMask','changeSupplementaryOffering')
       AND create_time >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND create_time <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
)
SELECT 'T212|ALL'
    || '|' || TO_CHAR(COUNT(*))
    || '|' || TO_CHAR(NVL(SUM(is_success), 0))
    || '|' || TO_CHAR(ROUND(100.0 * SUM(is_success) / NULLIF(COUNT(*), 0), 2))
    || '|' || TO_CHAR(ROUND(COUNT(*) / NULLIF(${API_WINSEC}, 0), 4))
    || '|' || TO_CHAR(ROUND(NVL(SUM(cost_ms), 0) / 1000.0 / NULLIF(${API_WINSEC}, 0), 3))
    || '|' || TO_CHAR(ROUND(AVG(cost_ms), 1))
    || '|' || TO_CHAR(ROUND(PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY cost_ms), 1))
  FROM req;
```

#### `P12`（com，按天分片：分钟桶 + 当日秒级 Top5；`${cs}` ~ `${ce}` 为单个自然日）
```sql
WITH sec AS (
    SELECT /*+ MATERIALIZE */ * FROM (
        SELECT service_name,
               TO_CHAR(create_time, 'YYYY-MM-DD HH24:MI:SS') AS sec_ts,
               COUNT(*) AS cnt
          FROM IBS_COM.API_MESSAGE_LOG
         WHERE service_name IN ('getSubscriberMask','changeSupplementaryOffering')
           AND create_time >= TO_DATE('${cs}', '${SQL_DT_FMT}')
           AND create_time <  TO_DATE('${ce}', '${SQL_DT_FMT}')
         GROUP BY service_name, TO_CHAR(create_time, 'YYYY-MM-DD HH24:MI:SS')
    ) s0
)
SELECT 'P1|' || service_name || '|' || SUBSTR(sec_ts, 1, 16) || '|' || TO_CHAR(SUM(cnt))
  FROM sec
 GROUP BY service_name, SUBSTR(sec_ts, 1, 16)
UNION ALL
SELECT 'P2|' || service_name || '|' || TO_CHAR(rn) || '|' || sec_ts || '|' || TO_CHAR(cnt)
  FROM (
    SELECT service_name, sec_ts, cnt,
           ROW_NUMBER() OVER (PARTITION BY service_name ORDER BY cnt DESC, sec_ts) AS rn
      FROM sec
  ) t
 WHERE rn <= 5
ORDER BY 1;
```

#### `T271`（com，订单交叉校验-汇总）
```sql
-- 2.7 订单交叉校验：全渠道 ChangeSupplementOffering 汇总
SELECT 'T271|' || NVL(business_code, '-')
    || '|' || TO_CHAR(COUNT(*))
    || '|' || NVL(TO_CHAR(MIN(create_time), '${SQL_DT_FMT}'), '-')
    || '|' || NVL(TO_CHAR(MAX(create_time), '${SQL_DT_FMT}'), '-')
  FROM IBS_COM.COM_PRODUCT_ORDER
 WHERE business_code = 'ChangeSupplementOffering'
   AND create_time >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
   AND create_time <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
 GROUP BY business_code;
```

#### `T272`（com，订单交叉校验-秒级 Top5）
```sql
-- 2.7 订单交叉校验：秒级峰值 Top5
SELECT 'T272|' || sec_time || '|' || TO_CHAR(cnt)
  FROM (
    SELECT TO_CHAR(create_time, 'YYYY-MM-DD HH24:MI:SS') AS sec_time, COUNT(*) AS cnt
      FROM IBS_COM.COM_PRODUCT_ORDER
     WHERE business_code = 'ChangeSupplementOffering'
       AND create_time >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND create_time <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
     GROUP BY TO_CHAR(create_time, 'YYYY-MM-DD HH24:MI:SS')
  ) t
 ORDER BY cnt DESC, sec_time
 LIMIT 5;
```

#### `T28`（com，订单数量分布）
```sql
-- 2.8 最近 N 天订单数量分布（默认近 3 天；按天 × business_code，窗口与 --api-days 对齐）
SELECT 'T28|' || TO_CHAR(STAT_DATE, 'YYYY-MM-DD')
    || '|' || TO_CHAR(ALL_ORDERS) || '|' || TO_CHAR(COMPLETED)
    || '|' || TO_CHAR(SUBSCRIBE) || '|' || TO_CHAR(NORMAL_PREPAID)
    || '|' || TO_CHAR(CHANGE_PRIMARY_OFFER) || '|' || TO_CHAR(CHANGE_SUPPLEMENT_OFFER)
    || '|' || TO_CHAR(PREPAY2POSTPAY) || '|' || TO_CHAR(POSTPAY2PREPAY)
    || '|' || TO_CHAR(TRANSFER) || '|' || TO_CHAR(NUMBER_CLAIM)
    || '|' || TO_CHAR(STAY_WITH_US) || '|' || TO_CHAR(CHANGE_SIM)
    || '|' || TO_CHAR(CHANGE_NUMBER) || '|' || TO_CHAR(DEACTIVE)
    || '|' || TO_CHAR(OTHER_BIZ)
    || '|' || NVL(TO_CHAR(SUCCESS_RATE_PCT), '-')
  FROM (
    SELECT TRUNC(o.CREATE_TIME, 'dd') AS STAT_DATE,
           COUNT(*) AS ALL_ORDERS,
           SUM(CASE WHEN o.STATUS = 'completed' THEN 1 ELSE 0 END) AS COMPLETED,
           SUM(CASE WHEN o.BUSINESS_CODE = 'NewInstall'               THEN 1 ELSE 0 END) AS SUBSCRIBE,
           SUM(CASE WHEN o.BUSINESS_CODE = 'SubscribeNormalPrepaid'   THEN 1 ELSE 0 END) AS NORMAL_PREPAID,
           SUM(CASE WHEN o.BUSINESS_CODE = 'ChangePrimaryOffering'    THEN 1 ELSE 0 END) AS CHANGE_PRIMARY_OFFER,
           SUM(CASE WHEN o.BUSINESS_CODE = 'ChangeSupplementOffering' THEN 1 ELSE 0 END) AS CHANGE_SUPPLEMENT_OFFER,
           SUM(CASE WHEN o.BUSINESS_CODE = 'Prepay2Postpay'           THEN 1 ELSE 0 END) AS PREPAY2POSTPAY,
           SUM(CASE WHEN o.BUSINESS_CODE = 'Postpay2Prepay'           THEN 1 ELSE 0 END) AS POSTPAY2PREPAY,
           SUM(CASE WHEN o.BUSINESS_CODE = 'transferSubscriber'       THEN 1 ELSE 0 END) AS TRANSFER,
           SUM(CASE WHEN o.BUSINESS_CODE = 'serviceNumberClaim'       THEN 1 ELSE 0 END) AS NUMBER_CLAIM,
           SUM(CASE WHEN o.BUSINESS_CODE = 'StayWithUs'               THEN 1 ELSE 0 END) AS STAY_WITH_US,
           SUM(CASE WHEN o.BUSINESS_CODE = 'ChangeSIMCard'            THEN 1 ELSE 0 END) AS CHANGE_SIM,
           SUM(CASE WHEN o.BUSINESS_CODE = 'ChangeSubIdentity'        THEN 1 ELSE 0 END) AS CHANGE_NUMBER,
           SUM(CASE WHEN o.BUSINESS_CODE = 'MandatoryDropSubs'        THEN 1 ELSE 0 END) AS DEACTIVE,
           SUM(CASE WHEN o.BUSINESS_CODE NOT IN (
                     'NewInstall', 'SubscribeNormalPrepaid', 'ChangePrimaryOffering',
                     'ChangeSupplementOffering', 'Prepay2Postpay', 'Postpay2Prepay',
                     'transferSubscriber', 'serviceNumberClaim', 'StayWithUs',
                     'ChangeSIMCard', 'ChangeSubIdentity', 'MandatoryDropSubs')
                    THEN 1 ELSE 0 END) AS OTHER_BIZ,
           ROUND(SUM(CASE WHEN o.STATUS = 'completed' THEN 1 ELSE 0 END) * 100.0 / NULLIF(COUNT(*), 0), 2) AS SUCCESS_RATE_PCT
      FROM IBS_COM.COM_PRODUCT_ORDER o
     WHERE o.CREATE_TIME >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND o.CREATE_TIME <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
     GROUP BY TRUNC(o.CREATE_TIME, 'dd')
  ) t
 ORDER BY STAT_DATE;
```

#### `T29`（com，订单渠道分布）
```sql
-- 2.9 最近 N 天订单渠道分布（按天 × channel；14 类渠道 + NULL/空值；窗口与 --api-days 对齐）
SELECT 'T29|' || TO_CHAR(STAT_DATE, 'YYYY-MM-DD')
    || '|' || TO_CHAR(TOTAL_ORDERS)
    || '|' || TO_CHAR(VASUSSD) || '|' || TO_CHAR(ATMMW)
    || '|' || TO_CHAR(BUSINESS_HALL) || '|' || TO_CHAR(MTNDEALER)
    || '|' || TO_CHAR(MTNWEBAPP) || '|' || TO_CHAR(WEB)
    || '|' || TO_CHAR(CMS) || '|' || TO_CHAR(MTNCRM)
    || '|' || TO_CHAR(BMH) || '|' || TO_CHAR(IVR)
    || '|' || TO_CHAR(THIRDINTER) || '|' || TO_CHAR(FRAUD)
    || '|' || TO_CHAR(COLLECTION) || '|' || TO_CHAR(UNKNOWN_NULL)
  FROM (
    SELECT TRUNC(o.CREATE_TIME, 'dd') AS STAT_DATE,
           COUNT(*) AS TOTAL_ORDERS,
           SUM(CASE WHEN o.CHANNEL = 'VASUSSD'       THEN 1 ELSE 0 END) AS VASUSSD,
           SUM(CASE WHEN o.CHANNEL = 'ATMMW'         THEN 1 ELSE 0 END) AS ATMMW,
           SUM(CASE WHEN o.CHANNEL = 'Business Hall' THEN 1 ELSE 0 END) AS BUSINESS_HALL,
           SUM(CASE WHEN o.CHANNEL = 'MTNDealer'     THEN 1 ELSE 0 END) AS MTNDEALER,
           SUM(CASE WHEN o.CHANNEL = 'MTNWebAPP'     THEN 1 ELSE 0 END) AS MTNWEBAPP,
           SUM(CASE WHEN o.CHANNEL = 'Web'           THEN 1 ELSE 0 END) AS WEB,
           SUM(CASE WHEN o.CHANNEL = 'CMS'           THEN 1 ELSE 0 END) AS CMS,
           SUM(CASE WHEN o.CHANNEL = 'MTNCRM'        THEN 1 ELSE 0 END) AS MTNCRM,
           SUM(CASE WHEN o.CHANNEL = 'BMH'           THEN 1 ELSE 0 END) AS BMH,
           SUM(CASE WHEN o.CHANNEL = 'IVR'           THEN 1 ELSE 0 END) AS IVR,
           SUM(CASE WHEN o.CHANNEL = 'ThirdInter'    THEN 1 ELSE 0 END) AS THIRDINTER,
           SUM(CASE WHEN o.CHANNEL = 'Fraud'         THEN 1 ELSE 0 END) AS FRAUD,
           SUM(CASE WHEN o.CHANNEL = 'Collection'    THEN 1 ELSE 0 END) AS COLLECTION,
           SUM(CASE WHEN o.CHANNEL IS NULL OR TRIM(o.CHANNEL) = '' THEN 1 ELSE 0 END) AS UNKNOWN_NULL
      FROM IBS_COM.COM_PRODUCT_ORDER o
     WHERE o.CREATE_TIME >= TO_DATE('${API_START}', '${SQL_DT_FMT}')
       AND o.CREATE_TIME <  TO_DATE('${WIN_END}', '${SQL_DT_FMT}')
     GROUP BY TRUNC(o.CREATE_TIME, 'dd')
  ) t
 ORDER BY STAT_DATE;
```

#### `T30`（com，各渠道 TOP10 业务，固定当天）
```sql
-- 2.10 各渠道 TOP10 业务类型（当天；按 channel；占比 = 该业务单量 / 当天该渠道总量）
WITH base AS (
    SELECT TRUNC(o.CREATE_TIME, 'dd') AS STAT_DATE,
           NVL(o.CHANNEL, '(NULL)') AS CHANNEL,
           o.BUSINESS_CODE,
           COUNT(*) AS CNT
      FROM IBS_COM.COM_PRODUCT_ORDER o
     WHERE o.CREATE_TIME >= TRUNC(SYSDATE)
       AND o.CREATE_TIME <  TRUNC(SYSDATE) + 1
     GROUP BY TRUNC(o.CREATE_TIME, 'dd'), NVL(o.CHANNEL, '(NULL)'), o.BUSINESS_CODE
),
ranked AS (
    SELECT b.*,
           SUM(CNT) OVER (PARTITION BY STAT_DATE, CHANNEL) AS CH_TOTAL,
           ROW_NUMBER() OVER (PARTITION BY STAT_DATE, CHANNEL ORDER BY CNT DESC, BUSINESS_CODE) AS RN
      FROM base b
)
SELECT 'T30|' || TO_CHAR(STAT_DATE, 'YYYY-MM-DD') || '|' || CHANNEL || '|' || TO_CHAR(CH_TOTAL)
    || '|' || NVL(TOP1, '-') || '|' || NVL(TOP2, '-') || '|' || NVL(TOP3, '-')
    || '|' || NVL(TOP4, '-') || '|' || NVL(TOP5, '-') || '|' || NVL(TOP6, '-')
    || '|' || NVL(TOP7, '-') || '|' || NVL(TOP8, '-') || '|' || NVL(TOP9, '-')
    || '|' || NVL(TOP10, '-')
  FROM (
    SELECT STAT_DATE, CHANNEL, CH_TOTAL,
           MAX(CASE WHEN RN = 1  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP1,
           MAX(CASE WHEN RN = 2  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP2,
           MAX(CASE WHEN RN = 3  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP3,
           MAX(CASE WHEN RN = 4  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP4,
           MAX(CASE WHEN RN = 5  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP5,
           MAX(CASE WHEN RN = 6  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP6,
           MAX(CASE WHEN RN = 7  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP7,
           MAX(CASE WHEN RN = 8  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP8,
           MAX(CASE WHEN RN = 9  THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP9,
           MAX(CASE WHEN RN = 10 THEN NVL(BUSINESS_CODE, '(NULL)') || '(' || CNT || ', ' || ROUND(CNT * 100.0 / CH_TOTAL, 1) || '%)' END) AS TOP10
      FROM ranked
     WHERE RN <= 10
     GROUP BY STAT_DATE, CHANNEL, CH_TOTAL
  ) x
 ORDER BY CH_TOTAL DESC, CHANNEL;
```

#### `S31`（smc，Shop 总览）
```sql
-- 3.1 Shop 总览
SELECT 'S31|' || TO_CHAR(COUNT(*))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '1' AND stateflag = '0' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '0' AND stateflag = '0' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN stateflag IS NULL OR stateflag <> '0' THEN 1 ELSE 0 END), 0))
  FROM IBS_SMC.SYS_SHOP;
```

#### `S32`（smc，Shop 状态分布）
```sql
-- 3.2 Shop 状态分布
SELECT 'S32|' || NVL(status, '(null)') || '|' || NVL(stateflag, '(null)') || '|' || TO_CHAR(COUNT(*))
  FROM IBS_SMC.SYS_SHOP
 GROUP BY status, stateflag
 ORDER BY status, stateflag
 LIMIT 200;
```

#### `O41`（smc，Offer 总览）
```sql
-- 4.1 Offer 总览（stateflag='0'；实测 be_id 条件命中 0 行，按附件提示去掉该过滤）
SELECT 'O41|' || TO_CHAR(COUNT(*))
    || '|' || TO_CHAR(COUNT(DISTINCT code))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '1' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '0' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '2' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN status = '3' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN is_primary_offer = 'Y' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN is_primary_offer = 'N' THEN 1 ELSE 0 END), 0))
    || '|' || TO_CHAR(NVL(SUM(CASE WHEN is_primary_offer IS NULL OR is_primary_offer NOT IN ('Y','N') THEN 1 ELSE 0 END), 0))
  FROM IBS_UPC.CPC_OFFER
 WHERE stateflag = '0';
```

#### `O42`（smc，Offer 分布）
```sql
-- 4.2 Offer 分布（状态 / 主附 / 业务类型 / 付款方式）
SELECT 'O42|' || NVL(status, '(null)') || '|' || NVL(is_primary_offer, '(null)')
    || '|' || NVL(REPLACE(business_type, '|', '/'), '(null)')
    || '|' || NVL(REPLACE(payment_mode, '|', '/'), '(null)')
    || '|' || TO_CHAR(COUNT(*))
  FROM IBS_UPC.CPC_OFFER
 WHERE stateflag = '0'
 GROUP BY status, is_primary_offer, business_type, payment_mode
 ORDER BY status, is_primary_offer, business_type, payment_mode
 LIMIT 500;
```

---

## 三、时间窗口

| 窗口 | 默认 | 说明 |
|---|---|---|
| 主观察窗口 | 最近 30 天（右边界 = 今天 00:00:00，左边界 = 右边界 − 30 天） | `--days N` / `-s` `-e` / `-d` 调整；用于任务命名、报告头与文档中的说明 |
| **API 明细窗口** | **最近 3 天**（右边界 = 今天 00:00:00，左边界 = 右边界 − 3 天） | `--api-days N`（`0` = 跟随主窗口）；**com 库全部指标（2.1~2.9）与 P12/T271/T272/T28/T29 统一使用**；报告/邮件标题均动态带实际天数与起止时间 |
| T30 窗口 | 当天（数据库 `TRUNC(SYSDATE) ~ TRUNC(SYSDATE)+1`） | 固定当天，与上面两个窗口无关 |

- 窗口边界一律左闭右开；默认窗口由脚本用本机 `date` 计算后以 `TO_DATE('...','YYYY-MM-DD HH24:MI:SS')` 写入 SQL（不使用 `SYSDATE`，T30 除外）
- 跨度过大保护：> 92 天直接拒绝执行；> 40 天给出警告

---

## 四、参数与用法

### 4.1 参数表

| 参数 | 说明 | 默认 |
|---|---|---|
| `-d yyyyMMdd` | 以该日为基准日（右边界 = 次日 00:00），同时改 TASKNAME 日期 | 今天 |
| `--days N` | 主观察窗口天数 | 30 |
| `-s` / `-e` | 指定窗口起止（`YYYY-MM-DD HH:MM:SS` 或 `yyyyMMdd`），可只给其一 | — |
| `--api-days N` | API 明细窗口天数（com 2.1~2.9 与 P12），`0` = 跟随主窗口 | 3 |
| `--be ID` | BE_ID（用户表/Offer SQL 使用） | 101 |
| `--schema csa,com,smc` | 只采集指定库 | 全部 |
| `--db "别名\|IP"` | 覆盖某库 IP（可多次） | b 节点默认值 |
| `-r "a@x.com;b@y.com"` | 覆盖收件人（优先级：`-r` > 环境变量 `RECP_TO` > `config.env` 的 `RECP_LIST`） | `RECP_LIST` |
| `-m` | 只生成报告/打包，不发信 | 发信 |
| `-n` / `--dry-run` | 只打印窗口、实例、检查项，不连库不写文件 | — |
| `-p N` | 历史任务目录保留天数 | `KEEP_DAYS`（3） |
| `--no-prune` | 不清理历史目录 | — |
| `--keep-old` | 保留同名任务目录旧文件（默认清空重建） | — |
| `--mail-retry N` | 发信重试次数（仅 rc=2/3/4 重试） | 5 |
| `--mail-retry-interval SEC` | 重试间隔秒数 | 300 |
| `-h` | 帮助 | — |

### 4.2 常用命令

```bash
cd /home/bservice/scripts
./generateCRMCapacity.sh -n                      # 试运行：看窗口/实例/检查项
./generateCRMCapacity.sh -m                      # 只生成报告与打包，不发信（排障用）
./generateCRMCapacity.sh                         # 默认：主窗口 30 天 / API 窗口 3 天，三库并行，HTML + 发信
./generateCRMCapacity.sh --api-days 7            # API 指标（2.1~2.9/P12）改看近 7 天
./generateCRMCapacity.sh --api-days 0            # API 指标跟随主窗口（--days）
./generateCRMCapacity.sh -r "a@x.com;b@y.com"    # 临时覆盖收件人
./generateCRMCapacity.sh --schema com -m         # 只采 com 库、不发信
./generateCRMCapacity.sh --db "csa|10.11.139.114" -n   # 覆盖 csa 到 a 节点（先试运行确认）
```

---

## 五、产物目录

`/home/bservice/email/A7_Zain_CRM_Capacity_Report_<执行日yyyyMMdd>/`

```
├── capacity/
│   ├── capacity_report_<日期>.html     # 完整评估报告（浏览器打开）
│   ├── capacity_all.tsv                # 全部指标明细（alias \t check \t 字段...）
│   ├── capacity_csa.tsv / _com.tsv ... # 单库明细（按库别名）
│   ├── api_min_com.tsv                 # P12 分钟桶原始明细（不进附件）
│   ├── api_peak_com.tsv                # P12 日秒级 Top5 原始明细（不进附件）
│   ├── api_derived.tsv                 # 2.2~2.6 派生指标
│   ├── csa_c1a_raw.tsv                 # C1A 原始分组（供本地拆表）
│   ├── status.tsv                      # 每库每检查项状态：OK / PARTIAL / NODATA / ERROR / FAIL
│   ├── timings.tsv                     # 每条 SQL 耗时（alias \t check \t 秒）
│   └── raw/
│       ├── <库>_<检查项>.txt            # 0 行/报错时的原始输出（含 GS-xxxxx）
│       └── <库>_FATAL.txt               # ssh/zsql 连接失败原因
├── email_body_<日期>.html              # 邮件正文（3 列指标卡片 + 要点 + TOP10 并排两列）
├── A7_Zain_CRM_Capacity_Report_<日期>.zip  # 附件（报告 + TSV；不含 log/ 与原始桶文件）
└── log/A7_Zain_CRM_Capacity_Report_<日期>.log  # 完整执行日志（含耗时排行与 SMTP 段）
```

- 同名任务重跑：先归档上一轮日志到 `${EMAIL_BASE}/.prevlog/`，再清空任务目录重建（`--keep-old` 可保留）
- 历史清理：默认删除 `EMAIL_BASE` 下超过 `KEEP_DAYS`（3）天的 `A7_Zain_CRM_Capacity_Report_*` 目录
- 单实例锁：`/tmp/generateCRMCapacity.lock`

---

## 六、邮件说明

- 标题：`A7 ZAIN CRM CAPACITY <执行日yyyyMMdd>`
- 正文：HTML
  - 顶部：窗口 / API 明细窗口 / BE_ID / 生成时间
  - 指标区：**3 列 × 5 行** 卡片（用户总数/有效/在网/激活，物理 SIM/eSIM，API 平均 TPS、峰值 1 分钟、峰值 1 秒，平均耗时、P95、成功率，平均并发，启 Shop，已发布 Offer）
  - 要点：用户状态构成、SIM、API、Shop、Offer 摘要
  - **并排两列（整行 100%）**：左「渠道订单量 TOP10（近 X 天合计：起 ~ 止）」；右「各渠道 TOP10 业务类型（当天 YYYY-MM-DD）」，每条业务 `<br>` 分行
  - 采集异常：非 OK 项以红色标签列出
  - 附件说明与任务名
- 收件人：`config.env` 的 `RECP_LIST`（分号拼成 `RECP_TO`）；`-r` 可临时覆盖且不影响配置
- 附件：zip 优先，缺 `zip` 自动回退 `tar.gz`；正文与附件经 `smtp_send_mail.sh` 发送

---

## 七、性能与已知情况

三库**并行**执行（csa/com/smc 各自独立子进程）；com 内按以下顺序串行：
`E15 → T211 → T212 → P12 各日分片 → T271 → T272 → T28 → T29 → T30`。

参考耗时（2026-12-27，API 窗口 3 天，com 209s 为关键路径）：

| 检查项 | 耗时 | 备注 |
|---|---:|---|
| com T212 | 106s | 3 天全量 P95 排序，最慢 |
| com T211 | 69s | 各接口 P95 |
| csa C1A | 28s | 一次扫描替代原来 4 条（~59s） |
| com P12 | 24s（3 条） | P1+P2 合并单日单条后 |
| com T28 / T29 / T271 / T272 | 4s / 3s / 1s / 1s | — |
| com T30 / E15 / smc 全部 | 0s | — |

- 每次执行后日志会打印「各 SQL 耗时（按 库·检查项 汇总）」；明细见 `capacity/timings.tsv`，用于定位慢查询
- 历史尝试：T211+T212 合并单查 `T21` 在 85 上曾报错（`TO_NUMBER(... DEFAULT ... ON CONVERSION ERROR)` / `ROLLUP+GROUPING` / 多分区 `PERCENTILE_CONT` 组合不确定），已回退为两条已验证 SQL；若后续要合并需先拿到 `GS-xxxxx` 错误码
- T211/T212 的 P95 为 `PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY cost_ms)`；耗时列 `cost_milliseconds` 仅当 `regexp_like(...,'^[0-9]+$')` 时参与计算

---

## 八、crontab 配置（每天 08:15 执行）

在 **`bservice`** 用户下配置（脚本需要其 `~/.ssh` 内的 omm 免密互信；不要放 root 的 crontab）：

```cron
# A7 ZAIN CRM 容量评估日报（每天 08:15，三库并行；日志追加到 capacity_cron.log）
15 8 * * * /home/bservice/scripts/generateCRMCapacity.sh >> /home/bservice/email/capacity_cron.log 2>&1
```

安装/核对：

```bash
crontab -e
crontab -l | grep generateCRMCapacity
# 手工验证同命令：
/home/bservice/scripts/generateCRMCapacity.sh >> /home/bservice/email/capacity_cron.log 2>&1
tail -50 /home/bservice/email/capacity_cron.log
```

说明：
- 脚本内已补全 PATH、使用绝对路径，cron 环境可直接跑；`config.env` 从 `/home/bservice/scripts/config.env` 自动加载（收件人取 `RECP_LIST`）
- 如需 cron 固定收件人：在命令行追加 `-r "a@x.com;b@y.com"`（优先级高于 `RECP_LIST`）
- 同名任务按天生成（`A7_Zain_CRM_Capacity_Report_<yyyyMMdd>`），同一天重跑会覆盖重建；历史目录超 3 天自动清理（`KEEP_DAYS`）
- 用 `flock` 防 cron 与手工并发；建议保留注释行便于识别

---

## 九、口径速查

- **用户状态**：`1`=Idle、`2`=Active、`3`=Bar、`4`=Suspend、`8`=PreDeactivate、`9`=Deactivate；有效=非 8/9（排除 NULL）；在网=2/3/4；激活=2
- **SIM_TYPE 归一化**：去 `- _ 空格 . /` 转大写；`ESIM/FREEESIM`→eSIM；`SIM/USIM/FREESIM/SIMCARD/PHYSICALSIM`→物理 SIM；空→`0_UNKNOWN`；其余→`9_OTHER`
- **API**：仅开放接口 `getSubscriberMask` / `changeSupplementaryOffering`，数据源 `IBS_COM.API_MESSAGE_LOG`（切面异步落库、按请求计数）；平均 TPS 分母为 API 窗口秒数 `API_WINSEC`；P12 的分钟桶/当日秒级 Top5 以 `/*+ MATERIALIZE */` 物化一次扫描
- **订单**：`IBS_COM.COM_PRODUCT_ORDER`；`T28` 按天 × `BUSINESS_CODE`（12 项 + 其他 + `SUCCESS_RATE_PCT`=completed/total）；`T29` 按天 × 14 类 `CHANNEL` + `UNKNOWN_NULL`；`T30` 固定当天，每渠道按业务量取 Top10，占比 = 业务单量 / 当天该渠道总量
- **Shop**：`IBS_SMC.SYS_SHOP`；有效=`STATEFLAG '0'`，启用=有效且 `STATUS '1'`，停用=有效且 `STATUS '0'`
- **Offer**：`IBS_UPC.CPC_OFFER`，`STATEFLAG '0'`；`STATUS` 0 草稿 / 1 发布 / 2 暂停 / 3 下架；`IS_PRIMARY_OFFER` Y 主 / N 附（实测 `be_id='101'` 命中 0 行，O41/O42 不加 `be_id` 过滤）

---

## 十、排障

1. 先看 `log/...log` 末尾汇总：实例结果、检查项计数、各 SQL 耗时排行、邮件状态
2. 某库/某项失败：看 `capacity/status.tsv`
   - `ERROR`：SQL 报错 → `capacity/raw/<库>_<检查项>.txt` 有 `GS-xxxxx` 原文
   - `FAIL`：ssh/zsql 连不上或会话中断 → `raw/<库>_FATAL.txt` / 日志 `[FAIL]`
   - `NODATA`：查询成功但 0 行（窗口无数据或过滤无匹配，不算失败）
   - `PARTIAL`：多项查询（如 P12 分片）部分分片异常
3. 发信失败：日志 SMTP 段有完整会话；rc=2/3/4 自动重试（间隔/次数可调）；rc=1 为参数/环境问题不重试；报告与附件已在任务目录可手工补发
4. 报告渲染失败：检查 `email_body_*.html` / `capacity_report_*.html` 是否非空；`bash -n generateCRMCapacity.sh` 校验语法（改过脚本后）
5. 时间显示不对：确认 85 与数据库服务器时区一致；`-n` 会打印脚本计算出的主窗口与 API 窗口

---

## 十一、变更记录

| 日期 | 说明 |
|---|---|
| 2026-12-27 | 初版：C1A 四合一、P12 分钟桶+秒级 Top5 单查、T28/T29/T30、三库并行、逐条 SQL 耗时、3 列邮件卡片、T29/T30 TOP10（报告 2.9.1 与邮件并排两列）、`--api-days` 默认 3 天、`-r` 覆盖收件人；T211/T212 保持两条（此前合并 T21 在 85 报错已回退） |

# FAQ: "OS User Password Expires" Alert — Triage and Remediation Guide

Applies to: A7 ZAIN CRM project nodes (PR / UAT / PROD), Linux (RedHat / CentOS / Kylin family)
Alert sample: `Hostname=CSApp-pr-k8p03, Host Ip=10.11.144.109, User=omcsftp`
Last updated: 2026-11-29
Language: **English** (Chinese version: [`FAQ_OS_User_Password_Expires_zh.md`](./FAQ_OS_User_Password_Expires_zh.md))

---

## 0. One-Minute Summary

**This alert is not a false positive in 99% of cases.** It is an early notice that an OS account's
password will expire within N days (typically 7). Left alone it escalates from "password expired" to
"grace period over" to "account locked" — a hard outage for non-interactive consumers.

Principles:

1. **Read before you write.** Use `chage -l` / `/etc/shadow` to confirm how many days are actually left.
2. **Extend rather than rotate, whenever possible.** `chage -d $(date +%F)` resets the clock without
   weakening the security baseline or breaking any pipeline.
3. **Rotate only when rotation is genuinely required.** Changing the password breaks every script,
   cron job and peer system that uses the account — all of them must be updated in the same change.

---

## 1. What This Alert Actually Means

| Item | Description |
|---|---|
| Trigger condition | `password expiry date − today ≤ warn` days (here `warn=7`, i.e. alerts start 7 days ahead) |
| Underlying data | `/etc/shadow` field 5 (`PASS_MAX_DAYS`) + field 3 (`PASS_CHANGE`, last change day) |
| Direct impact | After expiry, login/auth demands an immediate password change; non-interactive paths (SFTP / expect / cron / app connections) fail outright |
| Knock-on impact | After a further `inactive` days (here 30), the account is locked and requires root to unlock |
| Typical accounts | `omcsftp` (log collection / SFTP channel), `bservice` (ops execution), database OS users |

> Do not read this as "the password policy is misconfigured". `max=365` is a normal baseline; the alert
> simply means the counter has reached its tail.

---

## 2. Triage: What Is the Current Password Policy

### 2.1 Option 1: `chage -l` (human-readable, the quickest)

```bash
sudo chage -l omcsftp
```

Watch these lines:

```
Last password change                                    : Dec 04, 2025
Password expires                                        : Dec 04, 2026
Password inactive                                       : Jan 03, 2027
Account expires                                         : never
Minimum number of days between password change          : 7
Maximum number of days between password change          : 365
Number of days of warning before password expires       : 7
```

- `Password expires` is a **computed result**; `never` means no expiry.
- `Password inactive` is the lock date.
- Querying another user's policy as non-root fails on permissions — **`sudo` is mandatory**.

### 2.2 Option 2: Read `/etc/shadow` directly (most accurate, script-friendly)

```bash
sudo awk -F: '$1=="omcsftp"{print "last_change="$3, "min="$4, "max="$5, "warn="$6, "inactive="$7, "acct_expire="$8}' /etc/shadow
```

`/etc/shadow` fields (colon-separated):

| Field | Example | Meaning |
|---|---|---|
| 1 | `omcsftp` | User name |
| 2 | `$6$...` | Hashed password; `!!` / `*` means unset or locked |
| **3** | `20426` | **Last password change**, in days since 1970-01-01 |
| 4 | `7` | Minimum days between changes (`min`) — cannot change twice on the same day |
| **5** | `365` | **Maximum password age (`max`)** — the policy itself |
| **6** | `7` | Days of advance warning before expiry (`warn`) |
| 7 | `30` | Grace days after expiry (`inactive`); account locks when exhausted |
| 8 | empty | Account expiry date; empty = never expires |

**The key formula:**

```
Password expiry = last password change (field 3) + max age (field 5)
```

So "changing `max` without touching `last_change`" is **not** "restarting the clock from today".
This is the single most common trap.

### 2.3 Converting the epoch-day value into a date

```bash
# field 3 = 20426:
date -u -d @$((20426*86400)) +%F
# -> 2025-12-04

# Expiry date and days remaining:
LC=20426; MAX=365
echo "last change : $(date -u -d @$((LC*86400)) +%F)"
echo "expiry      : $(date -u -d @$(((LC+MAX)*86400)) +%F)"
echo "days left   : $(( LC+MAX - $(date -u +%s)/86400 ))"
```

> Always use `date -u`. Local time is off by the UTC offset and will produce an off-by-one-day error
> when the calculation crosses a date boundary.

### 2.4 Check the system-wide defaults (isolated case vs. fleet-wide)

```bash
grep -E '^PASS_(MAX|MIN|WARN)_DAYS' /etc/login.defs
```

Note: `/etc/login.defs` applies to **newly created users only**. Existing users already have their
values frozen in `/etc/shadow` and must be handled one by one with `chage -M`.

---

## 3. Remediation: Three Options, Ordered by Blast Radius

### Option A (recommended): Reset the clock — no password change, no baseline weakening

```bash
# Move "last password change" to today -> expiry becomes today + 365
sudo chage -d $(date +%F) omcsftp
```

- **Pros**: No password change → SFTP / expect / cron collection pipelines are **completely unaffected**;
  `max=365` is preserved, so the security baseline is not weakened.
- **Cost**: It is a "pseudo-rotation" — the actual secret is unchanged. That is a concession against the
  intent of periodic rotation, but it is far easier to defend in an audit than `99999`.
- **Best for**: channel and collection accounts in PROD/UAT where rotation is expensive.

### Option B (usable with approval): Lengthen the maximum age

```bash
# Extend to two years
sudo chage -M 730 omcsftp

# Or never expire (gives up rotation entirely; customer security audit will flag it)
sudo chage -M 99999 omcsftp
```

- **Caution**: after changing `max`, expiry = **original `last_change` + new `max`** — which may still
  be in the past. If the account has already expired, pair it with `chage -d`.
- **Not recommended** to use `99999` on a customer production system without written exemption.

### Option C (compliant but riskiest): Actually rotate the password

```bash
sudo passwd omcsftp
```

- `last_change` is set to today automatically and expiry is recomputed as today + 365.
- **Side effect**: every credential referencing this account is invalidated. Before running it, list all
  consumers and update them in the same window:
  - expect-based inspection scripts on all 41 nodes
  - cron jobs for collection / push
  - application connection strings, SFTP peer whitelists, credential vaults
- **One missed consumer = a broken data pipeline.** Do not proceed without a complete inventory.

### Option comparison

| Option | Command | Resulting expiry | Pipeline risk | Weakens baseline | Rating |
|---|---|---|---|---|---|
| A Reset the clock | `chage -d $(date +%F)` | today + max | none | no | ★★★★★ |
| B Lengthen max age | `chage -M 730` / `99999` | old change day + new max | none | yes | ★★☆ |
| C Rotate password | `passwd` | today + max | **high** | no | ★★★ (when compliance requires) |

### Related: account expiry (not the same as password expiry)

```bash
sudo chage -E -1 omcsftp     # account never expires (field 8 cleared)
```

If `chage -l` shows a real date for `Account expires` instead of `never`, that is account-level expiry.
Password settings will not fix it — use `-E`.

---

## 4. Verification: Always Read Back, Never Assume

```bash
sudo chage -l omcsftp | grep -Ei 'last password|maximum|password expires|inactive'
```

**Expected output (Option A executed on 2026-11-29):**

```
Last password change                                    : Nov 29, 2026
Maximum number of days between password change          : 365
Password expires                                        : Nov 29, 2027
Password inactive                                       : Dec 29, 2027
```

Cross-check `/etc/shadow` as well:

```bash
sudo awk -F: '$1=="omcsftp"{print $3, $5}' /etc/shadow
# field 3 must equal today's epoch day:
date -u +%s | awk '{print int($1/86400)}'
```

Both must agree. **`chage -l` alone is not sufficient** — some hardening scripts rewrite `/etc/shadow`
behind your back.

---

## 5. Real Case (2026-11-29)

**Alert**: `Hostname=CSApp-pr-k8p03, Host Ip=10.11.144.109, User=omcsftp`

**Triage result**:

```
last_change=20426  min=7  max=365  warn=7  inactive=30  acct_expire=
```

Converted: last change 2025-12-04, expiry **2026-12-04**, **5 days** remaining; the 7-day warning window
opened on 2026-11-27, so the alert is genuine. If untouched, the password expires on 2026-12-04 and the
account locks on 2027-01-03.

**Action taken**: Option A

```bash
sudo chage -d $(date +%F) omcsftp
sudo chage -l omcsftp | grep -Ei 'password expires|maximum'
```

**Result**: expiry pushed to 2027-11-29, `max` still 365, zero impact on collection pipelines.

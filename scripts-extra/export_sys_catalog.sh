#!/usr/bin/env bash
# =============================================================================
# export_sys_catalog.sh
#   用途：探测 SYS 用户下的全部对象，并把表数据导出成 TSV，最终打包取回本地
#   环境：GaussDB 100 (Zengine)，需在数据库节点上以 omm 身份执行
#   只读：脚本不执行任何 DDL/DML，仅 SELECT
#
# 用法（在数据库节点上，如 pr-db-smc-a）：
#   chmod +x export_sys_catalog.sh
#
#   ./export_sys_catalog.sh --mode list                 # 只导对象/列清单（推荐先跑这个）
#   ./export_sys_catalog.sh --mode data                 # 清单 + 表数据
#   ./export_sys_catalog.sh --mode data --prefix SYS_ADM_   # 只导数据字典族
#   ./export_sys_catalog.sh --mode data --tables SYS_ADM_TABLES,SYS_ADM_INDEXES
#   ./export_sys_catalog.sh --dry-run --mode data       # 只打印将要执行的 SQL，不执行
#
# 用法（在 Windows / Git Bash 上，把产物拉回本地）：
#   ./export_sys_catalog.sh --pull bservice@10.11.139.85:/home/bservice/export/sys_catalog_xxx.tar.gz
#
# 常用参数：
#   --out DIR          输出根目录（默认 ./export）
#   --inst NAME        实例标签，进目录名（默认取 hostname）
#   --max-rows N       单表行数上限，超过则跳过（默认 200000；--force 可突破）
#   --timeout N        单条查询超时秒数（默认 300）
#   --include-internal 连 SYS 的内部/系统表一起导（默认只导非 $ 结尾的常规对象）
#   --dry-run          只打印 SQL
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ---------- 默认参数 ----------
MODE="list"
OUT_ROOT="./export"
INST="$(hostname -s 2>/dev/null || echo unknown)"
PREFIX=""
TABLES=""
MAX_ROWS=200000
Q_TIMEOUT=300
FORCE=0
INCLUDE_INTERNAL=0
DRY_RUN=0
PULL_SRC=""
ZS="${ZS:-/opt/gaussdb/app/zengine/bin/zsql}"
DBUSER_CONN="${DBUSER_CONN:-/ as SYSDBA}"

# 字段分隔符：CHR(1)，几乎不可能出现在业务数据里
FSEP=$'\001'

# ---------- 日志 ----------
TS() { date '+%Y-%m-%d %H:%M:%S'; }
log()  { printf '[%s] %s\n' "$(TS)" "$*"; }
warn() { printf '[%s] WARN  %s\n' "$(TS)" "$*" >&2; }
die()  { printf '[%s] ERROR %s\n' "$(TS)" "$*" >&2; exit 1; }

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

# ---------- 参数解析 ----------
while [ $# -gt 0 ]; do
  case "$1" in
    --mode)             MODE="${2:-}"; shift 2 ;;
    --out)              OUT_ROOT="${2:-}"; shift 2 ;;
    --inst)             INST="${2:-}"; shift 2 ;;
    --prefix)           PREFIX="${2:-}"; shift 2 ;;
    --tables)           TABLES="${2:-}"; shift 2 ;;
    --max-rows)         MAX_ROWS="${2:-}"; shift 2 ;;
    --timeout)          Q_TIMEOUT="${2:-}"; shift 2 ;;
    --zs)               ZS="${2:-}"; shift 2 ;;
    --pull)             PULL_SRC="${2:-}"; shift 2 ;;
    --force)            FORCE=1; shift ;;
    --include-internal) INCLUDE_INTERNAL=1; shift ;;
    --dry-run)          DRY_RUN=1; shift ;;
    -h|--help)          usage ;;
    *) die "未知参数：$1（--help 查看用法）" ;;
  esac
done

# =============================================================================
# 模式 A：本地拉取（Windows / Git Bash）
#   --pull user@host:/path/to/file.tar.gz [--out 本地目录]
# =============================================================================
if [ -n "$PULL_SRC" ]; then
  command -v scp >/dev/null 2>&1 || die "本地没有 scp"
  mkdir -p "$OUT_ROOT"
  log "拉取：$PULL_SRC -> $OUT_ROOT"
  scp -o StrictHostKeyChecking=no "$PULL_SRC" "$OUT_ROOT/" || die "scp 失败，检查 VPN 与网络"
  f="$OUT_ROOT/$(basename "$PULL_SRC")"
  log "已保存：$f（$(du -h "$f" | awk '{print $1}')）"
  case "$f" in
    *.tar.gz|*.tgz)
      log "解包到 $OUT_ROOT/"
      tar -xzf "$f" -C "$OUT_ROOT/" && log "完成：$OUT_ROOT/"
      ;;
  esac
  exit 0
fi

# =============================================================================
# 模式 B：在数据库节点上探测与导出
# =============================================================================
[ "$DRY_RUN" -eq 1 ] || [ -x "$ZS" ] || ZS="$(command -v zsql 2>/dev/null || true)"
[ "$DRY_RUN" -eq 1 ] || [ -n "$ZS" ] || die "找不到 zsql，请用 --zs 指定路径"

RUN_TS="$(date '+%Y%m%d_%H%M%S')"
WORK="$OUT_ROOT/sys_catalog_${INST}_${RUN_TS}"
mkdir -p "$WORK/data" "$WORK/logs" 2>/dev/null || { OUT_ROOT="./export"; WORK="$OUT_ROOT/sys_catalog_${INST}_${RUN_TS}"; mkdir -p "$WORK/data" "$WORK/logs"; }

PROBE_TXT="$WORK/00_probe.txt"
OBJ_TSV="$WORK/01_objects.tsv"
COL_TSV="$WORK/02_columns.tsv"
SUMMARY="$WORK/_summary.txt"
: > "$SUMMARY"

# ---------- 底层执行 ----------
# zq <sql> : 执行查询，去掉 zsql 交互提示符与空行
zq() {
  local sql="$1"
  local raw rc=0
  raw="$(timeout "$Q_TIMEOUT" "$ZS" "$DBUSER_CONN" 2>&1 <<EOF
SET LINESIZE 32767
SET PAGESIZE 0
SET HEADING OFF
SET FEEDBACK OFF
SET LONG 100000
$sql
EOF
)" || rc=$?
  printf '%s\n' "$raw" \
    | sed -e 's/^SQL>[[:space:]]*//' \
          -e '/^[[:space:]]*$/d' \
          -e '/^connected\.$/d' \
          -e '/^ZSQL/d'
  return $rc
}

# probe_view <viewname> : 0=存在 1=不存在
probe_view() {
  local v="$1"
  "$ZS" "$DBUSER_CONN" >/dev/null 2>&1 <<EOF
SELECT 1 FROM $v WHERE 1=0;
EOF
  return $?
}

# =============================================================================
# Step 0：探测本实例有哪些数据字典视图
# =============================================================================
log "Step 0  探测数据字典视图"
{
  echo "实例：$INST"
  echo "时间：$(TS)"
  echo "zsql：$ZS"
  echo
  echo "== 候选视图存在性 =="
} > "$PROBE_TXT"

CANDIDATES="SYS_ADM_TABLES SYS_ADM_TAB_COLUMNS SYS_ADM_INDEXES SYS_ADM_IND_COLUMNS
SYS_ADM_VIEWS SYS_ADM_OBJECTS SYS_ADM_CONSTRAINTS SYS_ADM_CONS_COLUMNS
SYS_ADM_SOURCE SYS_ADM_DEPENDENCIES SYS_ADM_SEQUENCES SYS_ADM_SYNONYMS
SYS_ADM_PART_TABLES SYS_ADM_TAB_PARTITIONS SYS_ADM_PART_KEY_COLUMNS
SYS_ADM_PART_INDEXES SYS_ADM_IND_PARTITIONS SYS_ADM_TAB_SUBPARTITIONS
SYS_ADM_TAB_COL_STATISTICS SYS_ADM_TAB_HISTOGRAMS SYS_ADM_IND_STATISTICS
SYS_ADM_TABLESPACES SYS_ADM_DATA_FILES SYS_ADM_SEGMENTS SYS_ADM_EXTENTS
SYS_ADM_USERS SYS_ADM_ROLES SYS_ADM_TAB_PRIVS SYS_ADM_SYS_PRIVS
SYS_ADM_ROLE_PRIVS SYS_ADM_PROFILES SYS_ADM_TRIGGERS SYS_ADM_TYPES"

OK_VIEWS=""
NO_VIEWS=""
if [ "$DRY_RUN" -eq 1 ]; then
  echo "（--dry-run 跳过探测）" >> "$PROBE_TXT"
else
  for v in $CANDIDATES; do
    if probe_view "$v"; then
      echo "OK   $v" >> "$PROBE_TXT"; OK_VIEWS="$OK_VIEWS $v"
    else
      echo "NO   $v" >> "$PROBE_TXT"; NO_VIEWS="$NO_VIEWS $v"
    fi
  done
fi
OK_CNT=$(echo $OK_VIEWS | wc -w | tr -d ' ')
NO_CNT=$(echo $NO_VIEWS | wc -w | tr -d ' ')
{
  echo
  echo "可用 $OK_CNT 个，不可用 $NO_CNT 个"
  echo "可用：$OK_VIEWS"
  echo "不可用：$NO_VIEWS"
} >> "$PROBE_TXT"
log "  -> 可用 $OK_CNT 个，不可用 $NO_CNT 个（$PROBE_TXT）"

# 依据探测结果确定元数据来源视图
OBJ_VIEW=""
for v in SYS_ADM_TABLES SYS_ADM_OBJECTS; do
  echo " $OK_VIEWS " | grep -q " $v " && OBJ_VIEW="$v" && break
done
COL_VIEW=""
for v in SYS_ADM_TAB_COLUMNS; do
  echo " $OK_VIEWS " | grep -q " $v " && COL_VIEW="$v" && break
done
[ -n "$OBJ_VIEW" ] || warn "未探测到对象清单视图（SYS_ADM_TABLES / SYS_ADM_OBJECTS），Step 1 可能失败"
[ -n "$COL_VIEW" ] || warn "未探测到列表视图 SYS_ADM_TAB_COLUMNS，Step 2/3 将不可用"

# =============================================================================
# Step 1：导出 SYS 用户下的对象清单
# =============================================================================
log "Step 1  导出 SYS 用户对象清单"
PF=""
[ -n "$PREFIX" ] && PF=" AND TABLE_NAME LIKE '${PREFIX}%'"
if [ "$OBJ_VIEW" = "SYS_ADM_OBJECTS" ]; then
  SQL_OBJ="SELECT NVL(OBJECT_TYPE,'?')||CHR(1)||NVL(OBJECT_NAME,'?')||CHR(1)||NVL(STATUS,'?')
FROM SYS_ADM_OBJECTS
WHERE OWNER = 'SYS'${PF}
ORDER BY OBJECT_TYPE, OBJECT_NAME;"
  HDR_OBJ="OBJECT_TYPE${FSEP}OBJECT_NAME${FSEP}STATUS"
else
  # 过滤掉 SYS 内部的 $ 结尾对象与分区子表，避免清单被噪声淹没
  INT_F=""
  [ "$INCLUDE_INTERNAL" -eq 0 ] && INT_F=" AND TABLE_NAME NOT LIKE '%\$%'"
  SQL_OBJ="SELECT NVL(TABLE_NAME,'?')||CHR(1)||NVL(NUM_ROWS,'0')||CHR(1)||NVL(BLOCKS,'0')||CHR(1)||NVL(PARTITIONED,'N')||CHR(1)||NVL(TO_CHAR(LAST_ANALYZED,'YYYY-MM-DD HH24:MI:SS'),'')
FROM SYS_ADM_TABLES
WHERE OWNER = 'SYS'${PF}${INT_F}
ORDER BY TABLE_NAME;"
  HDR_OBJ="TABLE_NAME${FSEP}NUM_ROWS${FSEP}BLOCKS${FSEP}PARTITIONED${FSEP}LAST_ANALYZED"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo "--- Step1 SQL ---"; echo "$SQL_OBJ"; echo
  printf '%s\n' "$HDR_OBJ" > "$OBJ_TSV"
else
  printf '%s\n' "$HDR_OBJ" > "$OBJ_TSV"
  if zq "$SQL_OBJ" >> "$OBJ_TSV" 2>>"$WORK/logs/step1.err"; then
    OBJ_CNT=$(( $(wc -l < "$OBJ_TSV") - 1 ))
    log "  -> $OBJ_CNT 个对象"
    echo "Step1 对象数：$OBJ_CNT" >> "$SUMMARY"
  else
    warn "对象清单导出失败，见 logs/step1.err"
    echo "Step1 对象数：FAILED" >> "$SUMMARY"
    sed -n '1,20p' "$WORK/logs/step1.err" >&2 || true
  fi
fi

# =============================================================================
# Step 2：导出这些对象的列定义（生成 SELECT 表达式的基础）
# =============================================================================
log "Step 2  导出列定义"
SQL_COL="SELECT NVL(TABLE_NAME,'?')||CHR(1)||NVL(COLUMN_ID,'0')||CHR(1)||NVL(COLUMN_NAME,'?')||CHR(1)||NVL(DATA_TYPE,'?')||CHR(1)||NVL(DATA_LENGTH,'0')||CHR(1)||NVL(NULLABLE,'Y')
FROM ${COL_VIEW}
WHERE OWNER = 'SYS'${PF}
ORDER BY TABLE_NAME, COLUMN_ID;"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "--- Step2 SQL ---"; echo "$SQL_COL"; echo
elif [ -n "$COL_VIEW" ]; then
  printf 'TABLE_NAME%sCOLUMN_ID%sCOLUMN_NAME%sDATA_TYPE%sDATA_LENGTH%sNULLABLE\n' \
    "$FSEP" "$FSEP" "$FSEP" "$FSEP" "$FSEP" > "$COL_TSV"
  if zq "$SQL_COL" >> "$COL_TSV" 2>>"$WORK/logs/step2.err"; then
    log "  -> $(( $(wc -l < "$COL_TSV") - 1 )) 条列定义"
  else
    warn "列定义导出失败，见 logs/step2.err"
  fi
fi

# =============================================================================
# Step 3：逐表导出数据
# =============================================================================
if [ "$MODE" = "data" ]; then
  log "Step 3  逐表导出数据（上限 ${MAX_ROWS} 行/表）"
  [ -s "$COL_TSV" ] || die "缺少列定义，无法生成导出 SQL（先确认 Step 2 成功）"

  # 待导表清单：--tables 显式指定 > 对象清单
  if [ -n "$TABLES" ]; then
    echo "$TABLES" | tr ',' '\n' | sed '/^[[:space:]]*$/d' > "$WORK/_todo.txt"
  else
    # 第 1 列即表名（跳过表头）
    tail -n +2 "$OBJ_TSV" | cut -d"$FSEP" -f1 > "$WORK/_todo.txt"
  fi
  TOTAL=$(wc -l < "$WORK/_todo.txt" | tr -d ' ')
  log "  -> 待导 $TOTAL 张表"
  IDX=0

  while IFS= read -r T; do
    [ -n "$T" ] || continue
    IDX=$((IDX+1))
    SAFE="$(printf '%s' "$T" | tr '/ ' '__')"
    OUTF="$WORK/data/SYS.${SAFE}.tsv"
    printf '[%d/%d] %-40s' "$IDX" "$TOTAL" "$T"

    # 3.1 生成列表达式（处理 NULL / 日期 / LOB / 换行）
    EXPRS="$(
      awk -F"$FSEP" -v t="$T" '
        $1==t {
          n++; name[n]=$3; dt=toupper($4)
        }
        END{
          if(n==0) exit 1
          for(i=1;i<=n;i++){
            e="NVL(TO_CHAR(" name[i] "),'"'"'\\N'"'"')"
            if(dt ~ /^(CLOB|BLOB|LONG|LONG RAW|RAW|BINARY|VARBINARY|IMAGE|TEXT)$/) e="'"'"'<LOB>'"'"'"
            else if(dt ~ /^(DATE|TIMESTAMP|DATETIME)/) e="NVL(TO_CHAR(" name[i] ",'"'"'YYYY-MM-DD HH24:MI:SS'"'"'),'"'"'\\N'"'"')"
            else if(dt ~ /^(BOOLEAN|BOOL)$/) e="CASE WHEN " name[i] " THEN '"'"'true'"'"' ELSE '"'"'false'"'"' END"
            # 清洗行内换行与制表符，保证一行一条记录
            e="REPLACE(REPLACE(" e ",CHR(10),'"'"' '"'"'),CHR(13),'"'"' '"'"')"
            printf "%s%s", (i>1?"||CHR(1)||":""), e
          }
          printf "\n"
          for(i=1;i<=n;i++) printf "%s%s", (i>1?FS:""), name[i]
          printf "\n"
        }' FS="$FSEP" "$COL_TSV" 2>/dev/null
    )" || true

    if [ -z "$EXPRS" ]; then
      echo "SKIP  无列定义"; echo "$T	0	SKIP_NO_COLUMNS" >> "$SUMMARY"; continue
    fi
    SEL="$(printf '%s\n' "$EXPRS" | sed -n '1p')"
    HDR="$(printf '%s\n' "$EXPRS" | sed -n '2p')"

    # 3.2 行数守卫
    CNT_RAW="$(zq "SELECT COUNT(*) FROM \"SYS\".\"$T\";" 2>/dev/null | tr -dc '0-9' || true)"
    CNT="${CNT_RAW:-0}"
    if [ "$FORCE" -eq 0 ] && [ "$CNT" -gt "$MAX_ROWS" ]; then
      echo "SKIP  ${CNT} 行 > 上限"; echo "$T	$CNT	SKIP_TOO_LARGE" >> "$SUMMARY"; continue
    fi

    # 3.3 导出
    printf '%s\n' "$HDR" | tr '\001' '\t' > "$OUTF"
    if [ "$DRY_RUN" -eq 1 ]; then
      echo "DRY   ${CNT} 行"
      echo "SELECT $SEL FROM \"SYS\".\"$T\";" >> "$WORK/logs/generated_sql.txt"
    else
      if zq "SELECT $SEL FROM \"SYS\".\"$T\";" 2>>"$WORK/logs/step3.err" \
           | tr '\001' '\t' >> "$OUTF"; then
        GOT=$(( $(wc -l < "$OUTF") - 1 ))
        echo "OK    ${GOT} 行"
        echo "$T	$GOT	OK" >> "$SUMMARY"
      else
        echo "FAIL"
        echo "$T	$CNT	FAILED" >> "$SUMMARY"
      fi
    fi
  done < "$WORK/_todo.txt"

  echo
  log "导出统计："
  awk -F'\t' '{c[$3]++} END{for(k in c) printf "  %-18s %d\n", k, c[k]}' "$SUMMARY" 2>/dev/null || true
fi

# =============================================================================
# Step 4：打包
# =============================================================================
if [ "$DRY_RUN" -eq 0 ]; then
  ARCHIVE="$OUT_ROOT/sys_catalog_${INST}_${RUN_TS}.tar.gz"
  log "Step 4  打包 -> $ARCHIVE"
  tar -czf "$ARCHIVE" -C "$OUT_ROOT" "$(basename "$WORK")" 2>/dev/null || die "打包失败"
  SIZE="$(du -h "$ARCHIVE" | awk '{print $1}')"
  echo "产物：$ARCHIVE（$SIZE）" | tee -a "$SUMMARY"
  echo
  log "取回本地（在 Windows / Git Bash 上执行）："
  echo "  ./export_sys_catalog.sh --pull $(whoami)@$(hostname -I 2>/dev/null | awk '{print $1}'):$ARCHIVE --out ./data"
fi

#!/bin/bash
# FameClaw — Batch YouTube Channel Prospector
# Discovers channels by niche, extracts stats + emails, expands via related channels.
# Designed to run standalone or on a cron schedule.
#
# Usage:
#   ./prospect.sh --queries "query1" "query2" ... --target 100 --output channels.csv [--max-subs 100000] [--batch-size 200]
#   ./prospect.sh --queries "..." --target-channels 100 --jobs 4 --output channels.csv
#   ./prospect.sh --config config.json
#
# Config JSON:
#   { "queries": [...], "target_emails": 100, "target_channels": 0, "jobs": 1,
#     "output": "channels.csv", "max_subs": 100000, "batch_size": 200 }

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

# --- Defaults ---
TARGET_EMAILS=100
TARGET_CHANNELS=0  # 0 = disabled; when set, stop after N unique channels extracted
JOBS=1
OUTPUT_CSV="fameclaw_channels.csv"
MAX_SUBS=0  # 0 = no limit
BATCH_SIZE=200
PER_QUERY_CAP=25
QUERIES=()
SEED_HANDLES=()
WORK_DIR=""
CRON_NAME=""

# --- Parse args ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)
      CONFIG="$2"; shift 2
      eval "$(python3 -c "
import json, shlex
with open('$CONFIG') as f: c = json.load(f)
qs = ' '.join(shlex.quote(q) for q in c.get('queries', []))
print(f'TARGET_EMAILS={c.get(\"target_emails\", 100)}')
print(f'TARGET_CHANNELS={c.get(\"target_channels\", 0)}')
print(f'JOBS={c.get(\"jobs\", 1)}')
print(f'OUTPUT_CSV={shlex.quote(c.get(\"output\", \"fameclaw_channels.csv\"))}')
print(f'MAX_SUBS={c.get(\"max_subs\", 0)}')
print(f'BATCH_SIZE={c.get(\"batch_size\", 200)}')
print(f'PER_QUERY_CAP={c.get(\"per_query_cap\", 25)}')
print(f'QUERIES=({qs})')
print(f'WORK_DIR={shlex.quote(c.get(\"work_dir\", \"\"))}')
print(f'CRON_NAME={shlex.quote(c.get(\"cron_name\", \"\"))}')
")"
      ;;
    --queries) shift
      while [[ $# -gt 0 && ! "$1" =~ ^-- ]]; do
        QUERIES+=("$1"); shift
      done ;;
    --target) TARGET_EMAILS="$2"; shift 2 ;;
    --target-channels) TARGET_CHANNELS="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --seed-handles) shift
      while [[ $# -gt 0 && ! "$1" =~ ^-- ]]; do SEED_HANDLES+=("${1#@}"); shift; done ;;
    --output) OUTPUT_CSV="$2"; shift 2 ;;
    --max-subs) MAX_SUBS="$2"; shift 2 ;;
    --batch-size) BATCH_SIZE="$2"; shift 2 ;;
    --per-query-cap) PER_QUERY_CAP="$2"; shift 2 ;;
    --work-dir) WORK_DIR="$2"; shift 2 ;;
    --cron-name) CRON_NAME="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

if [ ${#QUERIES[@]} -eq 0 ] && [ ${#SEED_HANDLES[@]} -eq 0 ]; then
  echo "Error: No search queries or seed handles provided. Use --queries, --seed-handles, or --config."
  exit 1
fi

# --- Setup working directory ---
if [ -z "$WORK_DIR" ]; then
  WORK_DIR="$(dirname "$OUTPUT_CSV")"
  [ "$WORK_DIR" = "." ] && WORK_DIR="$(pwd)"
fi
mkdir -p "$WORK_DIR/logs" "$WORK_DIR/.fameclaw_parts"

QUEUE_FILE="$WORK_DIR/.fameclaw_queue.txt"
DONE_FILE="$WORK_DIR/.fameclaw_done.txt"
USED_QUERIES_FILE="$WORK_DIR/.fameclaw_used_queries.txt"
STATE_FILE="$WORK_DIR/fameclaw_state.json"
LOG_FILE="$WORK_DIR/logs/run_$(date +%Y%m%d_%H%M%S).log"
PARTS_DIR="$WORK_DIR/.fameclaw_parts"

touch "$QUEUE_FILE" "$DONE_FILE" "$USED_QUERIES_FILE"
for sh in "${SEED_HANDLES[@]:-}"; do if [ -n "$sh" ] && ! grep -qixF "$sh" "$QUEUE_FILE" && ! grep -qixF "$sh" "$DONE_FILE"; then echo "$sh" >> "$QUEUE_FILE"; fi; done

csv_counts() {
  # Prints: total_rows unique_handles emails_found
  if [ ! -f "$OUTPUT_CSV" ]; then echo "0 0 0"; return; fi
  python3 - "$OUTPUT_CSV" << 'PY'
import sys, csv
path = sys.argv[1]
rows = list(csv.DictReader(open(path, newline='', errors='replace')))
handles = set()
emails = 0
for r in rows:
    h = (r.get('handle') or '').strip().lstrip('@').lower()
    if h: handles.add(h)
    e = (r.get('email') or '').strip()
    if e and e != ';': emails += 1
print(len(rows), len(handles), emails)
PY
}

dedup_csv_by_handle() {
  # Keep first occurrence of each handle (case-insensitive)
  [ -f "$OUTPUT_CSV" ] || return 0
  python3 - "$OUTPUT_CSV" << 'PY'
import sys, csv
path = sys.argv[1]
rows = list(csv.DictReader(open(path, newline='', errors='replace')))
if not rows:
    sys.exit(0)
seen = set()
out = []
for r in rows:
    h = (r.get('handle') or '').strip().lstrip('@').lower()
    if h in seen:
        continue
    if h:
        seen.add(h)
    out.append(r)
with open(path, 'w', newline='') as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0].keys()), extrasaction='ignore')
    w.writeheader()
    w.writerows(out)
PY
}

merge_part_csvs() {
  local part
  for part in "$PARTS_DIR"/*.csv; do
    [ -f "$part" ] || continue
    if [ ! -s "$OUTPUT_CSV" ]; then
      cp "$part" "$OUTPUT_CSV"
    else
      # Append data rows only
      tail -n +2 "$part" >> "$OUTPUT_CSV" || true
    fi
    rm -f "$part"
  done
  dedup_csv_by_handle
}

target_reached() {
  read -r TOTAL HANDLES EMAILS <<< "$(csv_counts)"
  if [ "$TARGET_CHANNELS" -gt 0 ] && [ "$HANDLES" -ge "$TARGET_CHANNELS" ]; then
    return 0
  fi
  if [ "$TARGET_EMAILS" -gt 0 ] && [ "$EMAILS" -ge "$TARGET_EMAILS" ]; then
    return 0
  fi
  return 1
}

exec > >(tee -a "$LOG_FILE") 2>&1
echo "=== FameClaw Prospector Run: $(date) ==="
echo "Jobs: $JOBS | Target emails: $TARGET_EMAILS | Target channels: ${TARGET_CHANNELS:-0}"

read -r TOTAL_ROWS UNIQUE_HANDLES EMAILS_TOTAL <<< "$(csv_counts)"
echo "Channels: $UNIQUE_HANDLES (rows $TOTAL_ROWS) | Emails: $EMAILS_TOTAL / $TARGET_EMAILS"
if [ "$TARGET_CHANNELS" -gt 0 ]; then
  echo "Channel target: $UNIQUE_HANDLES / $TARGET_CHANNELS"
fi

if target_reached; then
  echo "✅ Target reached!"
  [ -n "$CRON_NAME" ] && openclaw cron rm "$CRON_NAME" 2>/dev/null || true
  exit 0
fi

# --- Seed phase ---
QUEUE_COUNT=$(wc -l < "$QUEUE_FILE" | tr -d ' ')
if [ "$QUEUE_COUNT" -lt 100 ] && [ ${#QUERIES[@]} -gt 0 ]; then
  echo ""
  echo "--- Seeding (per-query cap: $PER_QUERY_CAP) ---"
  SEEDS_FOUND=0

  for QUERY in "${QUERIES[@]}"; do
    if grep -qF "$QUERY" "$USED_QUERIES_FILE" 2>/dev/null; then
      continue
    fi

    ENCODED_QUERY=$(echo "$QUERY" | sed 's/ /+/g')
    echo "  Search: $QUERY"
    echo "$QUERY" >> "$USED_QUERIES_FILE"

    SEARCH_HTML=$(curl -sL "https://www.youtube.com/results?search_query=${ENCODED_QUERY}" \
      -H "User-Agent: $UA" 2>/dev/null || true)

    NEW_HANDLES=$(echo "$SEARCH_HTML" | python3 -c "
import sys, re
html = sys.stdin.read()
for m in set(re.findall(r'\"canonicalBaseUrl\":\"/@([^\"]+)\"', html)):
    print(m)
" 2>/dev/null || true)

    QUERY_ADDED=0
    while IFS= read -r handle; do
      [ -z "$handle" ] && continue
      [ "$QUERY_ADDED" -ge "$PER_QUERY_CAP" ] && break
      if ! grep -qixF "$handle" "$DONE_FILE" 2>/dev/null && ! grep -qixF "$handle" "$QUEUE_FILE" 2>/dev/null; then
        echo "$handle" >> "$QUEUE_FILE"
        SEEDS_FOUND=$((SEEDS_FOUND + 1))
        QUERY_ADDED=$((QUERY_ADDED + 1))
      fi
    done <<< "$NEW_HANDLES"

    echo "    +$QUERY_ADDED handles from this query"
    sleep 1
  done

  echo "  Added $SEEDS_FOUND channels to queue"
fi

# --- Single-handle extraction helper (used by sequential + parallel paths) ---
extract_one() {
  local HANDLE="$1"
  local PART_CSV="$2"
  local SKIP_RELATED="${3:-0}"

  if [ "$MAX_SUBS" -gt 0 ]; then
    local TMPF SUBS_NUM
    TMPF=$(mktemp)
    curl -sL "https://youtube.com/@${HANDLE}" -H "User-Agent: $UA" > "$TMPF" 2>/dev/null || true
    SUBS_NUM=$(python3 - "$TMPF" << 'PYEOF'
import re, sys
with open(sys.argv[1],'r',errors='replace') as f: html=f.read()
m=re.search(r'"accessibilityLabel":"([\d.,]+) ?(thousand|million|billion)? subscribers?', html)
if m:
    mult={'thousand':1e3,'million':1e6,'billion':1e9}.get(m.group(2) or '',1)
    print(int(float(m.group(1).replace(',',''))*mult)); sys.exit(0)
patterns = [
    r'"subscriberCountText":\{"simpleText":"([^"]+)"',
    r'"subscriberCountText":"([^"]+)"',
    r'"content":"([\d.]+[KMB]? subscribers)"',
    r'"subscriberCountText":\{"accessibility":\{"accessibilityData":\{"label":"([^"]+)"',
]
for p in patterns:
    m=re.search(p,html)
    if m:
        s=m.group(1).replace(' subscribers','').strip().replace(',','')
        try:
            if 'M' in s: print(int(float(s.replace('M',''))*1000000))
            elif 'K' in s: print(int(float(s.replace('K',''))*1000))
            elif 'B' in s: print(int(float(s.replace('B',''))*1000000000))
            else: print(int(float(s)))
        except: print(0)
        break
else: print(0)
PYEOF
)
    rm -f "$TMPF"
    if [ "$SUBS_NUM" -gt "$MAX_SUBS" ] 2>/dev/null; then
      echo "SKIP_BIG $HANDLE $SUBS_NUM"
      return 2
    fi
  fi

  bash "$SCRIPT_DIR/extract_channel_data.sh" "https://youtube.com/@${HANDLE}" "$PART_CSV" 2>&1 | tail -8 || true

  # Signal for related expansion: prefer channels with email OR affiliate/competitor/business hints
  python3 - "$PART_CSV" "$HANDLE" << 'PY'
import sys, csv, os
path, handle = sys.argv[1], sys.argv[2].lower()
if not path or not os.path.isfile(path):
    print('EXPAND no'); print('EMAIL no'); raise SystemExit
rows = list(csv.DictReader(open(path, newline='', errors='replace')))
row = None
for r in reversed(rows):
    h = (r.get('handle') or '').lstrip('@').lower()
    if h == handle:
        row = r; break
if row is None and rows:
    row = rows[-1]
if not row:
    print('EXPAND no'); print('EMAIL no'); raise SystemExit
email = (row.get('email') or '').strip()
has_email = bool(email and email != ';')
signal = has_email or row.get('affiliate_signals') == 'yes' or bool(row.get('competitors_mentioned')) or row.get('business_contact_hint') == 'yes'
print('EXPAND yes' if signal else 'EXPAND no')
print('EMAIL yes' if has_email else 'EMAIL no')
PY
}

# --- Process phase ---
echo ""
echo "--- Processing (batch $BATCH_SIZE, jobs $JOBS, max subs: ${MAX_SUBS:-unlimited}) ---"

PROCESSED=0
EMAILS_RUN=0
SKIPPED_BIG=0
EXPAND_CANDIDATES=()

# Collect up to BATCH_SIZE handles from queue
BATCH_HANDLES=()
while [ "${#BATCH_HANDLES[@]}" -lt "$BATCH_SIZE" ]; do
  HANDLE=$(head -1 "$QUEUE_FILE" 2>/dev/null || true)
  [ -z "$HANDLE" ] && break
  tail -n +2 "$QUEUE_FILE" > "$QUEUE_FILE.tmp" && mv "$QUEUE_FILE.tmp" "$QUEUE_FILE"
  if grep -qixF "$HANDLE" "$DONE_FILE" 2>/dev/null; then continue; fi
  BATCH_HANDLES+=("$HANDLE")
done

if [ "$JOBS" -le 1 ]; then
  for HANDLE in "${BATCH_HANDLES[@]}"; do
    if target_reached; then break; fi
    echo ""
    echo "[$((PROCESSED + 1))] @${HANDLE}"
    PART="$PARTS_DIR/${HANDLE}.csv"
    rm -f "$PART"
    set +e
    OUT=$(extract_one "$HANDLE" "$PART")
    RC=$?
    set -e
    echo "$HANDLE" >> "$DONE_FILE"
    PROCESSED=$((PROCESSED + 1))
    if [ "$RC" = "2" ] || echo "$OUT" | grep -q '^SKIP_BIG'; then
      echo "  ⏭ skipped (too big)"
      SKIPPED_BIG=$((SKIPPED_BIG + 1))
      rm -f "$PART"
      continue
    fi
    echo "$OUT" | grep -v '^EXPAND\|^EMAIL\|^SKIP' || true
    merge_part_csvs
    if echo "$OUT" | grep -q '^EMAIL yes'; then EMAILS_RUN=$((EMAILS_RUN + 1)); fi
    if echo "$OUT" | grep -q '^EXPAND yes'; then EXPAND_CANDIDATES+=("$HANDLE"); fi
    sleep 0.5
  done
else
  # Parallel extraction: write per-handle temp CSVs, then merge
  printf '%s\n' "${BATCH_HANDLES[@]}" | xargs -P "$JOBS" -I{} bash -c '
    HANDLE="$1"
    PART="'"$PARTS_DIR"'/${HANDLE}.csv"
    DONE="'"$DONE_FILE"'"
    SCRIPT_DIR="'"$SCRIPT_DIR"'"
    MAX_SUBS="'"$MAX_SUBS"'"
    UA="'"$UA"'"
    echo "[job] @${HANDLE}"
    if [ "$MAX_SUBS" -gt 0 ]; then
      TMPF=$(mktemp)
      curl -sL "https://youtube.com/@${HANDLE}" -H "User-Agent: $UA" > "$TMPF" 2>/dev/null || true
      SUBS_NUM=$(python3 - "$TMPF" << '"'"'PYEOF'"'"'
import re, sys
with open(sys.argv[1],"r",errors="replace") as f: html=f.read()
m=re.search(r"\"accessibilityLabel\":\"([\d.,]+) ?(thousand|million|billion)? subscribers?", html)
if m:
    mult={"thousand":1e3,"million":1e6,"billion":1e9}.get(m.group(2) or "",1)
    print(int(float(m.group(1).replace(",",""))*mult)); sys.exit(0)
print(0)
PYEOF
)
      rm -f "$TMPF"
      if [ "$SUBS_NUM" -gt "$MAX_SUBS" ] 2>/dev/null; then
        echo "  ⏭ @${HANDLE} ${SUBS_NUM} subs (skip)"
        echo "$HANDLE" >> "$DONE"
        echo "SKIP" > "${PART}.status"
        exit 0
      fi
    fi
    bash "$SCRIPT_DIR/extract_channel_data.sh" "https://youtube.com/@${HANDLE}" "$PART" >/dev/null 2>&1 || true
    echo "$HANDLE" >> "$DONE"
    # Mark expand candidates
    python3 - "$PART" "$HANDLE" << '"'"'PY'"'"' > "${PART}.status" 2>/dev/null || echo "EMAIL no" > "${PART}.status"
import sys, csv
path, handle = sys.argv[1], sys.argv[2].lower()
try:
    rows = list(csv.DictReader(open(path, newline="", errors="replace")))
except Exception:
    print("EMAIL no"); raise SystemExit
row = rows[-1] if rows else {}
email = (row.get("email") or "").strip()
has_email = bool(email and email != ";")
signal = has_email or row.get("affiliate_signals") == "yes" or bool(row.get("competitors_mentioned")) or row.get("business_contact_hint") == "yes"
print("EMAIL yes" if has_email else "EMAIL no")
print("EXPAND yes" if signal else "EXPAND no")
PY
  ' _ {}

  PROCESSED=${#BATCH_HANDLES[@]}
  for HANDLE in "${BATCH_HANDLES[@]}"; do
    ST="$PARTS_DIR/${HANDLE}.csv.status"
    if [ -f "$ST" ]; then
      if grep -q '^SKIP' "$ST" 2>/dev/null; then SKIPPED_BIG=$((SKIPPED_BIG + 1))
      else
        grep -q '^EMAIL yes' "$ST" 2>/dev/null && EMAILS_RUN=$((EMAILS_RUN + 1))
        grep -q '^EXPAND yes' "$ST" 2>/dev/null && EXPAND_CANDIDATES+=("$HANDLE")
      fi
      rm -f "$ST"
    fi
  done
  merge_part_csvs
fi

# Related expansion from high-signal channels (email / affiliate / competitor / biz contact)
EXPAND_N=0
for HANDLE in "${EXPAND_CANDIDATES[@]:-}"; do
  [ $((EXPAND_N % 3)) -eq 0 ] || { EXPAND_N=$((EXPAND_N + 1)); continue; }  # every 3rd signal channel
  EXPAND_N=$((EXPAND_N + 1))
  echo "  🔄 Related channels from @${HANDLE}..."
  RELATED=$(bash "$SCRIPT_DIR/find_related_channels.sh" "https://youtube.com/@${HANDLE}" 25 2>&1 | grep "^HANDLE:" | sed 's/HANDLE:@//' || true)
  RNEW=0
  while IFS= read -r rh; do
    [ -z "$rh" ] && continue
    if ! grep -qixF "$rh" "$DONE_FILE" 2>/dev/null && ! grep -qixF "$rh" "$QUEUE_FILE" 2>/dev/null; then
      echo "$rh" >> "$QUEUE_FILE"
      RNEW=$((RNEW + 1))
    fi
  done <<< "$RELATED"
  echo "  +$RNEW related"
  sleep 1
done

dedup_csv_by_handle

# --- Status ---
DONE_COUNT=$(wc -l < "$DONE_FILE" | tr -d ' ')
QUEUE_COUNT=$(wc -l < "$QUEUE_FILE" | tr -d ' ')
read -r TOTAL_ROWS UNIQUE_HANDLES FINAL_EMAILS <<< "$(csv_counts)"

echo ""
echo "=== Run Complete ==="
echo "  Processed: $PROCESSED | Emails this run: $EMAILS_RUN | Skipped (too big): $SKIPPED_BIG"
echo "  Total: $UNIQUE_HANDLES unique channels ($TOTAL_ROWS rows) | $FINAL_EMAILS emails | Queue: $QUEUE_COUNT"
echo "  Target emails: $TARGET_EMAILS | Target channels: ${TARGET_CHANNELS:-0} | CSV: $OUTPUT_CSV"

cat > "$STATE_FILE" << EOF
{
  "last_run": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "total_channels": $UNIQUE_HANDLES,
  "total_rows": $TOTAL_ROWS,
  "total_emails": $FINAL_EMAILS,
  "target_emails": $TARGET_EMAILS,
  "target_channels": $TARGET_CHANNELS,
  "jobs": $JOBS,
  "queue_size": $QUEUE_COUNT,
  "total_checked": $DONE_COUNT
}
EOF

echo "=== End $(date) ==="

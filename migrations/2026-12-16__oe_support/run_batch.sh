#!/usr/bin/env bash
# Run 02_collect_oe_support.py in the background until this batch's call budget is used, surviving network outages.
#   ./run_batch.sh 2000        start a batch of 2,000 API calls in the background; log: batch.log
#   ./run_batch.sh 15000 --max-pages 3    the same, reading at most 3 pages (300 rows) per OE number
#   tail -f batch.log          watch it (Ctrl+C stops watching, not the batch)
#   kill "$(cat batch.pid)"    stop the batch
# Needs RAPIDAPI_KEY and PARTSCATALOG_NEON_URL exported in this shell (see README.md).
set -u
cd "$(dirname "$0")"
calls="${1:?usage: ./run_batch.sh <API calls for this batch> [options for 02_collect_oe_support.py]}"
shift
extra=("$@")

if [ "${OE_BATCH_CHILD:-}" != "1" ]; then
  [ -n "${RAPIDAPI_KEY:-}" ] || { echo "RAPIDAPI_KEY is not set"; exit 1; }
  [ -n "${PARTSCATALOG_NEON_URL:-}" ] || { echo "PARTSCATALOG_NEON_URL is not set"; exit 1; }
  if [ -f batch.pid ] && kill -0 "$(cat batch.pid)" 2>/dev/null; then
    echo "A batch is already running (pid $(cat batch.pid)); see batch.log"; exit 1
  fi
  OE_BATCH_CHILD=1 nohup setsid "$0" "$calls" "${extra[@]}" >> batch.log 2>&1 < /dev/null &
  echo $! > batch.pid
  echo "Batch of $calls calls started in the background (pid $!). Watch it with: tail -f batch.log"
  exit 0
fi

# --- the background part: fix the total once, then run and restart until it is reached
total=""
while [ -z "$total" ]; do
  total=$(python3 - <<'PY' 2>/dev/null
import sys; sys.path.insert(0, "../2026-12-04__vdb_brand_catalog_backfill")
from q import q
r = q("SELECT coalesce(sum(calls), 0) AS n FROM catalogue.oe_search")
print(int(r["rows"][0]["n"]) if r else "")
PY
)
  [ -n "$total" ] || { echo "$(date '+%F %T') database not reachable; retrying in 5 min"; sleep 300; }
done
target=$((total + calls))
echo "$(date '+%F %T') batch start: $total calls recorded, stopping at $target ${extra[*]}"
failures=0
while true; do
  python3 -u 02_collect_oe_support.py --apply --stop-at-total-calls "$target" "${extra[@]}"
  code=$?
  if [ $code -eq 0 ]; then echo "$(date '+%F %T') batch finished"; break; fi
  if [ $code -eq 3 ]; then
    failures=0
    echo "$(date '+%F %T') network down; restarting in 5 min"
  else
    failures=$((failures + 1))
    if [ $failures -ge 3 ]; then echo "$(date '+%F %T') failed 3 times in a row (exit $code); stopping: see the errors above"; break; fi
    echo "$(date '+%F %T') stopped with an error (exit $code); restarting in 5 min ($failures of 3)"
  fi
  sleep 300
done
rm -f batch.pid

"""05  Write the normalised brand back into SAP (U_MdlTEST), so SAP and the catalogue spell brands the same way.

Owner decision, 10 Dec 2026: SAP brand spellings are cleaned too, not only normalised in the catalogue.
Run after 01 (it reads catalogue.brand_alias / catalogue.brand_of). About 834 items change, e.g.
"vika" -> VIKA (488), "Borsehung" -> BORSEHUNG (156), SCHNIEDER -> SCHNIEDER AUTOTECH (47);
brands with no known maker (TAIWAN, TWN) become UNBRANDED.

It goes through the middleware's own item update, PATCH /api/sap/items/{itemCode} with only U_MdlTEST,
the same call the Data-Sync-Hub Items page makes: SAP mirrors it onto U_ItemManufacturer, and the change is
published to oitm_refresh_queue for the catalogue. Before each change the item is read live from SAP
(GET /api/sap/items/{itemCode}); an item whose brand changed since the list was made is skipped.

Not touched: VAG10079 (dropped: deactivate it in SAP by hand) and the item coded "Item Code" (a spreadsheet
header imported as an item: deactivate it in SAP by hand).

Usage (dry run is the default; nothing is written without --apply):
    export PARTSCATALOG_NEON_URL=...   MIDDLEWARE_URL=https://molas-api.app   MIDDLEWARE_API_KEY=...
    python3 05_sap_brand_cleanup.py                 # writes sap_brand_cleanup_plan.csv, changes nothing
    python3 05_sap_brand_cleanup.py --apply         # changes SAP, logs each result to sap_brand_cleanup_log.csv
    python3 05_sap_brand_cleanup.py --apply --limit 20   # a first small batch
Re-running --apply skips items already logged as done. The full contract: docs/ITEM_DATA.md.
"""
import csv
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "2026-12-04__vdb_brand_catalog_backfill"))
from q import q  # noqa: E402  (Neon HTTP SQL, PARTSCATALOG_NEON_URL)

SKIP = {"VAG10079": "dropped: deactivate in SAP by hand", "ITEM CODE": "spreadsheet header imported as an item: deactivate in SAP by hand"}
PLAN = os.path.join(HERE, "sap_brand_cleanup_plan.csv")
LOG = os.path.join(HERE, "sap_brand_cleanup_log.csv")
WHO = "item_detail_2026_12_10 brand cleanup"

PLAN_SQL = """
  SELECT p."ItemCode" AS item_code, p."U_MdlTEST" AS brand_now, catalogue.brand_of(p."U_MdlTEST") AS brand_new, %s AS read_from
    FROM %s p
   WHERE coalesce(btrim(p."U_MdlTEST"), '') <> '' AND p."U_MdlTEST" IS DISTINCT FROM catalogue.brand_of(p."U_MdlTEST")
   ORDER BY 3, 1
"""


def plan_rows():
    """Items whose SAP spelling differs from the normalised brand: from the live mirror (03), else the copy."""
    for src, label in (('autohub_live."Products"', "'live'"), ('public."NeonAutoHubProducts"', "'copy'")):
        r = q(PLAN_SQL % (label, src))
        if r is not None:
            return r["rows"]
    raise SystemExit("Could not read the brand list from Parts_Catalog (is 01 applied?)")


def call(method, path, body=None):
    base = os.environ["MIDDLEWARE_URL"].rstrip("/")
    req = urllib.request.Request(base + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"X-Api-Key": os.environ["MIDDLEWARE_API_KEY"], "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return resp.status, json.load(resp)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode() or "{}")
        except ValueError:
            return e.code, {}


def main():
    apply = "--apply" in sys.argv
    limit = int(sys.argv[sys.argv.index("--limit") + 1]) if "--limit" in sys.argv else None
    rows = plan_rows()
    with open(PLAN, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["item_code", "brand_now", "brand_new", "read_from", "action"])
        for r in rows:
            w.writerow([r["item_code"], r["brand_now"], r["brand_new"], r["read_from"], SKIP.get(r["item_code"].upper(), "change")])
    todo = [r for r in rows if r["item_code"].upper() not in SKIP]
    print(f"{len(rows)} items spelled differently; {len(todo)} to change; plan in {PLAN}")
    if not apply:
        print("Dry run: nothing changed. Add --apply to change SAP.")
        return
    done = set()
    if os.path.exists(LOG):
        with open(LOG) as f:
            done = {row["item_code"] for row in csv.DictReader(f) if row["result"] in ("changed", "already")}
    new_log = not os.path.exists(LOG)
    with open(LOG, "a", newline="") as f:
        w = csv.writer(f)
        if new_log:
            w.writerow(["item_code", "brand_before", "brand_after", "result", "detail", "at"])
        n = 0
        for r in todo:
            code = r["item_code"]
            if code in done:
                continue
            if limit is not None and n >= limit:
                break
            n += 1
            st, cur = call("GET", f"/api/sap/items/{urllib.parse.quote(code)}")
            now = (cur.get("data") or {}).get("U_MdlTEST") if st == 200 else None
            if st != 200:
                w.writerow([code, r["brand_now"], r["brand_new"], "skipped", f"read failed: HTTP {st}", time.strftime("%F %T")])
                continue
            if now == r["brand_new"]:
                w.writerow([code, now, r["brand_new"], "already", "", time.strftime("%F %T")])
                continue
            if now != r["brand_now"]:
                w.writerow([code, now, r["brand_new"], "skipped", f"brand changed since the plan (was {r['brand_now']!r})", time.strftime("%F %T")])
                continue
            st, res = call("PATCH", f"/api/sap/items/{urllib.parse.quote(code)}", {"U_MdlTEST": r["brand_new"], "requestedBy": WHO})
            ok = st == 200 and res.get("success", True)
            w.writerow([code, now, r["brand_new"], "changed" if ok else "failed", "" if ok else json.dumps(res.get("errors") or res)[:300], time.strftime("%F %T")])
            f.flush()
            time.sleep(0.3)
    print(f"Done: {n} items handled; results in {LOG}")


if __name__ == "__main__":
    main()

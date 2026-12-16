"""02  Count how many supplier articles list each OE number of an item, from the Auto Parts Catalog API.  (2026-12-16)

Run on the DGX, after 01_oe_support.sql. Owner decisions (11-16 Dec 2026):
  * Which numbers are searched: at most 3 OE numbers from SAP's ItemName ("OEM1/OEM2/.../article"), in SAP's order.
    The item's article number is not searched unless a catalogue cross reference lists it under a car maker
    (AUTOSTAR uses BMW's number as its article number). No OE number in ItemName: the catalogue's main OE number.
  * Skip rule (the safer version): after each search, the next candidate is skipped when it already appears on the
    OE lists of at least half the articles found so far: those articles already cover it. A number found on fewer
    gets its own search, as it may reach other suppliers.
  * A number already searched for another item is reused from catalogue.oe_search: one search per number.
  * Network down (the API or the database unreachable): it keeps retrying for 10 minutes, then stops cleanly with
    exit code 3; items done are saved. run_batch.sh restarts it until the batch's call budget is used. An API error
    that is not the network (e.g. 502 on a huge article) is recorded in catalogue.oe_search and the item finishes.
  * The endpoint: Equivalent OEM Numbers, GET /articles-oem/search-all-equal-oem-no/lang-id/4/article-oem-no/{no},
    100 rows a page. It returns every article carrying the number, each with its full OE list (oemBrand,
    oemDisplayNo). Rows repeat (once per image and maker label): articles are counted by articleId.
  * The count: for each car-maker OE number of a make we deal in (catalogue.item_group), how many distinct articles
    among those found for the item list it. Written to catalogue.oe_support.

Usage (nothing is called or written without --apply; the plan is the default):
    export PARTSCATALOG_NEON_URL='postgresql://neondb_owner:...@.../Parts_Catalog?sslmode=require'
    export RAPIDAPI_KEY=...            (read it from the .env file, see README.md: never type it on the command line)
    python3 02_collect_oe_support.py                       # plan: oe_support_plan.csv, no API call, no write
    python3 02_collect_oe_support.py --probe 7L0698151H    # one search, prints the answer's shape, writes nothing
    python3 02_collect_oe_support.py --apply --limit 20    # the pilot: 20 items
    python3 02_collect_oe_support.py --apply --max-calls 2000
Re-running --apply skips items already done (catalogue.oe_support_item) unless --refresh. Every API call is logged
to oe_support_calls.csv. The full contract: docs/ITEM_DATA.md.
"""
import argparse
import csv
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "2026-12-04__vdb_brand_catalog_backfill"))

API_HOST = "auto-parts-catalog.p.rapidapi.com"
API_BASE = os.environ.get("OE_SUPPORT_API_BASE", "https://" + API_HOST)  # overridable only for the test
PER_PAGE = 100
MAX_CANDIDATES = 3
SKIP_SHARE = 0.5
NET_WAIT = float(os.environ.get("OE_SUPPORT_NET_WAIT", "600"))  # seconds to keep retrying while the network is down
PLAN_CSV = os.path.join(HERE, "oe_support_plan.csv")
CALLS_CSV = os.path.join(HERE, "oe_support_calls.csv")


# ---------------------------------------------------------------- pure rules (tested in test_collect.py)

def norm(number):
    """7L0 698 151 H, 7L0-698-151H, 7L0.698.151H+ -> 7L0698151H."""
    return re.sub(r"[^0-9A-Z]", "", (number or "").upper().strip().rstrip("+")) or None


def maker_key(name):
    return re.sub(r"[^A-Z0-9]", "", (name or "").upper())


def is_ours(maker, our_makers):
    """A car maker of the makes we deal in (catalogue.item_group.oe_makers; 'MERCEDES-BENZ' matches MERCEDES)."""
    k = maker_key(maker)
    return bool(k) and any(k.startswith(m) for m in our_makers)


def candidates(item_name, article, item_code, article_is_oe, main_oe):
    """Up to 3 OE numbers from SAP's ItemName, in SAP's order; else the catalogue's main OE number."""
    skip = {norm(item_code)}
    if article and not article_is_oe:
        skip.add(norm(article))
    out = []
    for token in (item_name or "").split("/"):
        token = token.strip()
        n = norm(token)
        if not n or n in skip or len(re.sub(r"[^0-9]", "", n)) < 5 or n in [c[0] for c in out]:
            continue
        out.append((n, token))
        if len(out) == MAX_CANDIDATES:
            break
    if not out and norm(main_oe) and norm(main_oe) not in skip:
        out.append((norm(main_oe), main_oe.strip()))
    return out


def compact(rows):
    """API rows -> one entry per article: {"a": articleId, "n": articleNo, "o": [[brand, number], ...]}."""
    by_id = {}
    for r in rows or []:
        aid = r.get("articleId")
        if aid is None:
            continue
        e = by_id.setdefault(aid, {"a": aid, "n": r.get("articleNo"), "o": []})
        for o in r.get("oemNo") or []:
            pair = [o.get("oemBrand") or "", o.get("oemDisplayNo") or ""]
            if pair[1] and pair not in e["o"]:
                e["o"].append(pair)
    return list(by_id.values())


def share_listing(number, articles):
    """Share of the articles found so far whose OE list carries the number."""
    if not articles:
        return 0.0
    hit = sum(1 for a in articles.values() if any(norm(o[1]) == number for o in a["o"]))
    return hit / len(articles)


def support(articles, our_makers):
    """For each OE number of a make we deal in: distinct articles listing it, the makers given, the usual spelling."""
    count, makers, spelling = Counter(), {}, {}
    for a in articles.values():
        seen = set()
        for brand, shown in a["o"]:
            n = norm(shown)
            if not n or not is_ours(brand, our_makers):
                continue
            makers.setdefault(n, set()).add(brand.upper())
            spelling.setdefault(n, Counter())[shown.strip()] += 1
            if n not in seen:
                seen.add(n)
                count[n] += 1
    return [{"number": n, "display": spelling[n].most_common(1)[0][0], "makers": sorted(makers[n]), "articles": c}
            for n, c in count.most_common()]


def plan_item(cands, cached, fetch):
    """Search the candidates in order, skipping one already covered by at least half the articles found so far.
    cached(number) -> list of articles or None; fetch(number) -> list of articles (spends API calls)."""
    articles, searched, skipped = {}, [], []
    for i, (n, shown) in enumerate(cands):
        if i > 0:
            s = share_listing(n, articles)
            if s >= SKIP_SHARE:
                skipped.append({"number": n, "reason": "covered by the earlier searches", "share": round(s, 2)})
                continue
        found = cached(n)
        if found is None:
            found = fetch(n, shown)
        searched.append(n)
        for a in found or []:
            articles.setdefault(a["a"], a)
    return articles, searched, skipped


# ---------------------------------------------------------------- the network

class NetworkDown(RuntimeError):
    """The API or the database stayed unreachable for NET_WAIT seconds: stop cleanly; run_batch.sh restarts later."""


class BudgetReached(RuntimeError):
    pass


def with_network(what, fn):
    """Call fn(), retrying while the network is down (connection errors, timeouts), for up to NET_WAIT seconds."""
    waited, pause = 0.0, min(10.0, NET_WAIT)
    while True:
        try:
            return fn()
        except (urllib.error.URLError, ConnectionError, TimeoutError, OSError) as e:
            if isinstance(e, urllib.error.HTTPError):
                raise
            if waited >= NET_WAIT:
                raise NetworkDown(f"{what}: network down for {int(waited)} s ({e})")
            print(f"  {what}: network error ({e}); retrying in {int(pause)} s", flush=True)
            time.sleep(pause)
            waited += pause
            pause = min(pause * 2, 120.0)


# ---------------------------------------------------------------- the API

class Api:
    def __init__(self, key, max_calls, log_path=CALLS_CSV):
        self.key, self.max_calls, self.calls = key, max_calls, 0
        self.log = open(log_path, "a", newline="")
        self.w = csv.writer(self.log)

    def get(self, number_shown, page):
        if self.max_calls is not None and self.calls >= self.max_calls:
            raise BudgetReached("max-calls reached")
        path = "/articles-oem/search-all-equal-oem-no/lang-id/4/article-oem-no/" + urllib.parse.quote(number_shown, safe="")
        url = API_BASE + path + "?" + urllib.parse.urlencode({"page": page, "perPage": PER_PAGE})
        req = urllib.request.Request(url, headers={"X-RapidAPI-Key": self.key, "X-RapidAPI-Host": API_HOST})
        for attempt in range(4):
            self.calls += 1
            t = time.time()
            try:
                with with_network(f"API {number_shown} p{page}", lambda: urllib.request.urlopen(req, timeout=120)) as r:
                    body = json.load(r)
                    self.w.writerow([time.strftime("%Y-%m-%d %H:%M:%S"), number_shown, page, r.status, round(time.time() - t, 1)])
                    return body
            except urllib.error.HTTPError as e:
                self.w.writerow([time.strftime("%Y-%m-%d %H:%M:%S"), number_shown, page, e.code, round(time.time() - t, 1)])
                if e.code == 404:
                    return {"articles": []}
                if e.code in (429, 500, 502, 503, 504) and attempt < 3:
                    time.sleep(5 * (attempt + 1))
                    continue
                raise
            finally:
                self.log.flush()
        return {"articles": []}

    def search(self, number_shown, max_pages):
        """All pages for one OE number -> (articles, pages)."""
        rows, page = [], 1
        while page <= max_pages:
            body = self.get(number_shown, page)
            got = body.get("articles") or []
            rows += got
            total = body.get("totalPages")
            if (total is not None and page >= int(total)) or (total is None and len(got) < PER_PAGE) or not got:
                break
            page += 1
            time.sleep(0.2)
        return compact(rows), page


# ---------------------------------------------------------------- the database (Neon HTTP, PARTSCATALOG_NEON_URL)

ITEMS_SQL = """
WITH sap AS (
  SELECT "ItemCode" AS item_code, "ItemName" AS item_name, "U_Article_No" AS article FROM %s
)
SELECT o.id AS oitm_id, o.item_code, s.item_name, s.article, o.canonical_oem_number AS main_oe,
       EXISTS (SELECT 1 FROM public.oitm_cross_reference r
                WHERE r.oitm_id = o.id AND coalesce(r.reference_type, 'oem') = 'oem' AND coalesce(r.manufacturer_name, '') <> ''
                  AND catalogue.norm_no(r.oem_number) = catalogue.norm_no(s.article)) AS article_is_oe,
       EXISTS (SELECT 1 FROM catalogue.oe_support_item d WHERE d.oitm_id = o.id) AS done
  FROM public.oitm o LEFT JOIN sap s ON s.item_code = o.item_code
 WHERE o.item_code IS NOT NULL %s
 ORDER BY o.item_code
"""


def db():
    from q import q, qtx  # noqa: E402
    return q, qtx


def load_items(q, only):
    where = "AND o.item_code = ANY($1::text[])" if only else ""
    params = [only] if only else None
    for src in ('autohub_live."Products"', 'public."NeonAutoHubProducts"'):  # live SAP, else the copy
        r = with_network("database", lambda: q(ITEMS_SQL % (src, where), params=params))
        if r is not None:
            return r["rows"], ("live" if "autohub" in src else "copy")
    raise SystemExit("Could not read the items from Parts_Catalog (is 01_oe_support.sql applied?)")


def load_our_makers(q):
    r = q("SELECT DISTINCT unnest(oe_makers) AS m FROM catalogue.item_group")
    return sorted({maker_key(x["m"]) for x in r["rows"]}) if r else []


def load_cached(q, numbers):
    if not numbers:
        return {}
    r = q("SELECT number, status, result FROM catalogue.oe_search WHERE number = ANY($1::text[]) AND status IN ('ok', 'none')",
          params=[sorted(numbers)])
    out = {}
    for x in (r or {}).get("rows", []):
        res = x["result"]
        out[x["number"]] = json.loads(res) if isinstance(res, str) else (res or [])
    return out


def save_item(qtx, item, searches, articles, searched, skipped, rows):
    """One transaction per item: new searches, the item's row, its support counts."""
    st = []
    for n, s in searches.items():
        st.append(("""INSERT INTO catalogue.oe_search (number, display, status, articles, pages, calls, result, error, fetched_at)
                      VALUES ($1, $2, $3, $4, $5, $6, $7::jsonb, $8, now())
                      ON CONFLICT (number) DO UPDATE SET display = EXCLUDED.display, status = EXCLUDED.status,
                        articles = EXCLUDED.articles, pages = EXCLUDED.pages, calls = catalogue.oe_search.calls + EXCLUDED.calls,
                        result = EXCLUDED.result, error = EXCLUDED.error, fetched_at = now()""",
                   [n, s["display"], s["status"], len(s["articles"]), s["pages"], s["calls"], json.dumps(s["articles"]), s["error"]]))
    st.append(("DELETE FROM catalogue.oe_support WHERE oitm_id = $1", [item["oitm_id"]]))
    if rows:
        st.append(("""INSERT INTO catalogue.oe_support (oitm_id, item_code, number, display, makers, articles, computed_at)
                      SELECT $1, $2, x.number, x.display, ARRAY(SELECT jsonb_array_elements_text(x.makers)), x.articles, now()
                        FROM jsonb_to_recordset($3::jsonb) AS x(number text, display text, makers jsonb, articles integer)""",
                   [item["oitm_id"], item["item_code"], json.dumps(rows)]))
    st.append(("""INSERT INTO catalogue.oe_support_item (oitm_id, item_code, candidates, searched, skipped, articles, computed_at)
                  VALUES ($1, $2, $3::text[], $4::text[], $5::jsonb, $6, now())
                  ON CONFLICT (oitm_id) DO UPDATE SET candidates = EXCLUDED.candidates, searched = EXCLUDED.searched,
                    skipped = EXCLUDED.skipped, articles = EXCLUDED.articles, computed_at = now()""",
               [item["oitm_id"], item["item_code"], item["cands"], searched, json.dumps(skipped), len(articles)]))
    r = with_network("database write", lambda: qtx(st))
    if isinstance(r, dict) and r.get("error"):
        raise RuntimeError(f"write failed for {item['item_code']}: {r}")


# ---------------------------------------------------------------- main

def truthy(v):
    return v in (True, "t", "true", "True", 1, "1")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--apply", action="store_true", help="call the API and write the counts")
    ap.add_argument("--limit", type=int, help="at most this many items")
    ap.add_argument("--items", help="only these item codes, comma-separated")
    ap.add_argument("--max-calls", type=int, help="stop after this many API calls")
    ap.add_argument("--max-pages", type=int, default=10, help="pages per number (100 rows each), default 10")
    ap.add_argument("--stop-at-total-calls", type=int,
                    help="stop when the calls recorded in catalogue.oe_search reach this total (run_batch.sh uses it)")
    ap.add_argument("--refresh", action="store_true", help="redo items already done (searches stay cached)")
    ap.add_argument("--probe", metavar="OE_NUMBER", help="one search; print the answer's shape; write nothing")
    a = ap.parse_args()

    if a.probe:
        api = Api(os.environ["RAPIDAPI_KEY"], 3)
        body = api.get(a.probe, 1)
        rows = body.get("articles") or []
        print("top-level keys:", sorted(body.keys()))
        print({k: v for k, v in body.items() if k != "articles"})
        print("rows on page 1:", len(rows), "| distinct articles:", len(compact(rows)))
        print("first row:", json.dumps(rows[0], indent=1)[:1500] if rows else "-")
        return

    q, qtx = db()
    only = [x.strip().upper() for x in a.items.split(",")] if a.items else None
    items, read_from = load_items(q, only)
    our_makers = load_our_makers(q)
    todo = [i for i in items if a.refresh or not truthy(i["done"])]
    for i in todo:
        i["cands_full"] = candidates(i["item_name"], i["article"], i["item_code"], truthy(i["article_is_oe"]), i["main_oe"])
        i["cands"] = [n for n, _ in i["cands_full"]]
    todo = [i for i in todo if i["cands_full"]]
    if a.limit:
        todo = todo[:a.limit]
    print(f"SAP read from the {read_from} mirror; {len(items)} items, {len(todo)} to do; makes: {', '.join(our_makers)}")

    if not a.apply:
        cached = load_cached(q, {n for i in todo for n in i["cands"]})
        distinct = {n for i in todo for n in i["cands"]}
        with open(PLAN_CSV, "w", newline="") as f:
            w = csv.writer(f)
            w.writerow(["item_code", "item_name", "candidates", "already_cached"])
            for i in todo:
                w.writerow([i["item_code"], i["item_name"], " / ".join(s for _, s in i["cands_full"]),
                            " ".join(n for n in i["cands"] if n in cached)])
        print(f"Plan written to {PLAN_CSV}: {len(todo)} items, {len(distinct)} distinct numbers to search at most "
              f"({len(distinct & set(cached))} already cached). Each search is 1 call per 100 articles; the skip rule "
              f"searches fewer. Nothing was called or written.")
        return

    max_calls = a.max_calls
    if a.stop_at_total_calls is not None:
        r = with_network("database", lambda: q("SELECT coalesce(sum(calls), 0) AS n FROM catalogue.oe_search"))
        used = int(r["rows"][0]["n"])
        left = a.stop_at_total_calls - used
        print(f"Calls recorded so far: {used}; budget left in this batch: {max(left, 0)}")
        if left <= 0:
            print("Budget reached.")
            return 0
        max_calls = left if max_calls is None else min(max_calls, left)
    api = Api(os.environ["RAPIDAPI_KEY"], max_calls)
    cache = load_cached(q, {n for i in todo for n in i["cands"]})
    done = 0
    try:
        for i in todo:
            new = {}

            def fetch(n, shown):
                before = api.calls
                try:
                    arts, pages = api.search(shown, a.max_pages)
                    new[n] = {"display": shown, "status": "ok" if arts else "none", "articles": arts, "pages": pages,
                              "calls": api.calls - before, "error": None}
                except (BudgetReached, NetworkDown):
                    raise
                except Exception as e:  # noqa: BLE001  recorded, the item goes on with what it has
                    arts = []
                    new[n] = {"display": shown, "status": "error", "articles": [], "pages": 0, "calls": api.calls - before,
                              "error": str(e)[:500]}
                cache[n] = arts
                return arts

            arts, searched, skipped = plan_item(i["cands_full"], cache.get, fetch)
            rows = support(arts, our_makers)
            save_item(qtx, i, new, arts, searched, skipped, rows)
            done += 1
            top = ", ".join(f"{r['display']} ({r['articles']})" for r in rows[:5])
            errs = [n for n, x in new.items() if x["status"] == "error"]
            if errs:
                print(f"  {i['item_code']}: API error on {', '.join(errs)} (recorded in catalogue.oe_search; "
                      f"redo later with --items {i['item_code']} --refresh)")
            print(f"{i['item_code']}: searched {len(searched)}, skipped {len(skipped)}, {len(arts)} articles, "
                  f"{len(rows)} OE numbers | {top} | calls so far {api.calls}")
    except NetworkDown as e:
        print(f"Stopped, network down: {e}. Items done so far are saved; run again to continue.")
        print(f"This run: {done} items, {api.calls} API calls.")
        return 3
    except BudgetReached:
        print("Stopped: the call budget is used.")
    print(f"Done: {done} items, {api.calls} API calls. Calls logged to {CALLS_CSV}.")
    return 0


if __name__ == "__main__":
    sys.exit(main() or 0)

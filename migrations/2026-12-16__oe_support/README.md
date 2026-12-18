# OE support counts: how many supplier articles list each OE number (2026-12-16)

The 25 OE numbers an item shows should be the ones most supplier articles list (owner, 11-16 Dec 2026). That count
is not in our data, so `02_collect_oe_support.py` asks the Auto Parts Catalog API (RapidAPI, "Equivalent OEM
Numbers") and stores the answers in Parts_Catalog, where the reader ranks by them. The reader change came after the
pilot. Contract: [docs/ITEM_DATA.md](../../docs/ITEM_DATA.md), section 4.

**Collected 16-18 Dec 2026:** 9,358 items, 643,873 counts, 17,539 calls, 1 API error (VAG13915, HTTP 500). The
reader uses them since `../2026-12-10__item_detail/04_item_detail.sql` was changed on 18 Dec: run 04 again after
merging.

**Rules:** numbers are stored normalised (capitals, no spaces, dots or dashes: `7L0 698 151 H` and `7l0698151h`
are one number), shown in the spelling most suppliers use. Up to 3 OE numbers from SAP's ItemName, in SAP's order (the article number is skipped unless a catalogue
cross reference lists it under a car maker; no OE number in ItemName: the catalogue's main OE number). After each
search the next number is skipped when it is already on the OE lists of at least half the articles found: those
articles cover it. A number searched once is reused for every item. Only makes we deal in are counted.

**Size:** 9,417 items; 4,203 have 1 number to search, 2,407 have 2, 2,783 have 3, 24 none. At most 14,802 distinct
numbers; each search is 1 call per 100 articles. The skip rule and reuse cut this; the pilot measures it.

## Run on the DGX

1. **Tables.** Paste `01_oe_support.sql` into the Neon SQL Editor (database Parts_Catalog, role neondb_owner), Run.

2. **Get the script** (in a terminal on the DGX):
   ```bash
   cd ~ && git clone https://github.com/mlaseko/sap-odoo-middleware.git || (cd ~/sap-odoo-middleware && git pull)
   ```
   ```bash
   cd ~/sap-odoo-middleware/migrations/2026-12-16__oe_support
   ```

3. **Settings**, without the values entering the command history:
   ```bash
   export RAPIDAPI_KEY="$(grep -m1 '^RAPIDAPI_KEY=' /home/molasdgx/molas_cleanup/pass_1_2/.env | cut -d= -f2- | tr -d "\"'")"
   ```
   The Parts_Catalog owner connection string (Neon: Connect, database Parts_Catalog, role neondb_owner): run the
   line, paste the string, press Enter (nothing shows while you paste).
   ```bash
   read -rs PARTSCATALOG_NEON_URL && export PARTSCATALOG_NEON_URL
   ```

4. **Plan** (no API call, no write): writes `oe_support_plan.csv`.
   ```bash
   python3 02_collect_oe_support.py
   ```
5. **Probe** one number (1 call, no write) to see the answer's shape and paging:
   ```bash
   python3 02_collect_oe_support.py --probe 7L0698151H
   ```
6. **Pilot**: 20 items, at most 200 calls.
   ```bash
   python3 02_collect_oe_support.py --apply --limit 20 --max-calls 200
   ```
7. **The rest, in the background**, in batches sized to the RapidAPI plan, e.g. 2,000 calls:
   ```bash
   ./run_batch.sh 2000
   ```
   It keeps running if the terminal closes or SSH drops (`nohup`), and writes to `batch.log`:
   ```bash
   tail -f batch.log
   ```
   (Ctrl+C stops watching, not the batch.) Options for the script go after the number:
   `./run_batch.sh 15000 --max-pages 3` reads at most 3 pages (300 rows) per OE number, which keeps the run within a
   20,000-call month (the first 1,110 items averaged 1.9 calls per search; VAG brake pads have up to 7 pages). **Network down** (yours, or the DGX's): the script retries for 10
   minutes, then stops cleanly (items done are saved) and `run_batch.sh` restarts it every 5 minutes until the
   network is back, then continues where it stopped, until the batch's 2,000 calls are used. Three failures in a row
   that are not the network stop the batch. To stop it yourself:
   ```bash
   kill "$(cat batch.pid)"
   ```
   A DGX restart ends the batch: start it again with the same command (the settings of step 3 first).
   `--items VAG10575,BM11615` runs only those items; `--refresh` redoes items already done.

Every call is logged to `oe_support_calls.csv` (time, number, page, HTTP status, seconds).

**Check after the pilot** (Neon SQL Editor):
```sql
SELECT item_code, number, display, makers, articles FROM catalogue.oe_support WHERE item_code = 'VAG10575' ORDER BY articles DESC;
SELECT item_code, searched, skipped, articles FROM catalogue.oe_support_item ORDER BY computed_at DESC LIMIT 20;
SELECT sum(calls) AS calls, count(*) AS searches, round(avg(pages), 1) AS avg_pages FROM catalogue.oe_search;
```

Tests (no API, no database): `python3 test_collect.py`.

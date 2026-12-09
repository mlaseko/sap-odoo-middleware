# One item reader, and the data fixes behind it (2026-12-10)

Creates `catalogue.item_detail(key)`, the one reader every app uses for item details, and fixes the data it
showed wrongly. The contract is [docs/ITEM_DATA.md](../../docs/ITEM_DATA.md).

Run against **Parts_Catalog** as the **database owner** (`neondb_owner`), in this order. Each SQL file is one
transaction, takes a before-image (`catalogue_backup.*`) and writes audit rows (`oitm_cleanup_audit`,
`pass_name = 'item_detail_2026_12_10'`), and is safe to run twice.

| # | File | What it does | How |
|---|---|---|---|
| 1 | `01_brands.sql` | Brand list (`catalogue.brand_alias`, `catalogue.brand_of`); normalised brand on every item; retires VAG10079 | `psql "$PARTSCATALOG_NEON_URL" -f 01_brands.sql` |
| 2 | `02_pictures.sql` | GERMAX/OE pictures by article number; equivalents; removes LR100120's wrong picture and 14 PDF links | `psql "$PARTSCATALOG_NEON_URL" -f 02_pictures.sql` |
| 3 | `03_autohub_link.sql` | Live link to MolasAutoHub (`autohub_live`). First create the read-only login described at the top of the file | `psql "$PARTSCATALOG_NEON_URL" -v autohub_host=… -v autohub_user=catalogue_reader -v autohub_password='…' -f 03_autohub_link.sql` |
| 4 | `04_item_detail.sql` | The reader: `catalogue.item_detail`, `catalogue.item_equivalents` (other brands' numbers on demand), `catalogue.item_stock_prices`, `catalogue.item_picture`, and the `catalogue.shop_stock` view (created only once 03 has linked MolasAutoHub) | `psql "$PARTSCATALOG_NEON_URL" -f 04_item_detail.sql` |
| 5 | `05_sap_brand_cleanup.py` | SAP `U_MdlTEST` set to the brand list, through `PATCH /api/sap/items/{code}`. Dry run by default | `python3 05_sap_brand_cleanup.py`, then `--apply --limit 20`, then `--apply` |
| 7 | `07_equivalents_cleanup.sql` | Other brands' numbers: one row per number and brand (repeats written with and without spaces, or under two spellings of a brand: about 51,000 rows), backed up | `psql "$PARTSCATALOG_NEON_URL" -f 07_equivalents_cleanup.sql` |
| 6 | `06_compare.sql` | Read-only before/after check: no item may lose specifications or OE numbers | `psql "$PARTSCATALOG_NEON_URL" -f 06_compare.sql` |

Then deactivate VAG10079 and the item coded `Item Code` in SAP by hand, and merge the app pull requests that
switch to the reader (Sales App, Data-Sync-Hub, Odoo `vin_parts_shop`): they need 01–04 applied first.

Tested on 10 Dec 2026 against a local copy of Parts_Catalog (all of `oitm` and the smaller tables; the cross
references and vehicle links of 447 sample items): every file ran twice without change on the second run; the
reader answered every sample item (36 ms on average) and, compared with the old readers, no item lost a
specification or an OE number.

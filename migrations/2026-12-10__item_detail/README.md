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
| 4 | `04_item_detail.sql` | The reader: `catalogue.item_detail`, `catalogue.item_stock_prices`, `catalogue.item_picture`, and the `catalogue.shop_stock` view (created only once 03 has linked MolasAutoHub) | `psql "$PARTSCATALOG_NEON_URL" -f 04_item_detail.sql` |
| 5 | `05_sap_brand_cleanup.py` | SAP `U_MdlTEST` set to the brand list, through `PATCH /api/sap/items/{code}`. Dry run by default | `python3 05_sap_brand_cleanup.py`, then `--apply --limit 20`, then `--apply` |
| 6 | `06_compare.sql` | Read-only before/after check: no item may lose specifications; fewer OE numbers only where another make's numbers were dropped, a repeated form was listed once or the list passed 25 | `psql "$PARTSCATALOG_NEON_URL" -f 06_compare.sql` |

**Update of 10 Dec 2026 (evening), after 01–04 were applied:** `04_item_detail.sql` changed (the 25 OE numbers spread
across makers; the item's own supplier article number never listed as an OE number). Run 04 again; nothing else.
`06_compare.sql` now calls the reader once per item (it took over an hour on Neon before).

Then deactivate VAG10079 and the item coded `Item Code` in SAP by hand, and merge the app pull requests that
switch to the reader (Sales App, Data-Sync-Hub, Odoo `vin_parts_shop`): they need 01–04 applied first.

Tested on 10 Dec 2026 against a local copy of Parts_Catalog (all of `oitm` and the smaller tables; the cross
references and vehicle links of 447 sample items): every file ran twice without change on the second run; the
reader answered every sample item (36 ms on average) and, compared with the old readers, no item lost a
specification, and every change in OE numbers was explained (635 other-make numbers, 113 repeated forms, 7 items over 25).

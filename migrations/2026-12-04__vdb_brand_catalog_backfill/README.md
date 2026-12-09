# VIKA / DPA / Borsehung brand-catalogue backfill (2026-12-04)

A one-time backfill applied to the Parts_Catalog Neon database on 2026-12-04. The applied SQL is
`../2026-12-04__vdb_brand_catalog_backfill.sql`. These are the scripts that produced it.

## Why

VIKA, DPA and Borsehung items without a TecDoc article of their own were enriched with details borrowed
from a donor article (another maker's part). The brand catalogue pages (scraped by Tantivy into
`public.neon_tantivy_scraped`) list each article's own OE numbers, aftermarket numbers, vehicles and specs.
This replaces or extends the borrowed data with the brand's own data.

Matching is on **brand + article number only**, never on OEM numbers.

## Scripts

All of them read the connection string from `PARTSCATALOG_NEON_URL` (and `AUTOHUB_NEON_URL` for
MolasAutoHub `Products`). They talk to Neon over its HTTPS SQL endpoint (`q.py`), because port 5432 may be blocked.

| Script | What it does | Writes to |
|---|---|---|
| `q.py` | `q()` runs one query; `qtx()` runs a list of statements as one transaction | — |
| `build.py` | Matches scraped items to SAP and `oitm`; classifies the brand's reference numbers (OEM by maker format, Mercedes `A` handling, else aftermarket); maps brand vehicle lines to TecDoc vehicles; compares specs | `data/stage/*.json` only |
| `load.py` | Creates schema `vdb_backfill` and loads the review tables (`item_match`, `oem_ref`, `vehicle_map`, `fitment_review`, `spec_review`, `oitm_fix`, `orphan_merge`, `doc_line_repoint`, `run_info`) | `vdb_backfill.*` only |
| `apply.py` | Applies the reviewed changes in one transaction, with backups and audit rows. `--print` prints the SQL, `--dry` runs it all and then rolls back | `public.oitm*`, `staging_document_line`, `vdb_backfill.bak_*` |
| `imgcrawl.py` | Reads each in-scope brand page for its product picture link | `data/images.json` |

## Decisions applied

- Names: the brand's part name replaces empty and different names.
- Aftermarket numbers added as `iam_equivalent`.
- In-scope items without an `oitm` row (7) were left alone; no rows created.
- Vehicles: links the brand does not list were relabelled `borrowed_not_in_brand`. The exception is links to
  makes the part cannot fit, which were removed (e.g. BM13081, a BMW coolant pipe, linked to Mercedes Sprinter).
  Cross-make sharing (VW Transporter/Crafter with Mercedes Sprinter, V-belts) is kept.
- Specs: the brand value replaces ours for paired article numbers, more specific values, and agreed real
  disagreements (`vdb_backfill.spec_brand_wins`). Otherwise ours is kept.
- Duplicate `oitm` rows without an item code, for the same article, were merged into the item's row and retired.

## Results (2026-12-04)

| Change | Rows |
|---|---|
| Names replaced | 126 |
| Canonical OEM numbers fixed or filled | 332 |
| Brand OEM numbers added | 1,226 |
| Aftermarket numbers added | 749 |
| `oitm_extracted_oems` rows added | 1,488 |
| Vehicle links added (`brand_catalog`) | 76,934 |
| Wrong-make borrowed links removed | 1,149 |
| Borrowed links relabelled `borrowed_not_in_brand` | 4,134 |
| Specs added or replaced | 411 |
| Duplicate `oitm` rows merged and retired | 47 |
| Invoice lines matched to the existing item | 16 |

## Not done

- **Pictures.** The brand pictures are on the brands' own Amazon S3 storage, which refuses requests from
  other sites. Linking to them would show broken pictures, so the donor pictures stay. To finish: get the
  picture files from the supplier, upload them to our object storage, then point `oitm.image_url` at
  them and add an `oitm_image` row (source `brand_catalog`).
- Held items that need fixes in SAP first (article differs from the brand page, or lost a leading zero).

## Undo

Every row changed or deleted is saved in `vdb_backfill.bak_*`:
- `bak_oitm`: header rows as they were;
- `bak_vehicle`, `bak_specification`, `bak_article_criteria`;
- `bak_doc_lines`;
- `bak_orphan_*`: the retired rows' child tables and related-parts links.

The retired rows themselves are in `oitm_ghost_archive`. Name and canonical OEM changes, and the retirements,
are logged in `oitm_cleanup_audit` with `pass_name = 'vdb_backfill'`. New rows can be found by:
- `fitment_source = 'brand_catalog'`;
- cross-reference `source` in (`vikadpa_scrape`, `borsehung_scrape`);
- `extracted_by = 'vdb_brand_catalog'`.

## Pictures (added 2026-12-09)

The brand pictures can't be linked to: the brands' S3 storage refuses other sites. The Tantivy service
(on an office computer, behind ngrok) later collected them, matched to our items on brand + article number.
So the pictures are kept in Parts_Catalog and the middleware serves them:

| Script | What it does | Writes to |
|---|---|---|
| `tantivy_img.py` | For each in-scope item, reads the Tantivy record by SAP item code, requires the same brand + article, downloads the picture and checks it is a real image | `imgs/`, `data/tantivy_images.json` |
| `load_images.py` | Runs `../2026-12-09__oitm_image_file.sql` and loads the pictures into `catalogue_media.oitm_image_file` (idempotent) | `catalogue_media.*` |
| `apply_pictures.py` | Points `oitm.image_url` and `oitm_image` at `https://molas-api.app/autohub/catalogue-images/{id}.jpg`, with backup (`vdb_backfill.bak_image_oitm`, `bak_oitm_image`) and audit (`image_from_tantivy`). Run only once the middleware with `CatalogueImagesController` is deployed | `public.oitm`, `public.oitm_image` |

491 of the 492 in-scope items have a picture (18.7 MB); MB100955 (Borsehung B1T028) has none.

# Item data: the one reader and the one contract

**This is the only document that describes an item's details** (identity, brand, pictures, part numbers,
specifications, vehicles, stock, price and status) for every Molas app. Other repositories link here and
describe only how they display the data. When the reader or any source below changes, update this file in
the same pull request. If you find another document describing these fields, replace it with a link here.

Owner decisions behind it: 9–10 Dec 2026.

## 1. Who reads item details, and how

All apps call one function in the Parts_Catalog database:

```sql
SELECT catalogue.item_detail('LR100149');            -- by our item code
SELECT catalogue.item_detail('oitm:542');            -- by catalogue row id (oitm.id)
SELECT catalogue.item_detail('tecdoc:1234567');      -- by TecDoc article id: our item carrying that article
SELECT catalogue.item_detail('LR100149', 'staff');   -- staff view (see 3)
SELECT * FROM catalogue.item_stock_prices(ARRAY['LR100149','VAG12861']);   -- lists: stock and price only
SELECT catalogue.item_picture(542);                   -- an item's main picture (the same as item_detail's)
SELECT * FROM catalogue.shop_stock;                   -- live stock and retail price of every item with stock
```

Lists (shop listings, search results) use `item_stock_prices` or `shop_stock` for stock and price, and
`item_picture` for the picture, so a list and the item's details never disagree.

| App | Where | Audience |
|---|---|---|
| Sales App (`molas-sales-app-pilot-v2`) | `server/product-details.ts`, the "i" pop-up in Find by VIN and part search | staff |
| Data-Sync-Hub (`data-sync-hub`) | the shared article-detail dialog (every page that opens it) | staff |
| Odoo website parts shop (`molas_lubes`, `vin_parts_shop`) | part pages and listings | public |

One page view is one database query. No API call is made, and nothing is copied.

**The one exception:** a TecDoc article that is not one of our items (Data-Sync-Hub's Parts Search and
Stock Classification list TecDoc's whole range) has no item details. `item_detail('tecdoc:…')` answers
`found: false, reason: not_our_article`, and Data-Sync-Hub shows TecDoc's own article for it.

## 2. Item codes are not part numbers (Land Rover especially)

Our item codes look like part numbers. Land Rover is the dangerous case: our codes `LR100001`–`LR102393` have
exactly the format of Land Rover OE numbers ("LR" + 6 digits), and **some of them are real Land Rover OE
numbers of other parts**. Example: `LR100072` is our item code for brake pads, and also Land Rover's OE number
for the control arm bush sold as our `LR100255`.

Rules, everywhere:

1. A number equal to **the item's own** item code is never shown as its OE number or article number; it is the
   code leaking into a number field (`LR100697`'s catalogue article was its own code).
2. An "LR" + 6-digit number on an item that equals **another** of our item codes **stays** an OE number and is
   labelled: `alsoOurItemCode: {itemCode: "LR100072", description: "BRAKE PADS"}`. Show it as
   "LR100072 (also our item code for BRAKE PADS)". Never hide it, never treat it as a link to that item.
3. Other makes' item codes (`BM…`, `VAG…`, `MB…`, `FRD…`, `MINI…`, `VOL…`, `LUB…`) cannot be real OE numbers
   in that format; when one appears in a number field it is a leak and is hidden.
4. Matching by article or OE number (pictures, duplicates, stock) never uses the item code.
5. A search for an item code must say which hits are **the item** and which **carry that number as an OE number**.

History: `migrations/2026-07-13__cleanup_internal_sku_leaked_as_oem.sql` removed internal codes leaked into
`oitm_cross_reference`. The extracted numbers and SAP item names still contain genuine Land Rover OE numbers
that look like our codes (rule 2).

## 3. Audiences and privacy

| | public | staff |
|---|---|---|
| Retail price (SAP list 3, VAT inclusive) | yes | yes |
| Sister-company price (list 5) | no | yes |
| Cost (list 1) | **never** | **never** |
| Stock total, available | yes | yes |
| Stock per warehouse | no | yes |

List 5 is cost + half the gross profit, so with retail it reveals cost: never send `staff` to a customer-facing
page. Cost is read only by Data-Sync-Hub's Price Management, which talks to SAP through the middleware.

## 4. What the reader returns, and where each field comes from

Freshness: **live** = the MolasAutoHub mirror, kept within minutes of SAP by the SAP-side sync, read through
the `autohub_live` link (`03_autohub_link.sql`). **catalogue** = Parts_Catalog tables, changed by the
enrichment jobs and the migrations in `migrations/`.

| Field | Source | Freshness |
|---|---|---|
| `item.itemCode`, `item.description` (SAP `U_Item_Name`), `item.sapName` (`ItemName`) | MolasAutoHub `Products` | live |
| `item.articleNumber` | SAP `U_Article_No` (blank when it is the item code) | live |
| `item.articleIsOeNumber` | true when SAP's article is one of the item's OE numbers | live + catalogue |
| `item.brand` | `catalogue.brand_of(SAP U_MdlTEST)` (section 5) | live |
| `item.brandOriginal` | SAP `U_MdlTEST` as typed | live |
| `stock.onHand / available / committed / onOrder`, `stock.warehouses` (staff) | MolasAutoHub `WarehouseInventory` | live |
| `price.retail` (VAT inclusive), `price.sisterCompany` (staff), `price.currency` | MolasAutoHub `ItemPriceLists` (one row per item code and SAP price list): list 3 is retail, list 5 the sister company; an empty currency means unpriced | live |
| `catalogue.*` (product name, supplier, article, TecDoc id, EAN, weight, part group/component, kit) | `oitm` | catalogue |
| `detailsFrom` | `oitm` against SAP (section 6) | catalogue |
| `status` (lookup status, usable, note, physical check) | `oitm.lookup_status`, `oitm_physical_verification` | catalogue |
| `show` | usable status, or stock on hand > 0 | live + catalogue |
| `pictures.main`, `pictures.gallery` | section 7 | catalogue |
| `oeNumbers` (at most 25), `oeNumbersTotal` | `oitm.canonical_oem_number`, `oitm_cross_reference` (type `oem`), `oitm_extracted_oems` (class `oem`), the numbers in SAP's item name | catalogue + live |
| `kitContents` | `oitm_extracted_oems` (`kit_component`, `possible_kit_component`) | catalogue |
| `specifications` | `oitm_specification`, then `oitm_article_criteria`, then the brand's own page (`neon_tantivy_scraped`) when neither has any. A name with the same value once; different values all kept ("Fitting Position: Front" and "…: Lower"); a name without a value is a yes/no fact (`value` null); "Inner Diameter [mm]" is "Inner Diameter" in mm; a combined value that only repeats the others ("Front; Lower" beside "Front" and "Lower") is left out | catalogue |
| `vehicles` (first 300), `vehiclesTotal`, `vehiclesBorrowed` | `oitm_compatible_vehicle` + `tecdoc_vehicle`, `tecdoc_vehicle_model`, `tecdoc_manufacturer` | catalogue |
| `fitText` | Germax `fit_for_auto`, brand page applications: only when there are no vehicle links | catalogue |
| `position` (axle, side, vertical position, form), `component` | `demand.component_dim` | rebuilt daily |
| `categories` | `oitm_category` | catalogue |
| `factoryCodes` (with meanings) | `oitm_factory_codes` + `pr_codes` | catalogue |
| `relatedParts` (first 50), `relatedPartsTotal` | `oitm_related_parts` | catalogue |

When the link to MolasAutoHub is missing or failing, the reader still answers: identity and stock from
`NeonAutoHubProducts` and `oitm.stock_on_hand`, with `live: false`, their date and `liveError`, and **no price**.
The stock copy stopped on 5 Dec 2026.

**`oitm.sell_price_tzs` is not a selling price and is never shown, anywhere.** An audit of 27 Sep 2026
(inventory_management_tool `price_gate/MIDDLEWARE_SPEC.md`) found it holds **cost (PL01)** on invoice-created items
(LR102252: 2,598,750) and PL02 on others; it was last set on 9 Aug 2026. The Odoo shop showed it until 10 Dec 2026.
Prices come only from SAP's price lists (live, list 3 for retail).

An item in SAP but not in the catalogue (about 1,200) still answers, with SAP details, live stock and price,
and `status.note` "Not in the parts catalogue yet".

### Which numbers are shown (owner decisions, 10 Dec 2026)

- **Only the cross-reference OE numbers** (the car makers' numbers an item carries: `oitm.canonical_oem_number`,
  `oitm_cross_reference` rows of type `oem`, `oitm_extracted_oems` class `oem`, the numbers in SAP's item name).
  **Suppliers' article numbers are not shown**: neither other brands' numbers (`oitm_cross_reference` rows of type
  `iam_equivalent`, e.g. FEBI 175233) nor supplier part numbers (`oitm_extracted_oems` class `supplier_part`). They
  stay in the catalogue for matching and search, not for display.
- **Only the makes we deal in**, the car makers of our SAP item groups (`catalogue.item_group`: BMW, MINI, VAG (VW,
  Audi, Skoda, Seat, Cupra, Porsche), Mercedes-Benz (and Smart), Land Rover (and Jaguar, Rover), Ford, Volvo), whatever
  the item's own group: a BMW item keeps a Land Rover or Ford OE number it shares, never a Nissan, Citroën or Toyota
  one. A number with no maker recorded (SAP's item name, the main OE number) is kept. On the test sample this dropped
  605 of 3,137 OE numbers, all of makes we do not deal in.
- **At most 25, SAP's first, then the best confirmed.** `oeNumbersTotal` says how many there are; show "25 of N"
  when it is more. The order (owner, 11 Dec 2026):
  1. **SAP's ItemName numbers, in SAP's order.** SAP's `ItemName` holds the item's OE numbers and then its article
     number, '/'-separated (`7L0698151Q/7L0698151H/66980007901`); these are the numbers the business recorded. An
     article number in it is skipped unless a catalogue cross reference lists it under a car maker (AUTOSTAR's BMW
     `37146784696` on BM10855 stays). `U_OE_Numbers` is not used.
  2. **The catalogue's main OE number.**
  3. **The rest, the numbers most supplier articles list first** (`listedBy`, from `catalogue.oe_support`, owner 18 Dec
     2026), then those more of our sources confirm (`confirmedBy`: SAP's ItemName, the main number, each
     cross-reference source, the extracted numbers, Germax's list, which only confirms).
     **Numbers we do not hold are added** when many suppliers list them: listed by at least **10% of the item's
     articles** (and at least 2). VAG10575 (VIKA brake pads, 85 articles) goes from 4 numbers to 21, adding
     7L6698151C (81), 7L0698151D (80), the Porsche 955 351 939 00-08 and Mercedes 4634205500 (49); rarer revisions
     listed by 2-8 articles (7L0698151A: 6) are not shown, but stay in `catalogue.oe_support`. Notes are left out
     ("Part of 11127823181", "(10x)", "... kit"). **On a VAG item an added VAG number must be of the item's own part
     group**, the middle three digits of its own VAG numbers (7L0 698 151 H: 698 brake pads); pad-and-disc kits list
     disc numbers (1J0 615 115, group 615) on pad articles, arm kits tie-rod numbers (4F0 419 811 C) on control arms.
     On the test sample this filter dropped 180 of 1,342 numbers above the 10% line. Numbers we already hold are
     never dropped by these rules.
  4. **Every maker in turn** among equally confirmed numbers: up to 12 places in all for the makes of the item's own
     group (`catalogue.item_group`: BMW and MINI for a BM item; a number with no maker counts as the item's own;
     SAP's numbers count toward the 12); then every other maker, its first number, then its second… (makers with
     more numbers first); then the rest of the item's own. BM11615, a BMTSR lambda sensor with 795 numbers of 73
     makers, shows its 5 SAP numbers, 7 more BMW numbers and one each of VW, Audi, Porsche, Ford, Mercedes-Benz, Seat,
     Jaguar, Skoda, Rover, Land Rover and Ford USA; before the maker rule it showed 25 Audi numbers.
- **How many supplier articles list a number is not in our data.** Parts_Catalog holds TecDoc OE lists only for the
  articles behind our own items (VIKA, DPA, Borsehung, FEBI), and the other suppliers' articles only as article
  numbers (`iam_equivalent`), without their OE lists. So the counts come from the API ("Equivalent OEM Numbers",
  `/articles-oem/search-all-equal-oem-no`): `migrations/2026-12-16__oe_support` collected them into
  `catalogue.oe_support` (16-18 Dec 2026: 9,358 items, 643,873 counts, 17,539 calls; up to 3 SAP ItemName numbers
  searched per item, at most 3 pages each; a number already on at least half the articles found is not searched
  again). Refreshing them is a new run of that script (it costs API calls).
- **The maker's format only orders, never hides.** Cross references labelled with a maker also hold suppliers'
  numbers (BM10855: `08.42.024`, `10-RS-0005`, `17SKV444` marked BMW, from source `articles-oem-backfill`). Formats
  are defined only where a make's numbers are regular: BMW/MINI (11 digits or 5+letter+5; the 7-digit short form
  next), Mercedes-Benz (A + 10 digits and a suffix, N standard parts), VAG/Porsche (3+3+3 with index letters, N, G/B/D
  fluids, Porsche 11 digits). Other makes, and numbers with no maker, count as in format. A strict filter was not used:
  it would also have dropped genuine numbers (BMW `11515A05704`, Porsche `955 606 275 05`, Mercedes `N000000003905`).
- **A number already listed in another form is not listed again** (and not counted): with `part`, `kit`, `cpl` or
  `set` added (`37140141444part`), or BMW's 7-character short form of an 11-character number listed (`0141444` of
  `37140141444`, `5A05704` of `11515A05704`), or Mercedes' A-prefixed form (`A4634205500` = `4634205500`).

## 5. Brand

- **One brand list:** `catalogue.brand_alias` (every spelling, in capitals with single spaces, maps to one
  brand). TecDoc's spelling where TecDoc knows the brand (`LEMFORDER` → `LEMFÖRDER`, `MANN FILTER` → `MANN-FILTER`);
  owner decisions for the rest. A spelling with no known maker (`TAIWAN`, `TWN`, a part number typed as brand)
  is `UNBRANDED`.
- `catalogue.brand_of(text)` gives the brand for any spelling: exact spelling, else the same letters and digits
  when they point at one brand (`VICTORREINZ` → `VICTOR REINZ`), else the spelling in capitals.
- The item's brand is SAP's `U_MdlTEST` (the brand of record, decision 26 Sep 2026) through `brand_of`; then the
  catalogue's own fields. `oitm.original_brand_normalized` holds the same value for every item (backfilled
  10 Dec 2026). `oitm.supplier_name` is **not** the item's brand: on borrowed details it is the donor's.
- SAP's own spellings were cleaned to the same list (`05_sap_brand_cleanup.py`).
- **A new spelling appears:** add a row to `catalogue.brand_alias` (a migration), never a rule in app code.

## 6. Borrowed details (`detailsFrom`)

Many SAP items have no TecDoc article of their own (the maker is not in TecDoc, or the item has no article
number). Enrichment then finds an article in TecDoc by the item's OE or aftermarket numbers and **borrows** its
details (specs, vehicles, picture). Often SAP's article number is itself an OE number.

| `detailsFrom.kind` | Meaning |
|---|---|
| `own` | the catalogue article is SAP's article (or, with no SAP article, the same brand) |
| `borrowed` | the details belong to another article: `brand` and `articleNumber` name it, `matchedByNumber` is the shared number. `brand` is null when the catalogue did not record the donor's brand |
| `unknown` | the catalogue has no article number for the item |

Show borrowed details as such ("Details from BILSTEIN 19-240329, matched by OE number 33526867865"); never present
the donor's article or brand as the item's own.

Counts on 10 Dec 2026: 1,703 items use an OE number as SAP article; 2,590 borrow details from another brand.

## 7. Pictures

`pictures.main` is `catalogue.item_picture(oitm_id)`, the first of, in this order (lists use the same function);
`pictures.gallery` lists them all, each with its `source`:

1. `physical_check`: the photo taken at a physical check (`oitm_physical_verification.physical_photo_url`).
2. `oitm.image_url`.
3. The item's gallery, `oitm_image`, in `sort_order`.
4. For a GERMAX item: Germax's product picture for SAP's article number (`neon_germax_products`).
5. The TecDoc picture of the catalogue article (`tecdoc_article.image_url`).

PDFs are never pictures. Sources: `tantivy_catalog` (VIKA/DPA/Borsehung brand pictures stored in
`catalogue_media.oitm_image_file`, served at `https://molas-api.app/autohub/catalogue-images/{id}.jpg`),
`germax` (Germax's own picture of the item), `germax_equivalent` (Germax's picture of the same part, for an
item of another brand: say so), `tecdoc` / `tecdoc_media` (on borrowed details: the donor article's picture).

Rule for GERMAX and OE items (owner, 10 Dec 2026): the picture is related **by article number**, never by the
visual audit's description and never by item code: GERMAX items by SAP article = Germax article; OE (genuine)
items by SAP article = one of the Germax product's OE numbers.

## 8. Status, and which items are shown

`status.usable` is true for lookup statuses `found`, `oem_matched`, `verified`, `verified_replaced`,
`completed`, `supplier_corrected`, `visual_enriched`. The others (`not_found`, `pending`, `sap_listed`,
`oem_matched_kit`, `error`) come with `status.note`. `show` is true when the status is usable **or** the item
has stock (owner, 9 Dec 2026: items with stock are shown, with the note). 400 of the 435 such items had stock.

## 9. Not in the reader, on purpose

- Cost and every price list but 3 and 5: Price Management only.
- `oitm.sell_price_tzs`: holds cost on some items (section 4); never a price to show.
- Demand figures (`demand.item_demand`, movement clock): their own pages.
- Pricing overrides and review queues, audit tables, `*_backup*` and `vdb_backfill.bak_*` tables.
- `oitm.specs_json`: everything in it is also in `oitm_specification` / `oitm_article_criteria`.

## 10. Data fixes of 10 Dec 2026 (`migrations/2026-12-10__item_detail/`)

| Step | What |
|---|---|
| `01_brands.sql` | Brand list and `brand_of`; normalised brand on every item; VAG10079 retired (unused) |
| `02_pictures.sql` | GERMAX items get Germax's own picture by article number (about 870 items); OE items by OE number; 7 other-brand items get the equivalent Germax picture; LR100120's wrong picture removed; 14 PDF links cleared |
| `03_autohub_link.sql` | The live link to MolasAutoHub (`autohub_live`) |
| `04_item_detail.sql` | The reader, `item_stock_prices`, `item_picture`, and the `shop_stock` view (needs 03 first) |
| `05_sap_brand_cleanup.py` | SAP spellings set to the brand list through the middleware (about 834 items) |
| `06_compare.sql` | Read-only before/after check |

Every change wrote a before-image (`catalogue_backup.*`) and an audit row (`oitm_cleanup_audit`,
`pass_name = 'item_detail_2026_12_10'`).

**Open items:**

- `LR102363`: SAP describes it as "Piston Rings", but its article GL3564 is Germax's engine timing cover. Fix one
  of them in SAP; its picture was left as it is.
- `VAG10079` (unused) and the item coded `Item Code` (a spreadsheet header imported as an item): deactivate
  in SAP by hand; the middleware has no endpoint for that.
- 29 GERMAX items still have no Germax picture of their own: search germaxparts.com by article number.
- The nightly job that copied SAP into `NeonAutoHubProducts` / `oitm.stock_on_hand` stopped on 5 Dec 2026. It is
  not in our repositories (it may run on the DGX). The reader no longer needs it; anything still reading those
  columns for stock should use `catalogue.item_stock_prices`.

## 11. Changing the reader

1. Change `catalogue.item_detail` / `catalogue.item_facts` in a new migration (copy the function, never edit an
   applied file's history), and this document, in one pull request.
2. Run the new migration on Parts_Catalog as the database owner; run `06_compare.sql` (or an equivalent check) to
   prove no item loses data.
3. Apps read new fields only after the migration is applied.

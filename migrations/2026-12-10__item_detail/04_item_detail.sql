-- 04  The one item reader: catalogue.item_detail(key [, audience]).                 (2026-12-10)
--
-- Every app that shows an item's details (Sales App, Data-Sync-Hub, the Odoo website shop) calls this one
-- function, so they all show the same data from the same sources. The contract (every field, its source and
-- how current it is) is docs/ITEM_DATA.md; change the two together, in the same pull request.
--
--   SELECT catalogue.item_detail('LR100149');              -- by our item code
--   SELECT catalogue.item_detail('oitm:542');              -- by catalogue row id
--   SELECT catalogue.item_detail('tecdoc:1234567');        -- by TecDoc article id (our catalogue row for it)
--   SELECT catalogue.item_detail('LR100149', 'staff');     -- + sister-company price and stock per warehouse
--   SELECT * FROM catalogue.item_stock_prices(ARRAY['LR100149','VAG12861']);   -- lists: stock and price only
--
-- Never returns cost (SAP price list 1), and never oitm.sell_price_tzs, which holds cost on some items (audit
-- 2026-09-27). 'public' returns retail (list 3) and total availability;
-- 'staff' adds the sister-company price (list 5) and the warehouses.
-- Live SAP identity, stock and prices come through autohub_live (03). Without the link, or when it fails,
-- the reader still answers from Parts_Catalog's own copies and says so ("live": false, with their date).
--
-- Run after 01 (and 03 for live values), as the database owner:   psql "$PARTSCATALOG_NEON_URL" -f 04_item_detail.sql
-- Re-runnable (CREATE OR REPLACE).

BEGIN;

CREATE SCHEMA IF NOT EXISTS catalogue;

-- A part number for comparing: capitals, letters and digits only, without a trailing "+" (TecDoc's kit mark).
CREATE OR REPLACE FUNCTION catalogue.norm_no(p text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT NULLIF(upper(regexp_replace(regexp_replace(btrim(coalesce(p, '')), '\+$', ''), '[^A-Za-z0-9]', '', 'g')), '')
$$;

-- How well a number fits its maker's OE number format: 0 the maker's full format (or a make, or no maker, with no
-- format defined here), 1 a short form (BMW's 7-digit form, the last 7 of the 11), 2 not the maker's format. Only used
-- to ORDER the OE numbers, never to hide one: cross references labelled with a maker also hold suppliers' numbers
-- (BM10855: '08.42.024', '10-RS-0005' and '17SKV444' marked BMW), and the 25 shown should be the maker's own.
-- Formats only for the makes whose numbers are regular: BMW/MINI (11 digits, the newer 5+letter+5), Mercedes-Benz
-- (A + 10 digits and a suffix, N standard parts), VAG/Porsche (3+3+3 with index letters, N, G/B/D fluids,
-- Porsche 11 digits). (owner, 10 Dec 2026)
CREATE OR REPLACE FUNCTION catalogue.oe_format_rank(p_maker text, p_number text) RETURNS integer
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT CASE
    WHEN m IN ('BMW', 'MINI') THEN CASE WHEN n ~ '^([0-9]{11}|[0-9]{5}[A-Z][0-9A-Z]{5})$' THEN 0 WHEN n ~ '^[0-9]{7}$' THEN 1 ELSE 2 END
    WHEN m LIKE 'MERCEDES%' OR m IN ('MB', 'SMART', 'DAIMLER')
      THEN CASE WHEN n ~ '^(A?[0-9]{10}([0-9]{2}|[0-9]{4}|S[0-9])?|N[0-9]{9,13})$' THEN 0 ELSE 2 END
    WHEN m IN ('VAG', 'VW', 'VOLKSWAGEN', 'AUDI', 'SKODA', 'SEAT', 'CUPRA', 'PORSCHE')
      THEN CASE WHEN n ~ '^([0-9A-Z]{3}[0-9]{6}[A-Z]{0,3}|N[0-9]{6,10}[0-9A-Z]{0,2}|[GBD][0-9]{3}[0-9A-Z]{3,8}|[0-9]{11})$' THEN 0 ELSE 2 END
    ELSE 0 END
  FROM (SELECT upper(regexp_replace(coalesce(p_maker, ''), '[^A-Za-z]', '', 'g')) AS m, catalogue.norm_no(p_number) AS n) x
$$;

-- Where a picture address comes from, by its host.
CREATE OR REPLACE FUNCTION catalogue.picture_source(p_url text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT CASE
    WHEN p_url ~* '^https?://([^/]*\.)?your-objectstorage\.com/' THEN 'tecdoc'
    WHEN p_url ~* '^https?://([^/]*\.)?germaxparts\.com/' THEN 'germax'
    WHEN p_url ~* '/autohub/catalogue-images/' THEN 'catalogue_media'
    ELSE 'other' END
$$;

-- The lookup statuses that count as a usable catalogue article (Data-Sync-Hub's list, oitm-usable-status).
CREATE OR REPLACE FUNCTION catalogue.status_usable(p text) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT coalesce(p IN ('found', 'oem_matched', 'verified', 'verified_replaced', 'completed', 'supplier_corrected', 'visual_enriched'), false)
$$;

CREATE OR REPLACE FUNCTION catalogue.status_note(p text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT CASE p
    WHEN 'not_found' THEN 'No catalogue article was found for this item yet: the details may be incomplete.'
    WHEN 'pending' THEN 'The catalogue lookup for this item is still pending: the details may be incomplete.'
    WHEN 'sap_listed' THEN 'Listed from SAP; not yet matched to a catalogue article.'
    WHEN 'oem_matched_kit' THEN 'A kit awaiting review: some details may describe a single part of it.'
    WHEN 'error' THEN 'The catalogue lookup for this item failed.'
    ELSE NULL END
$$;

-- SAP item groups and their car makers: the makes we deal in (owner decision, 10 Dec 2026). Any item shows only the
-- OE (cross-reference) numbers of these makes, whatever its own group (a BMW item keeps a Land Rover or Ford OE number
-- it shares, never a Nissan one), at most 25. Suppliers' article numbers (other brands' numbers) are not shown.
-- Makers are matched on letters and digits from the start ("FORDUSA" is FORD, "MERCEDESBENZ" MERCEDES).
-- Change the list here, never in app code.
CREATE TABLE IF NOT EXISTS catalogue.item_group (
    prefix     text PRIMARY KEY,          -- the item code's prefix: BM10679 -> BM
    sap_group  integer,                   -- SAP item group (OITB)
    name       text NOT NULL,
    oe_makers  text[] NOT NULL DEFAULT '{}'
);
INSERT INTO catalogue.item_group (prefix, sap_group, name, oe_makers) VALUES
  ('BM',   104, 'BMW',           '{BMW,MINI}'),
  ('VAG',  105, 'VAG',           '{VAG,VW,VOLKSWAGEN,AUDI,SKODA,SEAT,CUPRA,PORSCHE}'),
  ('MB',   106, 'Mercedes Benz', '{MERCEDES,MB,SMART,DAIMLER}'),
  ('LUB',  107, 'Lubricants',    '{}'),
  ('LR',   108, 'Land Rover',    '{LANDROVER,JAGUAR,ROVER,JLR}'),
  ('FRD',  109, 'FORD',          '{FORD}'),
  ('MINI', 110, 'MINI',          '{MINI,BMW}'),
  ('VOL',  111, 'VOLVO',         '{VOLVO}')
ON CONFLICT (prefix) DO NOTHING;
GRANT SELECT ON catalogue.item_group TO PUBLIC;

-- The item group of an item code (its prefix), or null.
CREATE OR REPLACE FUNCTION catalogue.item_group_of(p_item_code text) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT g.prefix FROM catalogue.item_group g
   WHERE upper(coalesce(p_item_code, '')) ~ ('^' || g.prefix || '[0-9]') ORDER BY length(g.prefix) DESC LIMIT 1
$$;

-- A car maker's name is one of the makes we deal in ("LAND ROVER", "LAND_ROVER", "Ford USA", "MERCEDES-BENZ").
CREATE OR REPLACE FUNCTION catalogue.maker_is_ours(p_maker text) RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM catalogue.item_group g, unnest(g.oe_makers) mk
                  WHERE upper(regexp_replace(coalesce(p_maker, ''), '[^A-Za-z0-9]', '', 'g')) LIKE mk || '%')
$$;


-- An item's main picture: one order for every app (the reader's pictures.main, the Odoo shop's listings and part pages).
--   1 the photo from the latest physical check  2 oitm.image_url  3 the item's gallery (oitm_image, in order)
--   4 GERMAX items: Germax's picture for SAP's article number  5 the TecDoc picture of the catalogue article.
-- PDFs are never pictures. Step 4 reads SAP's article from Parts_Catalog's copy (article numbers rarely change).
CREATE OR REPLACE FUNCTION catalogue.item_picture(p_oitm_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT url FROM (
    (SELECT pv.physical_photo_url AS url, 1 AS prio, 0 AS ord FROM public.oitm_physical_verification pv
      WHERE pv.oitm_id = p_oitm_id AND pv.physical_photo_url ~* '^https?://'
      ORDER BY coalesce(pv.checked_at, pv.snapshot_taken_at) DESC NULLS LAST, pv.id DESC LIMIT 1)
    UNION ALL
    SELECT o.image_url, 2, 0 FROM public.oitm o WHERE o.id = p_oitm_id
    UNION ALL
    SELECT i.url, 3, coalesce(i.sort_order, 0) FROM public.oitm_image i WHERE i.oitm_id = p_oitm_id
    UNION ALL
    (SELECT g.image_url, 4, 0 FROM public.oitm o
       JOIN public."NeonAutoHubProducts" h ON h."ItemCode" = o.item_code
       JOIN public.neon_germax_products g ON catalogue.norm_no(g.germax_article_number) = catalogue.norm_no(h."U_Article_No")
      WHERE o.id = p_oitm_id AND o.original_brand_normalized = 'GERMAX' AND coalesce(g.image_url, '') <> ''
        AND catalogue.norm_no(h."U_Article_No") IS DISTINCT FROM catalogue.norm_no(o.item_code)
      ORDER BY (g.item_code = o.item_code) DESC, g.item_code LIMIT 1)
    UNION ALL
    (SELECT ta.image_url, 5, 0 FROM public.oitm o JOIN public.tecdoc_article ta ON ta.tecdoc_article_id = o.tecdoc_article_id
      WHERE o.id = p_oitm_id LIMIT 1)
  ) x
  WHERE url ~* '^https?://' AND url !~* '\.pdf($|\?)'
  ORDER BY prio, ord LIMIT 1
$$;

-- Everything the catalogue knows about one catalogue row. p_sap carries the item's SAP identity
-- (itemCode, article, nameSap, brand), read by item_detail, live or from the copy.
CREATE OR REPLACE FUNCTION catalogue.item_facts(p_oitm_id integer, p_sap jsonb) RETURNS jsonb
LANGUAGE sql STABLE AS $$
WITH
o AS (SELECT * FROM public.oitm WHERE id = p_oitm_id),
own AS (
  SELECT catalogue.norm_no(coalesce(p_sap->>'itemCode', (SELECT item_code FROM o))) AS own_code,
         catalogue.norm_no(p_sap->>'article') AS sap_art,
         catalogue.norm_no((SELECT article_number FROM o)) AS cat_art_raw
),
own2 AS (  -- an article equal to the item's own code is that code leaking in, never an article number
  SELECT own_code, CASE WHEN sap_art = own_code THEN NULL ELSE sap_art END AS sap_art,
         CASE WHEN cat_art_raw = own_code THEN NULL ELSE cat_art_raw END AS cat_art FROM own
),
our_codes AS (
  SELECT catalogue.norm_no(item_code) AS c FROM public.oitm WHERE item_code IS NOT NULL
  UNION SELECT catalogue.norm_no("ItemCode") FROM public."NeonAutoHubProducts" WHERE "ItemCode" IS NOT NULL
),
raw_nums AS (
  SELECT (SELECT canonical_oem_number FROM o) AS raw, 'oem' AS kind, NULL::text AS maker, 'catalogue' AS source, 1 AS prio,
         NULL::bigint AS pos
  UNION ALL
  SELECT r.oem_number, CASE WHEN coalesce(r.reference_type, 'oem') = 'oem' THEN 'oem' ELSE 'equivalent' END,
         r.manufacturer_name, coalesce(r.source_provider, r.source, 'catalogue'), CASE WHEN coalesce(r.reference_type, 'oem') = 'oem' THEN 2 ELSE 5 END,
         NULL
    FROM public.oitm_cross_reference r WHERE r.oitm_id = p_oitm_id
  UNION ALL
  SELECT e.normalized,
         CASE WHEN e.classification = 'oem' THEN 'oem' WHEN e.classification = 'supplier_part' THEN 'supplier'
              WHEN e.classification IN ('kit_component', 'possible_kit_component') THEN 'kit' END,
         e.suspected_manufacturer, 'extracted', 3, NULL
    FROM public.oitm_extracted_oems e WHERE e.oitm_id = p_oitm_id AND e.classification IN ('oem', 'supplier_part', 'kit_component', 'possible_kit_component')
  UNION ALL
  -- SAP's ItemName: the item's OE numbers, then its article number, '/'-separated (owner: the OE numbers SAP holds)
  SELECT x.t, 'oem', NULL, 'sap_item_name', 4, x.ord
    FROM regexp_split_to_table(coalesce(p_sap->>'nameSap', ''), '/') WITH ORDINALITY AS x(t, ord)
   WHERE length(regexp_replace(x.t, '[^0-9]', '', 'g')) >= 5
  UNION ALL
  -- Germax's own OE list for the item: only confirms a number found elsewhere, never adds one (the list also holds
  -- notes such as "Use for LR034220 Front Left")
  SELECT g.t, 'confirm', NULL, 'germax', 6, NULL
    FROM public.neon_germax_products gp, regexp_split_to_table(coalesce(gp.oem_part_number, ''), '\s+') AS g(t)
   WHERE gp.item_code = (SELECT item_code FROM o) AND length(regexp_replace(g.t, '[^0-9]', '', 'g')) >= 5
),
-- The OE support counts (sap-odoo-middleware migrations/2026-12-16__oe_support, owner 11-18 Dec 2026): for each car-maker
-- number, how many supplier articles list it, among the articles found for up to 3 of the item's SAP numbers.
sup_item AS (SELECT articles FROM catalogue.oe_support_item WHERE oitm_id = p_oitm_id),
sup_count AS (SELECT number AS n, articles FROM catalogue.oe_support WHERE oitm_id = p_oitm_id),
-- VAG numbers carry their part group in the middle (7L0 698 151 H: 698 = brake pads; 615 = brake discs). A VAG item's
-- groups are those of its own VAG numbers (SAP's ItemName, the main number, the catalogue's cross references).
vag_groups AS (
  SELECT DISTINCT substr(catalogue.norm_no(raw), 4, 3) AS g FROM raw_nums
   WHERE kind = 'oem' AND source <> 'extracted' AND catalogue.norm_no(raw) ~ '^[0-9A-Z]{3}[0-9]{6}[A-Z]{0,3}$'
     AND catalogue.item_group_of((SELECT own_code FROM own2)) = 'VAG'
),
-- Numbers many suppliers list are added: listed by at least 10% of the item's articles (and at least 2), notes such as
-- "Part of 11127823181", "(10x)" or "... kit" left out, and on a VAG item a VAG number only of the item's own part
-- groups (pad-and-disc kits list disc numbers on pad articles).
raw_sup AS (
  SELECT s.display AS raw, 'oem' AS kind, s.makers[1] AS maker, 'suppliers' AS source, 7 AS prio, NULL::bigint AS pos
    FROM catalogue.oe_support s, sup_item i
   WHERE s.oitm_id = p_oitm_id AND s.articles >= greatest(2, ceil(i.articles * 0.10))
     AND s.display !~ '[()]' AND s.display !~* '\m(part|of|for|use|kit|set|cpl)\M'
     AND NOT (s.number ~ '^[0-9A-Z]{3}[0-9]{6}[A-Z]{0,3}$' AND EXISTS (SELECT 1 FROM vag_groups)
              AND substr(s.number, 4, 3) NOT IN (SELECT g FROM vag_groups))
),
nums AS (
  SELECT n.*, catalogue.norm_no(n.raw) AS n,
         CASE WHEN catalogue.norm_no(n.raw) = (SELECT own_code FROM own2) THEN 'own'
              -- the item's own supplier article number found by our own reading of names (SAP's item name, the
              -- extracted numbers) is not an OE number: VIKA 66980007901 was listed as a BMW number on 1,904 VIKA
              -- items. A catalogue cross reference listing it under a car maker is kept: brands such as AUTOSTAR use
              -- the maker's number as their article number (BM10421: BMW 26111229360). Brand OE keeps it too.
              WHEN catalogue.norm_no(n.raw) IN ((SELECT sap_art FROM own2), (SELECT cat_art FROM own2))
                   AND n.source IN ('extracted', 'sap_item_name')
                   AND coalesce(p_sap->>'brand', (SELECT original_brand_normalized FROM o), '') <> 'OE' THEN 'article'
              WHEN oc.c IS NOT NULL AND catalogue.norm_no(n.raw) ~ '^LR[0-9]{6}$' THEN 'ours_lr'
              WHEN oc.c IS NOT NULL THEN 'ours' END AS role
    FROM (SELECT * FROM raw_nums UNION ALL SELECT * FROM raw_sup) n LEFT JOIN our_codes oc ON oc.c = catalogue.norm_no(n.raw)
   WHERE catalogue.norm_no(n.raw) IS NOT NULL
),
-- Land Rover: our item codes (LR1xxxxx) share the format of Land Rover OE numbers, and some are real OE numbers
-- (LR100072 is our brake pads and Land Rover's control arm bush). Such a number stays an OE number, labelled.
shown AS (
  SELECT * FROM nums
   WHERE (role IS NULL OR role = 'ours_lr')
     -- OE numbers of a make we do not deal in (Nissan, Citroën…) are dropped; a number with no maker is kept
     AND NOT (kind = 'oem' AND coalesce(btrim(maker), '') <> '' AND NOT catalogue.maker_is_ours(maker))
),
oe_all AS (
  SELECT DISTINCT ON (n) n, btrim(regexp_replace(raw, '\+$', '')) AS number, replace(maker, '_', ' ') AS maker, source, prio, role
    FROM shown WHERE kind = 'oem' ORDER BY n, prio, (maker IS NULL)
),
-- A number already listed in another form is not listed again: with 'part', 'kit', 'cpl' or 'set' added, BMW's
-- 7-digit short form of an 11-digit number listed (0141444 of 37140141444), or Mercedes' A-prefixed form.
oe_dedup AS (
  SELECT a.*, catalogue.oe_format_rank(a.maker, a.number) AS fmt,
         upper(regexp_replace(coalesce(a.maker, ''), '[^A-Za-z0-9]', '', 'g')) AS maker_key FROM oe_all a
   WHERE NOT EXISTS (SELECT 1 FROM oe_all b WHERE b.n <> a.n AND b.n = regexp_replace(a.n, '(PART|KIT|CPL[0-9]?|SET[0-9]?)$', ''))
     -- BMW's short form: the last 7 characters of an 11-character number listed, digits only (0141444 of 37140141444)
     -- or with the letter of BMW's newer numbers (5A05704 of 11515A05704)
     AND NOT (a.n ~ '^[0-9A-Z]{7}$' AND EXISTS (SELECT 1 FROM oe_all b WHERE b.n ~ '^[0-9]{5}[0-9A-Z]{6}$' AND right(b.n, 7) = a.n))
     -- Mercedes-Benz writes its numbers with or without the leading A (A4634205500 = 4634205500)
     AND NOT (a.n ~ '^A[0-9]{10}' AND EXISTS (SELECT 1 FROM oe_all b WHERE b.n = substr(a.n, 2)))
),
-- How many of our sources list each number (SAP's ItemName, the catalogue's main number, each cross-reference source,
-- the extracted numbers, Germax's list), and its place in SAP's ItemName.
-- (An article number SAP lists counts too: it is shown only when a catalogue cross reference lists it under a car
-- maker, as AUTOSTAR's BMW 37146784696 on BM10855.)
oe_src AS (
  SELECT n, count(DISTINCT source) FILTER (WHERE source <> 'suppliers') AS sources,
         min(pos) FILTER (WHERE source = 'sap_item_name') AS sap_pos
    FROM nums WHERE kind IN ('oem', 'confirm') AND (role IS NULL OR role IN ('ours_lr', 'article')) GROUP BY n
),
-- Which 25 are shown (owner, 10-18 Dec 2026): SAP's ItemName numbers first, in SAP's order (the numbers the business
-- recorded); then, every maker in turn, the numbers most supplier articles list (listed_by, from catalogue.oe_support),
-- then the numbers more of our sources confirm. Within that, every maker gets its turn. The main OE number first; then, among numbers in
-- their maker's format, up to 12 of the makes of the item's own group (BMW and MINI for a BM item; a number with no
-- maker counts as the item's own); then every other maker in turn, its first number, then its second, and so on (makers
-- with more numbers first); then the rest of the item's own. So a BMW lambda sensor with 795 numbers of 73 makers shows
-- 12 BMW numbers and 12 other makers, not 25 Audi.
oe_turns AS (
  SELECT d.*,
         (d.maker_key = '' OR EXISTS (SELECT 1 FROM catalogue.item_group g, unnest(g.oe_makers) mk
                                        WHERE g.prefix = catalogue.item_group_of((SELECT own_code FROM own2)) AND d.maker_key LIKE mk || '%')) AS own_make,
         row_number() OVER (PARTITION BY d.maker_key ORDER BY coalesce(sc.articles, 0) DESC, d.fmt, d.prio, d.number) AS turn,
         count(*) OVER (PARTITION BY d.maker_key) AS maker_count,
         coalesce(src.sources, 0) AS sources, src.sap_pos, coalesce(sc.articles, 0) AS listed_by
    FROM oe_dedup d LEFT JOIN oe_src src ON src.n = d.n LEFT JOIN sup_count sc ON sc.n = d.n
),
oe AS (
  -- the item's own makes get 12 places in all, SAP's numbers and the main number included
  SELECT t.*, CASE WHEN t.prio = 1 OR t.sap_pos IS NOT NULL THEN 0
                   WHEN t.own_make AND row_number() OVER (PARTITION BY t.own_make
                                                          ORDER BY (t.prio <> 1 AND t.sap_pos IS NULL), t.listed_by DESC, t.sources DESC, t.fmt, t.turn,
                                                                   t.maker_count DESC, t.maker, t.number) <= 12 THEN 1
                   WHEN NOT t.own_make THEN 2 ELSE 3 END AS tier
    FROM oe_turns t
),
kit AS (SELECT DISTINCT ON (n) n, raw AS number, maker FROM shown WHERE kind = 'kit' ORDER BY n),
lr_label AS (
  SELECT DISTINCT catalogue.norm_no(h."ItemCode") AS n, h."ItemCode" AS item_code, h."U_Item_Name" AS description
    FROM public."NeonAutoHubProducts" h WHERE catalogue.norm_no(h."ItemCode") IN (SELECT n FROM shown WHERE role = 'ours_lr')
),
details_from AS (
  SELECT CASE
           WHEN o.id IS NULL THEN NULL
           WHEN (SELECT cat_art FROM own2) IS NULL THEN 'unknown'
           WHEN (SELECT cat_art FROM own2) = (SELECT sap_art FROM own2) THEN 'own'
           WHEN (SELECT sap_art FROM own2) IS NULL AND catalogue.brand_of(o.supplier_name) = p_sap->>'brand' THEN 'own'
           ELSE 'borrowed' END AS kind,
         -- The donor's brand: TecDoc's record of the article when we hold it; otherwise the catalogue's supplier, unless that
         -- only repeats our own brand on a different article (then the donor's brand is not recorded, and stays empty).
         coalesce((SELECT ta.supplier_name FROM public.tecdoc_article ta WHERE ta.tecdoc_article_id = o.tecdoc_article_id
                    AND coalesce(ta.supplier_name, '') <> '' LIMIT 1),
                  CASE WHEN catalogue.brand_of(o.supplier_name) = p_sap->>'brand'
                        AND (SELECT cat_art FROM own2) IS DISTINCT FROM (SELECT sap_art FROM own2) THEN NULL
                       ELSE o.supplier_name END) AS brand,
         CASE WHEN (SELECT cat_art FROM own2) IS NULL THEN NULL ELSE o.article_number END AS article_number,
         o.tecdoc_article_id, o.source AS method,
         (SELECT x.number FROM (
            SELECT (SELECT sap_art FROM own2) AS n, p_sap->>'article' AS number, 0 AS ord
            UNION ALL SELECT n, raw, 1 FROM nums WHERE source = 'sap_item_name') x
           WHERE x.n IS NOT NULL
             AND EXISTS (SELECT 1 FROM public.oitm_cross_reference r WHERE r.oitm_id = p_oitm_id AND r.oem_number_normalized = x.n)
           ORDER BY x.ord LIMIT 1) AS matched_by
    FROM o
),
pv AS (
  SELECT * FROM public.oitm_physical_verification WHERE oitm_id = p_oitm_id
   ORDER BY coalesce(checked_at, snapshot_taken_at) DESC NULLS LAST, id DESC LIMIT 1
),
gm AS (  -- Germax's product for a GERMAX item, by SAP article number
  SELECT g.image_url FROM public.neon_germax_products g
   WHERE p_sap->>'brand' = 'GERMAX' AND (SELECT sap_art FROM own2) IS NOT NULL
     AND catalogue.norm_no(g.germax_article_number) = (SELECT sap_art FROM own2) AND coalesce(g.image_url, '') <> ''
   ORDER BY (g.item_code = p_sap->>'itemCode') DESC, g.item_code LIMIT 1
),
pic_raw AS (
  SELECT physical_photo_url AS url, 'physical_check' AS source, 1 AS prio, 0 AS ord FROM pv WHERE physical_photo_url ~* '^https?://'
  UNION ALL
  SELECT o.image_url, coalesce((SELECT i.source FROM public.oitm_image i WHERE i.oitm_id = o.id AND i.url = o.image_url LIMIT 1),
                               catalogue.picture_source(o.image_url)), 2, 0 FROM o
  UNION ALL
  SELECT i.url, coalesce(i.source, catalogue.picture_source(i.url)), 3, coalesce(i.sort_order, 0) FROM public.oitm_image i WHERE i.oitm_id = p_oitm_id
  UNION ALL
  SELECT image_url, 'germax', 4, 0 FROM gm
  UNION ALL
  SELECT a.image_url, 'tecdoc', 5, 0 FROM o JOIN LATERAL (
    SELECT image_url FROM public.tecdoc_article ta WHERE ta.tecdoc_article_id = o.tecdoc_article_id AND coalesce(ta.image_url, '') <> '' LIMIT 1) a ON true
),
pics AS (
  SELECT DISTINCT ON (url) url, source, prio, ord FROM pic_raw
   WHERE url ~* '^https?://' AND url !~* '\.pdf($|\?)' ORDER BY url, prio, ord
),
pics_shaped AS (
  SELECT url, source, prio, ord,
         jsonb_build_object('url', url, 'source', source,
           'note', CASE WHEN source = 'germax_equivalent' THEN 'Picture of an equivalent Germax part'
                        WHEN source IN ('tecdoc', 'tecdoc_media') AND (SELECT kind FROM details_from) = 'borrowed'
                          THEN 'Picture of the article the details are borrowed from'
                        WHEN source = 'physical_check' THEN 'Photo taken at the physical check' END) AS j
    FROM pics
),
spec_rows AS (
  SELECT s.attr_key AS key, s.attr_value AS value, s.attr_unit AS unit, s.criteria_type AS kind, 'catalogue' AS source, 1 AS prio, coalesce(s.sort_order, 999) AS ord
    FROM public.oitm_specification s WHERE s.oitm_id = p_oitm_id
  UNION ALL
  SELECT c.criteria_name, c.criteria_value, NULL, c.criteria_type, coalesce(c.source, 'criteria'), 2, 999
    FROM public.oitm_article_criteria c WHERE c.oitm_id = p_oitm_id
),
spec_brand AS (  -- the brand's own catalogue page (Tantivy), only when the catalogue has no specification
  SELECT split_part(e, ':', 1) AS key, substr(e, length(split_part(e, ':', 1)) + 2) AS value, NULL::text AS unit, NULL::text AS kind,
         'brand_catalogue' AS source, 3 AS prio, n::int AS ord
    FROM public.neon_tantivy_scraped t
    CROSS JOIN LATERAL jsonb_array_elements_text(CASE WHEN t.specifications ~ '^\s*\[' THEN t.specifications::jsonb ELSE '[]'::jsonb END) WITH ORDINALITY AS x(e, n)
   WHERE t.item_code = p_sap->>'itemCode' AND position(':' IN e) > 1 AND NOT EXISTS (SELECT 1 FROM spec_rows)
),
spec_all AS (  -- "Inner Diameter [mm]" is "Inner Diameter" in mm
  SELECT btrim(regexp_replace(key, '\s*\[([^]]*)\]\s*$', '')) AS key, value,
         coalesce(nullif(btrim(unit), ''), substring(key FROM '\[([^]]*)\]\s*$')) AS unit, kind, source, prio, ord
    FROM (SELECT * FROM spec_rows UNION ALL SELECT * FROM spec_brand) s
),
spec_parts AS (  -- every single value given for a name, to spot a combined row that only repeats them
  SELECT DISTINCT lower(key) AS k, lower(btrim(part)) AS part
    FROM spec_all, regexp_split_to_table(coalesce(value, ''), '\s*;\s*') AS part
   WHERE coalesce(value, '') !~ ';' AND btrim(part) <> ''
),
spec_all2 AS (  -- "Front; Front Axle Left; Lower" adds nothing when each part is already a value of the same name
  SELECT a.* FROM spec_all a
   WHERE NOT (coalesce(a.value, '') ~ ';' AND NOT EXISTS (
     SELECT 1 FROM regexp_split_to_table(a.value, '\s*;\s*') AS part
      WHERE btrim(part) <> '' AND NOT EXISTS (SELECT 1 FROM spec_parts p WHERE p.k = lower(a.key) AND p.part = lower(btrim(part)))))
),
specs AS (  -- the same name with the same value once (the first source wins); different values are all kept.
            -- A name without a value is a yes/no fact ("reinforced version") and is kept, with value null.
  SELECT DISTINCT ON (lower(key), lower(regexp_replace(btrim(coalesce(value, '')), '\s+', ' ', 'g')))
         key, nullif(btrim(value), '') AS value, unit, kind, source, prio, ord
    FROM spec_all2
   WHERE coalesce(key, '') <> ''
   ORDER BY lower(key), lower(regexp_replace(btrim(coalesce(value, '')), '\s+', ' ', 'g')), prio, ord
),
veh AS (
  SELECT mk.name AS make, m.name AS model, v.name AS name, v.engine_code, v.fuel_type, v.power_kw, v.power_hp, v.year_from, v.year_to,
         bool_and(coalesce(cv.fitment_source, '') LIKE 'borrowed%') AS borrowed,
         bool_or(cv.fitment_source = 'borrowed_not_in_brand') AS not_in_brand
    FROM public.oitm_compatible_vehicle cv
    JOIN public.tecdoc_vehicle v ON v.tecdoc_id = cv.vehicle_id
    LEFT JOIN public.tecdoc_vehicle_model m ON m.id = v.model_id
    LEFT JOIN public.tecdoc_manufacturer mk ON mk.id = v.manufacturer_id
   WHERE cv.oitm_id = p_oitm_id
   GROUP BY 1, 2, 3, 4, 5, 6, 7, 8, 9
),
fit_text AS (
  SELECT 'germax' AS source, g.fit_for_auto AS text FROM public.neon_germax_products g
   WHERE g.item_code = p_sap->>'itemCode' AND coalesce(btrim(g.fit_for_auto), '') <> '' AND NOT EXISTS (SELECT 1 FROM veh)
  UNION ALL
  SELECT 'brand_catalogue', (SELECT string_agg(x, ' ') FROM jsonb_array_elements_text(a) AS x)
    FROM public.neon_tantivy_scraped t
    CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN t.applications ~ '^\s*\[' THEN t.applications::jsonb ELSE '[]'::jsonb END) AS a
   WHERE t.item_code = p_sap->>'itemCode' AND jsonb_typeof(a) = 'array' AND jsonb_array_length(a) >= 4 AND NOT EXISTS (SELECT 1 FROM veh)
),
cd AS (SELECT * FROM demand.component_dim WHERE oitm_id = p_oitm_id LIMIT 1),
cats AS (
  SELECT name, min(ord) AS ord FROM (
    SELECT unnest(ARRAY[category_name_v1, category_name_v2, category_name_v3]) AS name, id * 10 AS ord FROM public.oitm_category WHERE oitm_id = p_oitm_id
  ) c WHERE coalesce(btrim(name), '') <> '' GROUP BY name
),
fc AS (
  SELECT f.*, upper(f.code_type) AS t FROM public.oitm_factory_codes f
   WHERE f.oitm_id = p_oitm_id AND upper(coalesce(f.code_type, '')) NOT IN ('', 'NOTE') AND coalesce(btrim(f.code), '') <> ''
),
rel AS (
  SELECT r.item_code, coalesce(h."U_Item_Name", r.name) AS description, r.original_brand_normalized AS brand, rp.shared_oem
    FROM public.oitm_related_parts rp
    JOIN public.oitm r ON r.id = rp.related_oitm_id AND r.item_code IS NOT NULL
    LEFT JOIN public."NeonAutoHubProducts" h ON h."ItemCode" = r.item_code
   WHERE rp.oitm_id = p_oitm_id
)
SELECT jsonb_build_object(
  'catalogue', (SELECT jsonb_build_object('oitmId', o.id, 'productName', o.name, 'supplier', o.supplier_name,
                  'articleNumber', (SELECT article_number FROM details_from), 'tecdocArticleId', o.tecdoc_article_id,
                  'ean', nullif(btrim(o.ean_barcode), ''), 'weightKg', o.weight_kg, 'partGroup', o.part_group, 'partComponent', o.part_component,
                  'isKit', o.is_kit, 'kitComponentCount', o.kit_component_count, 'lastEnriched', o.last_enriched_date, 'updated', o.write_date) FROM o),
  'articleIsOeNumber', (SELECT sap_art FROM own2) IS NOT NULL AND EXISTS (SELECT 1 FROM oe WHERE oe.n = (SELECT sap_art FROM own2)),
  'detailsFrom', (SELECT jsonb_build_object('kind', kind, 'brand', brand, 'articleNumber', article_number, 'tecdocArticleId', tecdoc_article_id,
                    'method', method, 'matchedByNumber', matched_by) FROM details_from),
  'status', (SELECT jsonb_build_object('lookupStatus', o.lookup_status, 'usable', catalogue.status_usable(o.lookup_status),
               'note', catalogue.status_note(o.lookup_status), 'enrichmentConfidence', o.enrichment_confidence,
               'physicalCheck', (SELECT jsonb_build_object('checkedAt', checked_at, 'checkedBy', checked_by, 'verdict', verdict_overall,
                                   'state', verification_state, 'batch', batch_name) FROM pv)) FROM o),
  'pictures', jsonb_build_object(
      -- the same main picture every app shows (catalogue.item_picture), else the first of the gallery
      'main', coalesce((SELECT j FROM pics_shaped WHERE url = catalogue.item_picture(p_oitm_id) LIMIT 1),
                       (SELECT j FROM pics_shaped ORDER BY prio, ord LIMIT 1)),
      'gallery', coalesce((SELECT jsonb_agg(j ORDER BY prio, ord) FROM pics_shaped), '[]'::jsonb)),
  -- The cross-reference OE numbers, at most 25 (owner, 10 Dec 2026), chosen as the `oe` step above says (the main
  -- number, then every maker in turn, the item's own makes first); `oeNumbersTotal` says how many there are in all.
  'oeNumbers', coalesce((SELECT jsonb_agg(x.j ORDER BY x.rn) FROM (
                   SELECT row_number() OVER (ORDER BY (sap_pos IS NULL), sap_pos, (prio <> 1), tier = 3, fmt, tier, turn, maker_count DESC, listed_by DESC, sources DESC, maker, number) AS rn,
                          jsonb_build_object('number', number, 'maker', maker, 'source', source,
                                             'confirmedBy', sources, 'inSap', sap_pos IS NOT NULL, 'listedBy', NULLIF(listed_by, 0),
                   'alsoOurItemCode', CASE WHEN role = 'ours_lr' THEN (SELECT jsonb_build_object('itemCode', l.item_code, 'description', l.description) FROM lr_label l WHERE l.n = oe.n LIMIT 1) END) AS j
                     FROM oe ORDER BY (sap_pos IS NULL), sap_pos, (prio <> 1), tier = 3, fmt, tier, turn, maker_count DESC, listed_by DESC, sources DESC, maker, number LIMIT 25) x), '[]'::jsonb),
  'oeNumbersTotal', (SELECT count(*) FROM oe),
  'kitContents', coalesce((SELECT jsonb_agg(jsonb_build_object('number', number, 'maker', maker) ORDER BY number) FROM kit), '[]'::jsonb),
  'specifications', coalesce((SELECT jsonb_agg(jsonb_build_object('key', btrim(key), 'value', value, 'unit', nullif(btrim(unit), ''),
                   'kind', CASE WHEN lower(kind) IN ('fitment', 'reference', 'note') THEN lower(kind) ELSE 'spec' END, 'source', source)
                   ORDER BY prio, ord, key) FROM specs), '[]'::jsonb),
  'vehicles', coalesce((SELECT jsonb_agg(x.j) FROM (SELECT jsonb_build_object('make', make, 'model', model, 'name', name, 'engineCode', engine_code,
                   'fuel', fuel_type, 'kw', power_kw, 'hp', power_hp, 'from', year_from, 'to', year_to, 'borrowed', borrowed,
                   'notListedByBrand', not_in_brand) AS j
                   FROM veh ORDER BY borrowed, make, model, name LIMIT 300) x), '[]'::jsonb),
  'vehiclesTotal', (SELECT count(*) FROM veh),
  'vehiclesBorrowed', (SELECT count(*) FROM veh WHERE borrowed),
  'fitText', coalesce((SELECT jsonb_agg(jsonb_build_object('source', source, 'text', text)) FROM fit_text), '[]'::jsonb),
  'position', (SELECT jsonb_strip_nulls(jsonb_build_object('axle', axle, 'verticalPosition', vpos, 'side', side, 'form', form))
                 FROM cd WHERE coalesce(axle, vpos, side, form) IS NOT NULL),
  'categories', coalesce((SELECT jsonb_agg(name ORDER BY ord, name) FROM cats), '[]'::jsonb),
  'component', (SELECT canonical_name FROM cd),
  'factoryCodes', coalesce((SELECT jsonb_agg(jsonb_build_object(
                     'type', f.t, 'group', f.manufacturer_group, 'code', f.code, 'criteria', f.raw_criteria_name,
                     'sense', CASE WHEN f.raw_criteria_name ~* '^not\M' THEN 'not for' ELSE 'for' END,
                     'source', f.source, 'forOe', f.source_oe_number, 'models', f.model_context,
                     'meanings', (SELECT jsonb_agg(DISTINCT jsonb_build_object('code', p.code, 'meaning', coalesce(nullif(p.description_curated, ''), p.description_derived)))
                                    FROM (SELECT t AS c FROM regexp_split_to_table(upper(f.code), '[\s;,/|]+') AS t WHERE f.t IN ('PR', 'ENGINE')
                                          UNION SELECT (regexp_matches(upper(f.code), '[A-Z0-9]{2,5}', 'g'))[1] WHERE f.t = 'SA') k
                                    JOIN public.pr_codes p ON upper(p.code) = k.c
                                     AND p.code_type = CASE f.t WHEN 'PR' THEN 'pr' WHEN 'ENGINE' THEN 'engine' WHEN 'SA' THEN 'sa' END
                                   WHERE coalesce(nullif(p.description_curated, ''), p.description_derived) IS NOT NULL))
                     ORDER BY f.manufacturer_group NULLS FIRST, f.t, f.id) FROM fc f), '[]'::jsonb),
  'relatedParts', coalesce((SELECT jsonb_agg(x.j) FROM (SELECT jsonb_build_object('itemCode', item_code, 'description', description, 'brand', brand, 'sharedOe', shared_oem) AS j
                     FROM rel ORDER BY item_code LIMIT 50) x), '[]'::jsonb),
  'relatedPartsTotal', (SELECT count(*) FROM rel)
)
$$;

-- Suppliers' article numbers are not shown (owner, 10 Dec 2026): the on-demand function that served them is removed.
DROP FUNCTION IF EXISTS catalogue.item_equivalents(text, text, text, integer, integer);
DROP FUNCTION IF EXISTS catalogue.item_equivalents(text, text, text, integer, integer, boolean);
DROP FUNCTION IF EXISTS catalogue.our_brands();

-- The one reader.
CREATE OR REPLACE FUNCTION catalogue.item_detail(p_key text, p_audience text DEFAULT 'public') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
  v_key   text := btrim(coalesce(p_key, ''));
  v_staff boolean := lower(coalesce(p_audience, 'public')) = 'staff';
  v_oitm  public.oitm%ROWTYPE;
  v_code  text;
  v_sap   jsonb;
  v_live_error text;
  v_stock jsonb;
  v_price jsonb;
  v_brand text;
  v_facts jsonb;
  v_show  boolean;
BEGIN
  IF v_key = '' THEN RETURN jsonb_build_object('found', false, 'key', p_key, 'reason', 'empty key'); END IF;

  -- Resolve the key to our catalogue row and item code. Item codes are matched as item codes only,
  -- never as part numbers (Land Rover item codes LR1xxxxx look like Land Rover OE numbers).
  IF v_key ~* '^oitm:[0-9]+$' THEN
    SELECT * INTO v_oitm FROM public.oitm WHERE id = substr(v_key, 6)::int;
  ELSIF v_key ~* '^tecdoc:[0-9]+$' THEN
    SELECT * INTO v_oitm FROM public.oitm WHERE tecdoc_article_id = substr(v_key, 8)::int
     ORDER BY (item_code IS NULL), catalogue.status_usable(lookup_status) DESC, id DESC LIMIT 1;
    IF v_oitm.id IS NULL THEN
      RETURN jsonb_build_object('found', false, 'key', p_key, 'reason', 'not_our_article',
        'note', 'No item of ours carries this TecDoc article.');
    END IF;
  ELSE
    v_code := upper(v_key);
    SELECT * INTO v_oitm FROM public.oitm WHERE upper(item_code) = v_code ORDER BY id DESC LIMIT 1;
  END IF;
  v_code := upper(coalesce(v_oitm.item_code, v_code));

  -- SAP identity: live from the MolasAutoHub mirror, else Parts_Catalog's copy (dated).
  IF v_code IS NOT NULL THEN
    BEGIN
      SELECT jsonb_build_object('itemCode', p."ItemCode", 'nameSap', p."ItemName", 'description', p."U_Item_Name",
               'article', p."U_Article_No", 'brandOriginal', p."U_MdlTEST", 'live', true, 'asOf', p."LastUpdated")
        INTO v_sap FROM autohub_live."Products" p WHERE p."ItemCode" = v_code LIMIT 1;
    EXCEPTION WHEN OTHERS THEN
      v_live_error := SQLERRM;
    END;
    IF v_live_error IS NOT NULL THEN
      SELECT jsonb_build_object('itemCode', h."ItemCode", 'nameSap', h."ItemName", 'description', h."U_Item_Name",
               'article', h."U_Article_No", 'brandOriginal', h."U_MdlTEST", 'live', false, 'asOf', h."SyncedAt")
        INTO v_sap FROM public."NeonAutoHubProducts" h WHERE h."ItemCode" = v_code LIMIT 1;
    END IF;
  END IF;

  IF v_oitm.id IS NULL AND v_sap IS NULL THEN
    RETURN jsonb_build_object('found', false, 'key', p_key, 'reason', 'unknown_item');
  END IF;

  v_brand := coalesce(catalogue.brand_of(v_sap->>'brandOriginal'), catalogue.brand_of(v_oitm.original_supplier_name),
                      nullif(v_oitm.original_brand_normalized, ''), catalogue.brand_of(v_oitm.supplier_name), 'UNBRANDED');
  v_sap := coalesce(v_sap, jsonb_build_object('itemCode', v_oitm.item_code)) || jsonb_build_object('brand', v_brand);

  IF v_oitm.id IS NOT NULL THEN v_facts := catalogue.item_facts(v_oitm.id, v_sap); END IF;

  -- Stock and prices: live, else the copies (dated, "live": false). Never cost (list 1).
  IF v_code IS NOT NULL AND v_live_error IS NULL THEN
    BEGIN
      SELECT jsonb_build_object('live', true, 'onHand', coalesce(sum(w."OnHand"), 0), 'committed', coalesce(sum(w."IsCommitted"), 0),
               'available', coalesce(sum(w."AvailableToSell"), 0), 'onOrder', coalesce(sum(w."OnOrder"), 0), 'asOf', max(w."LastUpdated"),
               'warehouses', CASE WHEN v_staff THEN coalesce(jsonb_agg(jsonb_build_object('code', w."WhsCode", 'name', w."WarehouseName",
                                'onHand', w."OnHand", 'committed', w."IsCommitted", 'available', w."AvailableToSell", 'onOrder', w."OnOrder")
                                ORDER BY w."WhsCode") FILTER (WHERE w."WhsCode" IS NOT NULL), '[]'::jsonb) END)
        INTO v_stock FROM autohub_live."WarehouseInventory" w WHERE w."ItemCode" = v_code;
      SELECT jsonb_strip_nulls(jsonb_build_object('live', true,
               'retail', max(l."Price") FILTER (WHERE l."PriceListNum" = 3 AND coalesce(l."Currency", '') <> ''),
               'sisterCompany', CASE WHEN v_staff THEN max(l."Price") FILTER (WHERE l."PriceListNum" = 5 AND coalesce(l."Currency", '') <> '') END,
               'currency', max(l."Currency") FILTER (WHERE l."PriceListNum" = 3 AND coalesce(l."Currency", '') <> ''),
               'asOf', max(l."LastUpdatedUtc")))
        INTO v_price FROM autohub_live."ItemPriceLists" l WHERE l."ItemCode" = v_code AND l."PriceListNum" IN (3, 5);
    EXCEPTION WHEN OTHERS THEN
      v_live_error := SQLERRM; v_stock := NULL; v_price := NULL;
    END;
  END IF;
  IF v_stock IS NULL THEN
    SELECT jsonb_build_object('live', false, 'onHand', coalesce(h."OnHandSap", v_oitm.stock_on_hand), 'available', h."AvailableCache",
             'asOf', h."SyncedAt", 'note', 'Parts_Catalog copy, not live')
      INTO v_stock FROM (SELECT 1) one LEFT JOIN public."NeonAutoHubProducts" h ON h."ItemCode" = v_code;
  END IF;
  IF v_price IS NULL THEN
    -- No live price: none at all. oitm.sell_price_tzs is not a selling price (audit 2026-09-27: it holds cost, PL01,
    -- on invoice-created items and PL02 on others), so it is never returned.
    v_price := jsonb_build_object('live', false, 'note', 'No live price: SAP could not be read.');
  END IF;

  v_show := catalogue.status_usable(v_oitm.lookup_status) OR coalesce((v_stock->>'onHand')::numeric, 0) > 0;

  RETURN jsonb_build_object(
    'found', true, 'key', p_key, 'audience', CASE WHEN v_staff THEN 'staff' ELSE 'public' END, 'readAt', now(),
    'item', jsonb_build_object(
      'itemCode', coalesce(v_sap->>'itemCode', v_oitm.item_code),
      'description', v_sap->>'description',
      'sapName', v_sap->>'nameSap',
      'brand', v_brand,
      'brandOriginal', coalesce(v_sap->>'brandOriginal', v_oitm.original_supplier_name),
      'articleNumber', CASE WHEN catalogue.norm_no(v_sap->>'article') = catalogue.norm_no(v_code) THEN NULL ELSE nullif(btrim(v_sap->>'article'), '') END,
      'articleIsOeNumber', coalesce((v_facts->>'articleIsOeNumber')::boolean, false),
      'inSap', v_sap ? 'nameSap',
      'inCatalogue', v_oitm.id IS NOT NULL,
      'sapLive', coalesce((v_sap->>'live')::boolean, false),
      'sapAsOf', v_sap->'asOf'),
    'show', v_show,
    'stock', v_stock,
    'price', v_price,
    'liveError', v_live_error
  ) || coalesce(v_facts - 'articleIsOeNumber', jsonb_build_object('status', jsonb_build_object('lookupStatus', NULL, 'usable', false,
         'note', 'Not in the parts catalogue yet: SAP details only.')));
END
$$;

-- Lists (shop listings, search results): stock and price for many items in one call. Same rules as item_detail.
CREATE OR REPLACE FUNCTION catalogue.item_stock_prices(p_codes text[], p_audience text DEFAULT 'public')
RETURNS TABLE (item_code text, on_hand numeric, available numeric, retail numeric, sister_company numeric, currency text, as_of timestamptz, live boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
  v_codes text[] := ARRAY(SELECT DISTINCT upper(btrim(c)) FROM unnest(p_codes) c WHERE coalesce(btrim(c), '') <> '');
  v_staff boolean := lower(coalesce(p_audience, 'public')) = 'staff';
BEGIN
  BEGIN
    RETURN QUERY
      SELECT c, s.on_hand, s.available, pr.retail, CASE WHEN v_staff THEN pr.sister END, pr.currency, greatest(s.as_of, pr.as_of)::timestamptz, true
        FROM unnest(v_codes) c
        LEFT JOIN (SELECT w."ItemCode" AS ic, sum(w."OnHand")::numeric AS on_hand, sum(w."AvailableToSell")::numeric AS available, max(w."LastUpdated")::timestamptz AS as_of
                     FROM autohub_live."WarehouseInventory" w WHERE w."ItemCode" = ANY (v_codes) GROUP BY 1) s ON s.ic = c
        LEFT JOIN (SELECT l."ItemCode" AS ic,
                          max(l."Price") FILTER (WHERE l."PriceListNum" = 3 AND coalesce(l."Currency", '') <> '')::numeric AS retail,
                          max(l."Price") FILTER (WHERE l."PriceListNum" = 5 AND coalesce(l."Currency", '') <> '')::numeric AS sister,
                          max(l."Currency") FILTER (WHERE l."PriceListNum" = 3 AND coalesce(l."Currency", '') <> '')::text AS currency,
                          max(l."LastUpdatedUtc")::timestamptz AS as_of
                     FROM autohub_live."ItemPriceLists" l WHERE l."ItemCode" = ANY (v_codes) AND l."PriceListNum" IN (3, 5) GROUP BY 1) pr ON pr.ic = c;
    RETURN;
  EXCEPTION WHEN OTHERS THEN
    NULL;  -- the link is missing or failing: answer from the copies below, marked live = false
  END;
  -- Stock from the copies (dated, live = false); no price: oitm.sell_price_tzs holds cost on some items.
  RETURN QUERY
    SELECT c, coalesce(h."OnHandSap", o.stock_on_hand)::numeric, h."AvailableCache"::numeric, NULL::numeric, NULL::numeric,
           NULL::text, h."SyncedAt"::timestamptz, false
      FROM unnest(v_codes) c
      LEFT JOIN public."NeonAutoHubProducts" h ON h."ItemCode" = c
      LEFT JOIN LATERAL (SELECT stock_on_hand FROM public.oitm WHERE upper(oitm.item_code) = c ORDER BY id DESC LIMIT 1) o ON true;
END
$$;

-- Live stock and retail price for every item with stock, for lists that filter or sort on them (the Odoo shop's
-- "in stock, ready to sell" rule). Read through the link (03); the view runs with its owner's rights, so apps
-- need no rights on autohub_live. Created only once the link exists: run 03 before this file.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'autohub_live' AND table_name = 'WarehouseInventory') THEN
    EXECUTE $v$
      CREATE OR REPLACE VIEW catalogue.shop_stock AS
      SELECT s.item_code, s.on_hand, s.available, p.retail, greatest(s.as_of, p.as_of) AS as_of
        FROM (SELECT upper(btrim(w."ItemCode")) AS item_code, sum(w."OnHand")::numeric AS on_hand,
                     sum(w."AvailableToSell")::numeric AS available, max(w."LastUpdated")::timestamptz AS as_of
                FROM autohub_live."WarehouseInventory" w GROUP BY 1 HAVING sum(w."OnHand") > 0) s
        LEFT JOIN (SELECT upper(btrim(l."ItemCode")) AS item_code, max(l."Price")::numeric AS retail, max(l."LastUpdatedUtc")::timestamptz AS as_of
                     FROM autohub_live."ItemPriceLists" l
                    WHERE l."PriceListNum" = 3 AND coalesce(l."Currency", '') <> '' GROUP BY 1) p ON p.item_code = s.item_code
    $v$;
    EXECUTE 'GRANT SELECT ON catalogue.shop_stock TO PUBLIC';
  ELSE
    RAISE NOTICE 'autohub_live is not linked yet (03_autohub_link.sql): catalogue.shop_stock not created';
  END IF;
END $$;

-- Item codes are looked up in capitals (the existing unique index is on item_code as typed)
CREATE INDEX IF NOT EXISTS ix_oitm_item_code_upper ON public.oitm (upper(item_code));

GRANT USAGE ON SCHEMA catalogue TO PUBLIC;
GRANT EXECUTE ON FUNCTION catalogue.norm_no(text), catalogue.oe_format_rank(text, text), catalogue.picture_source(text), catalogue.status_usable(text), catalogue.status_note(text),
  catalogue.item_picture(integer), catalogue.item_detail(text, text), catalogue.item_stock_prices(text[], text),
  catalogue.item_group_of(text), catalogue.maker_is_ours(text) TO PUBLIC;
-- item_facts reads tables directly; it is called through item_detail (SECURITY DEFINER), not by apps.
REVOKE ALL ON FUNCTION catalogue.item_facts(integer, jsonb) FROM PUBLIC;

COMMIT;

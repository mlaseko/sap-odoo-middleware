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
-- OE numbers of these makes, whatever its own group (a BMW item keeps a Land Rover or Ford OE number it shares, never a
-- Nissan one). Aftermarket numbers are all kept (a brand SAP does not hold may still carry the number needed); the
-- brands SAP holds items for are marked and come first. Makers are matched on letters and digits from the start
-- ("FORDUSA" is FORD, "MERCEDESBENZ" MERCEDES). Change the list here, never in app code.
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

-- The brands SAP holds items for (the brand list's spelling), read live from SAP, else from the copy.
CREATE OR REPLACE FUNCTION catalogue.our_brands() RETURNS text[]
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $f$
DECLARE v text[];
BEGIN
  BEGIN
    SELECT array_agg(DISTINCT catalogue.brand_of(b)) INTO v
      FROM (SELECT DISTINCT p."U_MdlTEST" AS b FROM autohub_live."Products" p) x WHERE coalesce(btrim(b), '') <> '';
  EXCEPTION WHEN OTHERS THEN v := NULL;
  END;
  IF v IS NULL THEN
    SELECT array_agg(DISTINCT catalogue.brand_of(b)) INTO v
      FROM (SELECT DISTINCT h."U_MdlTEST" AS b FROM public."NeonAutoHubProducts" h) x WHERE coalesce(btrim(b), '') <> '';
  END IF;
  RETURN coalesce(v, '{}');
END
$f$;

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
ours AS (SELECT catalogue.our_brands() AS brands),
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
  SELECT (SELECT canonical_oem_number FROM o) AS raw, 'oem' AS kind, NULL::text AS maker, 'catalogue' AS source, 1 AS prio
  UNION ALL
  SELECT r.oem_number, CASE WHEN coalesce(r.reference_type, 'oem') = 'oem' THEN 'oem' ELSE 'equivalent' END,
         r.manufacturer_name, coalesce(r.source_provider, r.source, 'catalogue'), CASE WHEN coalesce(r.reference_type, 'oem') = 'oem' THEN 2 ELSE 5 END
    FROM public.oitm_cross_reference r WHERE r.oitm_id = p_oitm_id
  UNION ALL
  SELECT e.normalized,
         CASE WHEN e.classification = 'oem' THEN 'oem' WHEN e.classification = 'supplier_part' THEN 'supplier'
              WHEN e.classification IN ('kit_component', 'possible_kit_component') THEN 'kit' END,
         e.suspected_manufacturer, 'extracted', 3
    FROM public.oitm_extracted_oems e WHERE e.oitm_id = p_oitm_id AND e.classification IN ('oem', 'supplier_part', 'kit_component', 'possible_kit_component')
  UNION ALL
  SELECT t, 'oem', NULL, 'sap_item_name', 4
    FROM regexp_split_to_table(coalesce(p_sap->>'nameSap', ''), '/') AS t
   WHERE length(regexp_replace(t, '[^0-9]', '', 'g')) >= 5
),
nums AS (
  SELECT n.*, catalogue.norm_no(n.raw) AS n,
         CASE WHEN catalogue.norm_no(n.raw) = (SELECT own_code FROM own2) THEN 'own'
              WHEN catalogue.norm_no(n.raw) = (SELECT sap_art FROM own2) AND n.source = 'sap_item_name' THEN 'article'
              WHEN oc.c IS NOT NULL AND catalogue.norm_no(n.raw) ~ '^LR[0-9]{6}$' THEN 'ours_lr'
              WHEN oc.c IS NOT NULL THEN 'ours' END AS role
    FROM raw_nums n LEFT JOIN our_codes oc ON oc.c = catalogue.norm_no(n.raw)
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
oe AS (
  SELECT DISTINCT ON (n) n, btrim(regexp_replace(raw, '\+$', '')) AS number, replace(maker, '_', ' ') AS maker, source, prio, role
    FROM shown WHERE kind = 'oem' ORDER BY n, prio, (maker IS NULL)
),
eq_brands AS (SELECT m, catalogue.brand_of(m) AS brand FROM (SELECT DISTINCT maker AS m FROM shown WHERE kind = 'equivalent') d),
eq AS (  -- one row per number and brand, whatever the spacing or the brand's spelling
  SELECT DISTINCT ON (s.n, coalesce(b.brand, '')) s.n, b.brand
    FROM shown s LEFT JOIN eq_brands b ON b.m IS NOT DISTINCT FROM s.maker
   WHERE s.kind = 'equivalent' AND s.n NOT IN (SELECT n FROM oe)
     AND s.n IS DISTINCT FROM (SELECT sap_art FROM own2)  -- the item's own article is not another brand's number

   ORDER BY s.n, coalesce(b.brand, ''), s.prio
),
sup AS (SELECT DISTINCT ON (n) n, raw AS number, maker FROM shown WHERE kind = 'supplier' AND n NOT IN (SELECT n FROM oe) ORDER BY n),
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
  'oeNumbers', coalesce((SELECT jsonb_agg(jsonb_build_object('number', number, 'maker', maker, 'source', source,
                   'alsoOurItemCode', CASE WHEN role = 'ours_lr' THEN (SELECT jsonb_build_object('itemCode', l.item_code, 'description', l.description) FROM lr_label l WHERE l.n = oe.n LIMIT 1) END)
                   ORDER BY prio, (maker IS NULL), maker, number) FROM oe), '[]'::jsonb),
  -- Other brands' numbers are often hundreds (one item has 26,000): only how many, by brand, here; the numbers
  -- themselves on demand from catalogue.item_equivalents.
  'equivalentsTotal', (SELECT count(*) FROM eq),
  -- each brand with its count; `stocked`: SAP holds items of that brand (they come first)
  'equivalentBrands', coalesce((SELECT jsonb_agg(jsonb_build_object('brand', b.brand, 'count', b.n, 'stocked', b.stocked)
                                  ORDER BY b.stocked DESC, b.n DESC, b.brand NULLS LAST)
                   FROM (SELECT brand, count(*) AS n, coalesce(brand = ANY (coalesce((SELECT brands FROM ours), '{}'::text[])), false) AS stocked
                           FROM eq GROUP BY brand) b), '[]'::jsonb),
  'equivalentsStocked', (SELECT count(*) FROM eq WHERE brand = ANY (coalesce((SELECT brands FROM ours), '{}'::text[]))),
  'supplierNumbers', coalesce((SELECT jsonb_agg(jsonb_build_object('number', number, 'brand', maker) ORDER BY number) FROM sup), '[]'::jsonb),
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

-- Other brands' numbers for an item, on demand: one row per number and brand (spacing and brand spellings
-- folded), optionally one brand or numbers containing a search, a page at a time.
--   SELECT catalogue.item_equivalents('LR100255');                         -- first 100, by brand then number
--   SELECT catalogue.item_equivalents('LR100255', 'FEBI BILSTEIN');        -- one brand
--   SELECT catalogue.item_equivalents('LR100255', NULL, '1752', 0, 50);    -- numbers containing 1752
DROP FUNCTION IF EXISTS catalogue.item_equivalents(text, text, text, integer, integer);  -- before the stocked-only switch
CREATE OR REPLACE FUNCTION catalogue.item_equivalents(p_key text, p_brand text DEFAULT NULL, p_search text DEFAULT NULL,
                                                      p_offset integer DEFAULT 0, p_limit integer DEFAULT 100,
                                                      p_stocked_only boolean DEFAULT false) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
-- planned for the item at hand on every call: a generic plan (Postgres' default after five calls) reads every item's rows
SET plan_cache_mode = force_custom_plan AS $f$
DECLARE
  v_key  text := btrim(coalesce(p_key, ''));
  v_id   integer;
  v_out  jsonb;
BEGIN
  -- The item first (as catalogue.item_detail resolves a key), so the query below is planned for one row
  IF v_key ~* '^oitm:[0-9]+$' THEN
    SELECT id INTO v_id FROM public.oitm WHERE id = substr(v_key, 6)::int;
  ELSIF v_key ~* '^tecdoc:[0-9]+$' THEN
    SELECT id INTO v_id FROM public.oitm WHERE tecdoc_article_id = substr(v_key, 8)::int
     ORDER BY (item_code IS NULL), catalogue.status_usable(lookup_status) DESC, id DESC LIMIT 1;
  ELSE
    SELECT id INTO v_id FROM public.oitm WHERE upper(item_code) = upper(v_key) ORDER BY id DESC LIMIT 1;
  END IF;
  IF v_id IS NULL THEN
    RETURN jsonb_build_object('found', false, 'total', 0, 'offset', 0, 'numbers', '[]'::jsonb);
  END IF;

  WITH item AS (SELECT o.id, o.item_code, o.canonical_oem_number FROM public.oitm o WHERE o.id = v_id),
  ours AS (SELECT catalogue.our_brands() AS brands),
  oe AS (  -- the makers' numbers are shown as OE numbers (the same sources as item_facts), not again here
    SELECT catalogue.norm_no(r.oem_number) AS n FROM public.oitm_cross_reference r
     WHERE r.oitm_id = v_id AND coalesce(r.reference_type, 'oem') = 'oem'
       AND (coalesce(btrim(r.manufacturer_name), '') = '' OR catalogue.maker_is_ours(r.manufacturer_name))
    UNION SELECT catalogue.norm_no(canonical_oem_number) FROM item
    UNION SELECT e.normalized FROM public.oitm_extracted_oems e WHERE e.oitm_id = v_id AND e.classification = 'oem'
       AND (coalesce(btrim(e.suspected_manufacturer), '') = '' OR catalogue.maker_is_ours(e.suspected_manufacturer))
    -- the item's own article (SAP) is not another brand's number either
    UNION SELECT catalogue.norm_no(h."U_Article_No") FROM item JOIN public."NeonAutoHubProducts" h ON h."ItemCode" = item.item_code
    UNION SELECT catalogue.norm_no(t) FROM item JOIN public."NeonAutoHubProducts" h ON h."ItemCode" = item.item_code,
                 regexp_split_to_table(coalesce(h."ItemName", ''), '/') AS t
           WHERE length(regexp_replace(t, '[^0-9]', '', 'g')) >= 5
  ),
  raw_eq AS (
    SELECT r.oem_number, r.manufacturer_name, catalogue.norm_no(r.oem_number) AS n
      FROM public.oitm_cross_reference r WHERE r.oitm_id = v_id AND r.reference_type = 'iam_equivalent'
  ),
  brands AS (SELECT m, catalogue.brand_of(m) AS brand FROM (SELECT DISTINCT manufacturer_name AS m FROM raw_eq) d),
  our_codes AS (
    SELECT catalogue.norm_no(item_code) AS c FROM public.oitm WHERE item_code IS NOT NULL
    UNION SELECT catalogue.norm_no("ItemCode") FROM public."NeonAutoHubProducts" WHERE "ItemCode" IS NOT NULL
  ),
  eq AS (  -- one row per number and brand, whatever the spacing or the brand's spelling
    SELECT DISTINCT ON (r.n, coalesce(b.brand, '')) btrim(regexp_replace(r.oem_number, '\+$', '')) AS number, r.n, b.brand
      FROM raw_eq r LEFT JOIN brands b ON b.m IS NOT DISTINCT FROM r.manufacturer_name
      LEFT JOIN our_codes oc ON oc.c = r.n, item
     WHERE r.n IS NOT NULL AND r.n NOT IN (SELECT n FROM oe WHERE n IS NOT NULL)
       AND r.n IS DISTINCT FROM catalogue.norm_no(item.item_code)
       -- another item's code of a make whose codes cannot be part numbers is a leak (Land Rover's stay: docs/ITEM_DATA.md section 2)
       AND (oc.c IS NULL OR r.n ~ '^LR[0-9]{6}$')

     ORDER BY r.n, coalesce(b.brand, ''), length(r.oem_number) DESC
  ),
  flagged AS (SELECT eq.*, coalesce(eq.brand = ANY (coalesce((SELECT brands FROM ours), '{}'::text[])), false) AS stocked FROM eq),
  picked AS (
    SELECT * FROM flagged
     WHERE (p_brand IS NULL OR brand = catalogue.brand_of(p_brand))
       AND (NOT coalesce(p_stocked_only, false) OR stocked)
       AND (coalesce(btrim(p_search), '') = '' OR n LIKE '%' || catalogue.norm_no(p_search) || '%')
  )
  SELECT jsonb_build_object(
    'found', true,
    'total', (SELECT count(*) FROM picked),
    'offset', greatest(coalesce(p_offset, 0), 0),
    'stocked', (SELECT count(*) FROM picked WHERE stocked),
    -- brands we stock first, then by brand and number
    'numbers', coalesce((SELECT jsonb_agg(jsonb_build_object('number', number, 'brand', brand, 'stocked', stocked) ORDER BY stocked DESC, brand NULLS LAST, n)
                           FROM (SELECT * FROM picked ORDER BY stocked DESC, brand NULLS LAST, n
                                 OFFSET greatest(coalesce(p_offset, 0), 0) LIMIT least(greatest(coalesce(p_limit, 100), 1), 500)) x), '[]'::jsonb))
    INTO v_out;
  RETURN v_out;
END
$f$;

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
GRANT EXECUTE ON FUNCTION catalogue.norm_no(text), catalogue.picture_source(text), catalogue.status_usable(text), catalogue.status_note(text),
  catalogue.item_picture(integer), catalogue.item_detail(text, text), catalogue.item_stock_prices(text[], text),
  catalogue.item_equivalents(text, text, text, integer, integer, boolean), catalogue.item_group_of(text),
  catalogue.maker_is_ours(text), catalogue.our_brands() TO PUBLIC;
-- item_facts reads tables directly; it is called through item_detail (SECURITY DEFINER), not by apps.
REVOKE ALL ON FUNCTION catalogue.item_facts(integer, jsonb) FROM PUBLIC;

COMMIT;

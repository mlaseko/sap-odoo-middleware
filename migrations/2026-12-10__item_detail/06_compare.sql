-- 06  Read-only check after 01-04: the new reader against what the apps showed before, item by item.  (2026-12-10)
--
-- Nothing is written. "Before" is rebuilt from the backups 01 and 02 took (catalogue_backup.*) and from the
-- rules the old readers used (Sales App server/product-details.ts; Data-Sync-Hub getOitmArticleDetail).
-- Expected: no item has fewer specifications than before (a combined value that only repeats others aside); fewer
-- OE numbers only where numbers of makes we do not deal in were dropped, a number repeated in another form was listed
-- once ('37140141444part', BMW's 7-digit form of an 11-digit number listed), the item's own supplier article number was
-- among them (VIKA 66980007901) or the list passed 25 (owner, 10 Dec 2026);
-- fewer pictures only for the 14 PDFs and LR100120; brands differ where the old reader showed the donor's brand or a
-- different spelling.
--   psql "$PARTSCATALOG_NEON_URL" -f 06_compare.sql            (several minutes: it reads every item)

\timing on
CREATE TEMP TABLE cmp AS
WITH ours AS (SELECT catalogue.norm_no(item_code) AS c FROM public.oitm WHERE item_code IS NOT NULL),
items AS MATERIALIZED (SELECT o.*, catalogue.item_detail(o.item_code, 'staff') AS d FROM public.oitm o WHERE o.item_code IS NOT NULL)
SELECT o.id, o.item_code,
  coalesce(nullif(bp.image_url, ''), nullif(o.image_url, ''),
           (SELECT ta.image_url FROM public.tecdoc_article ta WHERE ta.tecdoc_article_id = o.tecdoc_article_id AND coalesce(ta.image_url, '') <> '' LIMIT 1)) AS old_picture,
  o.d->'pictures'->'main'->>'url' AS new_picture,
  coalesce(nullif(bb.original_supplier_name, ''), o.supplier_name) AS old_brand_sales_app,
  bb.original_brand_normalized AS old_brand_dsh,
  o.d->'item'->>'brand' AS new_brand,
  (SELECT count(DISTINCT catalogue.norm_no(x)) FROM (SELECT o.canonical_oem_number AS x UNION ALL
      SELECT r.oem_number FROM public.oitm_cross_reference r WHERE r.oitm_id = o.id AND coalesce(r.reference_type, 'oem') = 'oem') z
    WHERE catalogue.norm_no(x) IS NOT NULL AND catalogue.norm_no(x) NOT IN (SELECT c FROM ours)) AS old_oe,
  jsonb_array_length(o.d->'oeNumbers') AS new_oe,
  (o.d->>'oeNumbersTotal')::int AS new_oe_total,
  (SELECT count(DISTINCT catalogue.norm_no(r.oem_number)) FROM public.oitm_cross_reference r
    WHERE r.oitm_id = o.id AND coalesce(r.reference_type, 'oem') = 'oem' AND coalesce(btrim(r.manufacturer_name), '') <> ''
      AND NOT catalogue.maker_is_ours(r.manufacturer_name)) AS other_make_oe,
  (WITH z AS (SELECT DISTINCT n FROM (SELECT catalogue.norm_no(o.canonical_oem_number) AS n UNION ALL
                SELECT catalogue.norm_no(r.oem_number) FROM public.oitm_cross_reference r
                 WHERE r.oitm_id = o.id AND coalesce(r.reference_type, 'oem') = 'oem') y WHERE n IS NOT NULL)
   SELECT count(*) FROM z a WHERE EXISTS (SELECT 1 FROM z b WHERE b.n <> a.n AND (b.n = regexp_replace(a.n, '(PART|KIT|CPL[0-9]?|SET[0-9]?)$', '')
                                       OR (a.n ~ '^[0-9]{7}$' AND b.n ~ '^[0-9]{11}$' AND right(b.n, 7) = a.n)))) AS repeated_forms,
  (SELECT count(DISTINCT catalogue.norm_no(x)) FROM (SELECT o.canonical_oem_number AS x UNION ALL
      SELECT r.oem_number FROM public.oitm_cross_reference r WHERE r.oitm_id = o.id AND coalesce(r.reference_type, 'oem') = 'oem') z
    WHERE coalesce(o.d->'item'->>'brand', '') <> 'OE'
      AND catalogue.norm_no(x) IN (catalogue.norm_no(o.article_number), catalogue.norm_no(o.d->'item'->>'articleNumber'))) AS own_article_numbers,
  (SELECT count(*) FROM jsonb_array_elements(o.d->'oeNumbers') e WHERE jsonb_typeof(e->'alsoOurItemCode') = 'object') AS lr_numbers_kept,
  (SELECT count(*) FROM public.oitm_specification s WHERE s.oitm_id = o.id) AS old_specs,
  jsonb_array_length(o.d->'specifications') AS new_specs,
  o.d->'detailsFrom'->>'kind' AS details_from,
  (o.d->'stock'->>'live')::boolean AS live
FROM items o
LEFT JOIN catalogue_backup.oitm_picture_2026_12_10 bp ON bp.id = o.id
LEFT JOIN catalogue_backup.oitm_brand_2026_12_10 bb ON bb.id = o.id;

SELECT count(*) AS items,
  count(*) FILTER (WHERE live) AS live_stock_and_price,
  count(*) FILTER (WHERE old_picture IS DISTINCT FROM new_picture) AS picture_changed,
  count(*) FILTER (WHERE old_picture IS NULL AND new_picture IS NOT NULL) AS picture_gained,
  count(*) FILTER (WHERE old_picture IS NOT NULL AND new_picture IS NULL) AS picture_removed,
  count(*) FILTER (WHERE old_brand_sales_app IS DISTINCT FROM new_brand) AS brand_changed_vs_sales_app,
  count(*) FILTER (WHERE old_brand_dsh IS DISTINCT FROM new_brand) AS brand_changed_vs_dsh,
  count(*) FILTER (WHERE new_oe < old_oe) AS fewer_oe, count(*) FILTER (WHERE new_oe > old_oe) AS more_oe,
  count(*) FILTER (WHERE new_oe_total > 25) AS oe_over_25, sum(other_make_oe) AS other_make_oe_dropped,
  sum(repeated_forms) AS repeated_forms_listed_once, sum(own_article_numbers) AS own_article_numbers_removed,
  count(*) FILTER (WHERE new_specs < old_specs) AS fewer_specs, count(*) FILTER (WHERE new_specs > old_specs) AS more_specs,
  sum(lr_numbers_kept) AS land_rover_numbers_kept,
  count(*) FILTER (WHERE details_from = 'borrowed') AS borrowed_details
FROM cmp;

-- Items with fewer OE numbers that neither the make rule, a repeated form, the item's own article number nor the cap of
-- 25 explains (expected: none)
SELECT item_code, old_oe, new_oe, new_oe_total, other_make_oe, repeated_forms, own_article_numbers FROM cmp
 WHERE new_oe < old_oe AND new_oe_total <= 25 AND old_oe - other_make_oe - repeated_forms - own_article_numbers > new_oe
 ORDER BY item_code LIMIT 50;
-- Items with fewer specifications (expected: only combined values that repeat single ones)
SELECT item_code, old_specs, new_specs FROM cmp WHERE new_specs < old_specs ORDER BY item_code LIMIT 50;
-- Pictures removed (expected: LR100120 only; the 14 PDFs sit on rows without an item code)
SELECT item_code, old_picture FROM cmp WHERE old_picture IS NOT NULL AND new_picture IS NULL ORDER BY item_code;

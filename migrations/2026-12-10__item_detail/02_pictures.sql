-- 02  Right pictures for Germax and OE items; no PDFs as pictures.                (2026-12-10)
--
-- Why: 765 GERMAX items showed a picture borrowed from another article (605), no picture (144) or another
-- Germax file (16), although Germax's own picture for the item's SAP article number is in
-- neon_germax_products. The visual audit (visual_audit_results) flagged 79 pictures as a different part;
-- matching by article number (owner rule, 10 Dec 2026) settles them, and the file names confirm it
-- (LR102282 "Crankshaft Oil Seal" -> GL2573-Crankshaft-Oil-Seal-...). 14 catalogue rows had a PDF as picture.
--
-- Rules, in this order (one picture rule per item):
--   germax_article   brand GERMAX: the Germax product with the same article number (SAP U_Article_No),
--                    the row for this item code first. Its gallery (all_image_urls) replaces the item's gallery.
--   germax_audit     brand GERMAX, no Germax product row: the Germax picture the visual audit found, when its
--                    file name starts with the article number (LR102187, LR102269, LR102274).
--   germax_by_oe     brand OE (genuine): the Germax product listing the item's article (an OE number) among its
--                    OE numbers.
--   germax_equivalent  other brands the audit showed a wrong picture for, checked one by one (owner, 10 Dec 2026):
--                    Germax's picture of the same part, labelled as an equivalent part's picture.
--   remove           wrong picture and no right one: LR100120 (GSP drive shaft joint kit).
--   no_pdf           a PDF is not a picture: the link is cleared (rows without an item code).
-- Matching never uses the item code: an article equal to the item's own code is ignored.
-- Kept as they are: VOL10016 (right picture), LR102363 (SAP data error: described "Piston Rings", article
-- GL3564 is Germax's engine timing cover; fix the article or the description in SAP first).
--
-- Run after 01 (it uses catalogue.brand_of), as the database owner:   psql "$PARTSCATALOG_NEON_URL" -f 02_pictures.sql
-- Backs up first, writes an audit row per change, one transaction. Idempotent.
-- The full contract: docs/ITEM_DATA.md.

BEGIN;

CREATE TEMP TABLE pic_sap ON COMMIT DROP AS
  SELECT o.id, o.item_code, o.image_url, catalogue.brand_of(h."U_MdlTEST") AS brand,
         upper(regexp_replace(coalesce(h."U_Article_No", ''), '[^A-Za-z0-9]', '', 'g')) AS art
    FROM public.oitm o JOIN public."NeonAutoHubProducts" h ON h."ItemCode" = o.item_code;
-- An article equal to the item's own code is an internal code, never a number to match on (Land Rover item codes
-- LR1xxxxx share the format of Land Rover OE numbers; see docs/ITEM_DATA.md, "Item codes are not part numbers").
UPDATE pic_sap SET art = '' WHERE art = upper(regexp_replace(coalesce(item_code, ''), '[^A-Za-z0-9]', '', 'g'));

-- A Germax row's gallery as an array: all_image_urls is a JSON array (older rows: comma-joined), image_url first.
CREATE OR REPLACE FUNCTION pg_temp.germax_gallery(main text, all_urls text) RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$
  SELECT array_agg(u ORDER BY ord) FROM (
    SELECT DISTINCT ON (u) u, ord FROM (
      SELECT main AS u, 0 AS ord
      UNION ALL
      SELECT btrim(x.u), x.n FROM (
        SELECT e AS u, n FROM jsonb_array_elements_text(CASE WHEN btrim(coalesce(all_urls, '')) LIKE '[%' THEN all_urls::jsonb ELSE '[]'::jsonb END) WITH ORDINALITY AS t(e, n)
        UNION ALL
        SELECT e, n FROM unnest(CASE WHEN btrim(coalesce(all_urls, '')) LIKE '[%' THEN '{}'::text[] ELSE string_to_array(all_urls, ',') END) WITH ORDINALITY AS t(e, n)
      ) x
    ) y WHERE coalesce(u, '') ~* '^https?://' ORDER BY u, ord
  ) z
$$;

CREATE TEMP TABLE pic (id int PRIMARY KEY, item_code text, rule text, image_url text, gallery text[], source text) ON COMMIT DROP;

-- germax_article
INSERT INTO pic
  SELECT DISTINCT ON (s.id) s.id, s.item_code, 'germax_article', g.image_url, pg_temp.germax_gallery(g.image_url, g.all_image_urls), 'germax'
    FROM pic_sap s
    JOIN public.neon_germax_products g ON upper(regexp_replace(g.germax_article_number, '[^A-Za-z0-9]', '', 'g')) = s.art
   WHERE s.brand = 'GERMAX' AND s.art <> '' AND coalesce(g.image_url, '') <> '' AND s.item_code <> 'LR102363'
   ORDER BY s.id, (g.item_code = s.item_code) DESC, g.item_code;

-- germax_audit
INSERT INTO pic
  SELECT DISTINCT ON (s.id) s.id, s.item_code, 'germax_audit', v.germax_image, ARRAY[v.germax_image], 'germax'
    FROM pic_sap s
    JOIN public.visual_audit_results v ON v.item_code = s.item_code
   WHERE s.brand = 'GERMAX' AND s.art <> '' AND s.item_code <> 'LR102363'
     AND upper(regexp_replace(split_part(v.germax_image, '/', -1), '[^A-Za-z0-9]', '', 'g')) LIKE s.art || '%'
     AND NOT EXISTS (SELECT 1 FROM pic p WHERE p.id = s.id)
   ORDER BY s.id, v.id DESC;

-- germax_by_oe
INSERT INTO pic
  SELECT DISTINCT ON (s.id) s.id, s.item_code, 'germax_by_oe', g.image_url, pg_temp.germax_gallery(g.image_url, g.all_image_urls), 'germax_equivalent'
    FROM pic_sap s
    JOIN public.neon_germax_products g
      ON s.art = ANY (regexp_split_to_array(upper(regexp_replace(coalesce(g.oem_part_number, ''), '[^A-Za-z0-9 ,/]', '', 'g')), '[ ,/]+'))
   WHERE s.brand = 'OE' AND s.art <> '' AND coalesce(g.image_url, '') <> ''
     AND NOT EXISTS (SELECT 1 FROM pic p WHERE p.id = s.id)
   ORDER BY s.id, g.item_code;

-- germax_equivalent (checked one by one)
INSERT INTO pic
  SELECT DISTINCT ON (s.id) s.id, s.item_code, 'germax_equivalent', v.germax_image, ARRAY[v.germax_image], 'germax_equivalent'
    FROM pic_sap s JOIN public.visual_audit_results v ON v.item_code = s.item_code
   WHERE s.item_code IN ('LR100014', 'LR100025', 'LR100074', 'LR100130', 'LR100138', 'LR100725', 'VOL10048')
     AND coalesce(v.germax_image, '') ~* '^https?://'
     AND NOT EXISTS (SELECT 1 FROM pic p WHERE p.id = s.id)
   ORDER BY s.id, v.id DESC;

-- remove
INSERT INTO pic
  SELECT s.id, s.item_code, 'remove', NULL, NULL, NULL FROM pic_sap s
   WHERE s.item_code IN ('LR100120') AND NOT EXISTS (SELECT 1 FROM pic p WHERE p.id = s.id);

-- no_pdf
INSERT INTO pic
  SELECT o.id, o.item_code, 'no_pdf', NULL, NULL, NULL FROM public.oitm o
   WHERE o.image_url ~* '\.pdf($|\?)' AND NOT EXISTS (SELECT 1 FROM pic p WHERE p.id = o.id);

-- Only items whose picture or gallery actually changes
CREATE TEMP TABLE pic_change ON COMMIT DROP AS
  SELECT p.*, o.image_url AS before_url,
         (SELECT array_agg(i.url ORDER BY i.sort_order, i.id) FROM public.oitm_image i WHERE i.oitm_id = p.id) AS before_gallery
    FROM pic p JOIN public.oitm o ON o.id = p.id;
DELETE FROM pic_change c
 WHERE c.before_url IS NOT DISTINCT FROM c.image_url
   AND (c.rule IN ('remove', 'no_pdf') OR c.before_gallery IS NOT DISTINCT FROM c.gallery);

-- Before-images (first run only)
CREATE TABLE IF NOT EXISTS catalogue_backup.oitm_picture_2026_12_10 AS
  SELECT o.id, o.item_code, o.image_url FROM public.oitm o WHERE o.id IN (SELECT id FROM pic_change);
CREATE TABLE IF NOT EXISTS catalogue_backup.oitm_image_2026_12_10 AS
  SELECT i.* FROM public.oitm_image i WHERE i.oitm_id IN (SELECT id FROM pic_change);

INSERT INTO public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  SELECT c.id, 'item_detail_2026_12_10', 'picture_' || c.rule, 'oitm',
         jsonb_build_object('image_url', c.before_url, 'gallery', c.before_gallery),
         jsonb_build_object('image_url', c.image_url, 'gallery', c.gallery),
         jsonb_build_object('item_code', c.item_code, 'source', c.source)
    FROM pic_change c;

UPDATE public.oitm o SET image_url = c.image_url, write_date = now()
  FROM pic_change c WHERE c.id = o.id AND o.image_url IS DISTINCT FROM c.image_url;

-- Gallery: replaced by the new pictures; for remove / no_pdf only the bad picture leaves the gallery.
DELETE FROM public.oitm_image i USING pic_change c
 WHERE i.oitm_id = c.id AND (c.gallery IS NOT NULL OR i.url = c.before_url OR i.url ~* '\.pdf($|\?)');
INSERT INTO public.oitm_image (oitm_id, url, media_type, description, sort_order, source)
  SELECT c.id, g.u, CASE WHEN g.u ~* '\.png($|\?)' THEN 'PNG' WHEN g.u ~* '\.webp($|\?)' THEN 'WEBP' ELSE 'JPG' END,
         CASE WHEN c.source = 'germax_equivalent' THEN 'Picture of an equivalent Germax part' ELSE 'Picture' END,
         g.n - 1, c.source
    FROM pic_change c CROSS JOIN LATERAL unnest(c.gallery) WITH ORDINALITY AS g(u, n)
   WHERE c.gallery IS NOT NULL;

COMMIT;

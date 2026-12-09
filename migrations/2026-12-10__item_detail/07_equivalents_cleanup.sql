-- 07  Other brands' numbers: one row per number and brand.                         (2026-12-10)
--
-- Why: oitm_cross_reference holds 3.64 million aftermarket rows (reference_type iam_equivalent). Some are the same
-- number for the same brand written twice: once with spaces or dashes and once without ("12.SB.696" / "12SB696"),
-- or under two spellings of one brand ("FEBI" / "FEBI BILSTEIN", "vika" / "VIKA"). On 10 Dec 2026: 9,460 rows
-- differed only in spacing and about 42,000 only in the brand's spelling. The reader already shows each number once
-- (catalogue.item_detail, catalogue.item_equivalents); this removes the repeats from the data as well.
--
-- Kept per item, number (letters and digits only) and brand (catalogue.brand_of): the row whose brand is spelled
-- as the brand list spells it, then the one written with its separators, then the oldest. OE rows (type oem) are
-- not touched. The removed rows are backed up whole; one audit row per item records how many went.
--
-- Run after 01 (catalogue.brand_of) as the database owner:   psql "$PARTSCATALOG_NEON_URL" -f 07_equivalents_cleanup.sql
-- One transaction. A second run removes nothing. The full contract: docs/ITEM_DATA.md.

BEGIN;

CREATE TEMP TABLE eq_brand ON COMMIT DROP AS
  SELECT m, catalogue.brand_of(m) AS brand
    FROM (SELECT DISTINCT manufacturer_name AS m FROM public.oitm_cross_reference WHERE reference_type = 'iam_equivalent') d;

CREATE TEMP TABLE eq_ranked ON COMMIT DROP AS
  SELECT r.id, r.oitm_id,
         row_number() OVER (
           PARTITION BY r.oitm_id, catalogue.norm_no(r.oem_number), coalesce(b.brand, '')
           ORDER BY (r.manufacturer_name IS NOT DISTINCT FROM b.brand) DESC, length(r.oem_number) DESC, r.id
         ) AS rn
    FROM public.oitm_cross_reference r
    LEFT JOIN eq_brand b ON b.m IS NOT DISTINCT FROM r.manufacturer_name
   WHERE r.reference_type = 'iam_equivalent' AND catalogue.norm_no(r.oem_number) IS NOT NULL;

CREATE TEMP TABLE eq_drop ON COMMIT DROP AS SELECT id, oitm_id FROM eq_ranked WHERE rn > 1;

-- Before-image of every removed row (first run only, then added to on later runs)
CREATE TABLE IF NOT EXISTS catalogue_backup.oitm_cross_reference_equivalents_2026_12_10 AS
  SELECT r.* FROM public.oitm_cross_reference r WHERE false;
INSERT INTO catalogue_backup.oitm_cross_reference_equivalents_2026_12_10
  SELECT r.* FROM public.oitm_cross_reference r JOIN eq_drop d ON d.id = r.id;

INSERT INTO public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  SELECT d.oitm_id, 'item_detail_2026_12_10', 'merge_repeated_equivalents', 'oitm_cross_reference',
         jsonb_build_object('rows_removed', count(*)), NULL,
         jsonb_build_object('rule', 'same number (letters and digits) and same brand (catalogue.brand_of): one row kept',
                            'backup', 'catalogue_backup.oitm_cross_reference_equivalents_2026_12_10')
    FROM eq_drop d GROUP BY d.oitm_id;

DELETE FROM public.oitm_cross_reference r USING eq_drop d WHERE r.id = d.id;

COMMIT;

-- 01  One brand list, and a normalised brand on every catalogue item.            (2026-12-10)
--
-- Why: SAP spells its 182 brands 221 ways ("VIKA" / "vika", "LIQUI MOLY" / "LIQUIMOLY", "VALE0" with a zero),
-- and oitm.original_brand_normalized was empty on 109 items and inconsistent on others
-- ("LIQUI MOLY" next to "LIQUIMOLY", "MANN-FILTER" stored as "MANNFILTER").
--
-- What it does, in one transaction:
--   1. catalogue.brand_alias: every spelling (in capitals, single spaces) -> the brand. TecDoc's spelling where
--      TecDoc knows the brand; owner decisions of 10 Dec 2026 for the rest (UNBRANDED where no brand is known).
--   2. catalogue.brand_of(text): the brand for any spelling; unknown spellings come back in capitals.
--      The item reader (05) applies it on every read, so a new item never comes out without a brand.
--   3. Backs up and fills oitm.original_brand_normalized for every row (SAP's U_MdlTEST first, then the
--      catalogue's own fields), and original_supplier_name where it is empty. Each change gets an audit row.
--   4. Retires VAG10079 (unused; owner decision 10 Dec 2026): archived to oitm_ghost_archive, backed up, removed.
--      Deactivate it in SAP B1 by hand; the middleware has no endpoint for that.
--
-- Run as the database owner (neondb_owner) against Parts_Catalog:   psql "$PARTSCATALOG_NEON_URL" -f 01_brands.sql
-- Idempotent: a second run changes nothing (backups are only taken once).
-- The full contract: docs/ITEM_DATA.md.

BEGIN;

CREATE SCHEMA IF NOT EXISTS catalogue;
CREATE SCHEMA IF NOT EXISTS catalogue_backup;
COMMENT ON SCHEMA catalogue IS 'The one item reader (catalogue.item_detail) and the data it relies on. Contract: sap-odoo-middleware docs/ITEM_DATA.md.';
COMMENT ON SCHEMA catalogue_backup IS 'Before-images taken by the catalogue migrations (sap-odoo-middleware migrations/2026-12-10__item_detail).';

CREATE TABLE IF NOT EXISTS catalogue.brand_alias (
    spelling    text PRIMARY KEY,           -- as SAP or a supplier writes it, in capitals with single spaces
    brand       text NOT NULL,              -- the normalised brand
    note        text,
    updated_at  timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE catalogue.brand_alias IS 'Every known brand spelling -> the normalised brand. Add a row when a new spelling appears; never edit brands in code.';

INSERT INTO catalogue.brand_alias (spelling, brand, note) VALUES
  ('11151774701', 'UNBRANDED', 'a part number typed as the brand (VAG10079, dropped)'),
  ('ABAKUS', 'ABAKUS', 'same as TecDoc'),
  ('ABS', 'A.B.S.', 'TecDoc spelling'),
  ('AIC', 'AIC', 'same as TecDoc'),
  ('AJUSA', 'AJUSA', 'same as TecDoc'),
  ('AKS DASIS', 'AKS DASIS', 'same as TecDoc'),
  ('ALCO', 'ALCO FILTER', 'TecDoc spelling'),
  ('ALCO FILTERS', 'ALCO FILTER', 'TecDoc spelling'),
  ('ALFA', 'ALFA', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('ALLMAKES', 'ALLMAKES', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('ARMANI', 'ARMANI', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('AUTOSTAR', 'AUTOSTAR', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BBO', 'BBO', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BEARMACH', 'BEARMACH', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BEELITZ', 'BEELITZ', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BEHR HELLA', 'BEHR HELLA SERVICE', 'same maker'),
  ('BEHR HELLA SERVICE', 'BEHR HELLA SERVICE', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BGA', 'BGA', 'same as TecDoc'),
  ('BILSTEIN', 'BILSTEIN', 'same as TecDoc'),
  ('BLP', 'BLP', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BLUE PRINT', 'BLUE PRINT', 'same as TecDoc'),
  ('BLUEPRINT', 'BLUE PRINT', 'TecDoc spelling'),
  ('BMTSR', 'BMTSR', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BMW GROUP', 'BMW GROUP', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BOGAP', 'BOGAP', 'same as TecDoc'),
  ('BOGE', 'BOGE', 'same as TecDoc'),
  ('BOR', 'BOR', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BORGE WARNER', 'BORGWARNER', 'misspelling'),
  ('BORSEHUNG', 'BORSEHUNG', 'same as TecDoc'),
  ('BOSCH', 'BOSCH', 'same as TecDoc'),
  ('BRAND', 'UNBRANDED', 'a spreadsheet header imported as an item'),
  ('BREMBO', 'BREMBO', 'same as TecDoc'),
  ('BREMI', 'BREMI', 'same as TecDoc'),
  ('BRITPART', 'BRITPART', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BRYMAN', 'BRYMAN', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BSC', 'BSC', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('BSG', 'BSG', 'same as TecDoc'),
  ('BTA', 'BTA', 'same as TecDoc'),
  ('CAFFARO', 'CAFFARO', 'same as TecDoc'),
  ('CASTRO', 'CASTROL', 'misspelling'),
  ('CHAMPION', 'CHAMPION', 'same as TecDoc'),
  ('CIFAM', 'CIFAM', 'same as TecDoc'),
  ('CONTINENTAL', 'CONTINENTAL', 'same as TecDoc'),
  ('CONTINENTAL VDO', 'CONTINENTAL/VDO', 'TecDoc name, kept apart from CONTINENTAL'),
  ('CORTECO', 'CORTECO', 'same as TecDoc'),
  ('DACO GERMANY', 'DACO GERMANY', 'same as TecDoc'),
  ('DAICO', 'DAICO', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('DARCO', 'DARCO', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('DELPHI', 'DELPHI', 'same as TecDoc'),
  ('DENCKERMANN', 'DENCKERMANN', 'same as TecDoc'),
  ('DENSO', 'DENSO', 'same as TecDoc'),
  ('DOLZ', 'DOLZ', 'same as TecDoc'),
  ('DPA', 'DPA', 'same as TecDoc'),
  ('DPH', 'DPH', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('DPI', 'DPI', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('DPO', 'DPO', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('DR MOTOR', 'DR.MOTOR AUTOMOTIVE', 'TecDoc spelling'),
  ('DR.MOTOR AUTOMOTIVE', 'DR.MOTOR AUTOMOTIVE', 'same as TecDoc'),
  ('ELRING', 'ELRING', 'same as TecDoc'),
  ('ELWIS ROYAL', 'ELWIS ROYAL', 'same as TecDoc'),
  ('ENEGIZER', 'ENERGIZER', 'misspelling'),
  ('ENGITECH', 'ENGITECH', 'same as TecDoc'),
  ('ESEN SKV', 'ESEN SKV', 'same as TecDoc'),
  ('EURO TOP', 'EURO TOP', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('FEBEST', 'FEBEST', 'same as TecDoc'),
  ('FEBI', 'FEBI BILSTEIN', 'same maker, short name'),
  ('FEBI BILSTEIN', 'FEBI BILSTEIN', 'same as TecDoc'),
  ('FEBIBILSTEIN', 'FEBI BILSTEIN', 'TecDoc spelling'),
  ('FERODO', 'FERODO', 'same as TecDoc'),
  ('FILTRON', 'FILTRON', 'same as TecDoc'),
  ('FOMOCO', 'FOMOCO', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('FORD', 'FORD', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('FREY', 'FREY', 'same as TecDoc'),
  ('FUCHS', 'FUCHS', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('GATES', 'GATES', 'same as TecDoc'),
  ('GEBA', 'GEBA', 'same as TecDoc'),
  ('GERMAX', 'GERMAX', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('GK', 'GK', 'same as TecDoc'),
  ('GLYCO', 'GLYCO', 'same as TecDoc'),
  ('GOETZE', 'GOETZE', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('GSP', 'GSP', 'same as TecDoc'),
  ('GST', 'GST', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('GTX', 'GTX', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('HASTINGS', 'HASTINGS', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('HCC', 'HCC', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('HELLA', 'HELLA', 'same as TecDoc'),
  ('HENGST', 'HENGST', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('HOFFER', 'HOFFER', 'same as TecDoc'),
  ('IMPERIUM', 'ORIGINAL IMPERIUM', 'short name'),
  ('INA', 'INA', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('JOHNS', 'JOHNS', 'same as TecDoc'),
  ('JP GROUP', 'JP GROUP', 'same as TecDoc'),
  ('JPN', 'JPN', 'same as TecDoc'),
  ('KAMOKA', 'KAMOKA', 'same as TecDoc'),
  ('KAMON', 'KAMON', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('KARL', 'KARL', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('KLG', 'KLG', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('KOITO', 'KOITO', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('KOLBENSCHMIDT', 'KOLBENSCHMIDT', 'same as TecDoc'),
  ('KRAFT AUTOMOTIVE', 'KRAFT AUTOMOTIVE', 'same as TecDoc'),
  ('LEMFORDER', 'LEMFÖRDER', 'TecDoc spelling'),
  ('LEMFÖRDER', 'LEMFÖRDER', 'same as TecDoc'),
  ('LIQUI MOLY', 'LIQUI MOLY', 'same as TecDoc'),
  ('LIQUIMOLY', 'LIQUI MOLY', 'TecDoc spelling'),
  ('LPR', 'LPR', 'same as TecDoc'),
  ('LUCAS', 'LUCAS', 'same as TecDoc'),
  ('LUK', 'LUK', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('LYNXAUTO', 'LYNXAUTO', 'same as TecDoc'),
  ('MAGNET MARELI', 'MAGNETI MARELLI', 'misspelling'),
  ('MAGNETI MARELLI', 'MAGNETI MARELLI', 'same as TecDoc'),
  ('MAHLE', 'MAHLE', 'same as TecDoc'),
  ('MAHLE/KNECHT', 'MAHLE', 'Knecht is Mahle''s filter brand; the catalogue says MAHLE'),
  ('MAN FILTER', 'MANN-FILTER', 'misspelling'),
  ('MANN', 'MANN-FILTER', 'short name'),
  ('MANN FILTER', 'MANN-FILTER', 'TecDoc spelling'),
  ('MANN-FILTER', 'MANN-FILTER', 'same as TecDoc'),
  ('MAPCO', 'MAPCO', 'same as TecDoc'),
  ('MASTER SPORTS', 'MASTER-SPORT GERMANY', 'TecDoc spelling'),
  ('MASTER-SPORT GERMANY', 'MASTER-SPORT GERMANY', 'same as TecDoc'),
  ('MATRIX', 'MATRIX', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('MAX GEAR', 'MAXGEAR', 'TecDoc spelling'),
  ('MAXGEAR', 'MAXGEAR', 'same as TecDoc'),
  ('MAXPART', 'MAXPART', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('MAYER', 'MAYER', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('MAZDA OE', 'MAZDA OE', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('MEAT & DORIA', 'MEAT & DORIA', 'same as TecDoc'),
  ('MERCEDES-BENZ', 'MERCEDES-BENZ', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('METALCAUCHO', 'METALCAUCHO', 'same as TecDoc'),
  ('METZEGER', 'METZGER AUTOTEILE', 'misspelling'),
  ('METZGER', 'METZGER AUTOTEILE', 'TecDoc spelling'),
  ('MEYLE', 'MEYLE', 'same as TecDoc'),
  ('MHL', 'MHL', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('MOOG', 'MOOG', 'same as TecDoc'),
  ('MOTORCRAFT', 'MOTORCRAFT', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('MVS AUTOPARTS', 'MVS AUTOPARTS', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('MXP', 'MXP', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('NAPA', 'NAPA', 'same as TecDoc'),
  ('NEW TEC ALFA', 'NEW TEC ALFA', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('NGK', 'NGK', 'same as TecDoc'),
  ('NISSENS', 'NISSENS', 'same as TecDoc'),
  ('NT', 'NT', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('NTA', 'NTA', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('NTY', 'NTY', 'same as TecDoc'),
  ('OCAP', 'OCAP', 'same as TecDoc'),
  ('OE', 'OE', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('OPTIMAL', 'OPTIMAL', 'same as TecDoc'),
  ('ORIGINAL IMPERIUM', 'ORIGINAL IMPERIUM', 'TecDoc name'),
  ('OSRAM', 'OSRAM', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('OXIMO', 'OXIMO', 'same as TecDoc'),
  ('PASCAL', 'PASCAL', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('PAYEN', 'PAYEN', 'same as TecDoc'),
  ('PHILIPS', 'PHILIPS', 'same as TecDoc'),
  ('PIERBURG', 'PIERBURG', 'same as TecDoc'),
  ('PREXAPARTS', 'PREXAPARTS', 'same as TecDoc'),
  ('QUICK BREAK', 'QUICK BREAK', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('QUINTON HAZELL', 'QUINTON HAZELL', 'same as TecDoc'),
  ('RAPRO', 'RAPRO', 'same as TecDoc'),
  ('REIHOCK', 'REIHOCK', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('RHEINMANN GERMANY', 'RHEINMANN GERMANY', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('RIDDEX', 'RIDEX', 'misspelling'),
  ('RIDEX', 'RIDEX', 'same as TecDoc'),
  ('RM GERMANY', 'RM GERMANY', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('ROBUST', 'ROBUST', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('RUV', 'RUV', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('SACHS', 'SACHS', 'same as TecDoc'),
  ('SALERI', 'SALERI', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('SASIC', 'SASIC', 'same as TecDoc'),
  ('SCHAEFFLER', 'SCHAEFFLER', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('SCHNEIDER', 'SCHNIEDER AUTOTECH', 'OE-numbered articles, as Schnieder sells'),
  ('SCHNIEDER', 'SCHNIEDER AUTOTECH', 'TecDoc spelling'),
  ('SIDEM', 'SIDEM', 'same as TecDoc'),
  ('SIM', 'SIM', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('SKF', 'SKF', 'same as TecDoc'),
  ('SNR', 'SNR', 'same as TecDoc'),
  ('STABILUS', 'STABILUS', 'same as TecDoc'),
  ('STARK', 'STARK', 'same as TecDoc'),
  ('STARK AUTOMOTIVE', 'STARK', 'TecDoc spelling'),
  ('SWF', 'SWF', 'same as TecDoc'),
  ('TAIWAN', 'UNBRANDED', 'a country, not a brand'),
  ('TALBRO', 'TALBRO', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('TEDGUM', 'TEDGUM', 'same as TecDoc'),
  ('TEXTAR', 'TEXTAR', 'same as TecDoc'),
  ('TG AUTO', 'TG AUTO', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('THERMOTECH', 'THERMOTECH', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('TIBAO', 'TIBAO', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('TOP DRIVE', 'TOP DRIVE', 'same as TecDoc'),
  ('TOPRAN', 'TOPRAN', 'same as TecDoc'),
  ('TRU', 'TRU', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('TRUCKTEC', 'TRUCKTEC AUTOMOTIVE', 'TecDoc spelling'),
  ('TRUCKTEC AUTOMOTIVE', 'TRUCKTEC AUTOMOTIVE', 'same as TecDoc'),
  ('TRW', 'TRW', 'same as TecDoc'),
  ('TTC', 'TTC', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('TWN', 'UNBRANDED', 'a country code, not a brand'),
  ('TYC', 'TYC', 'same as TecDoc'),
  ('UFI', 'UFI', 'same as TecDoc'),
  ('UNI', 'UNI', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('VAICO', 'VAICO', 'same as TecDoc'),
  ('VALE0', 'VALEO', 'zero typed for O'),
  ('VALEO', 'VALEO', 'same as TecDoc'),
  ('VAN WEZEL', 'VAN WEZEL', 'same as TecDoc'),
  ('VEMO', 'VEMO', 'same as TecDoc'),
  ('VICTOR REINZ', 'VICTOR REINZ', 'same as TecDoc'),
  ('VIKA', 'VIKA', 'same as TecDoc'),
  ('VIKTOR REINZ', 'VICTOR REINZ', 'misspelling'),
  ('VW GROUP', 'VW GROUP', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('WINFIL', 'WINFIL', 'not in TecDoc: kept as SAP spells it, in capitals'),
  ('ZIMMERMANN', 'ZIMMERMANN', 'same as TecDoc'),
  ('ZÜNDSPULE', 'ZÜNDSPULE', 'not in TecDoc: kept as SAP spells it, in capitals')
ON CONFLICT (spelling) DO UPDATE SET brand = EXCLUDED.brand, note = EXCLUDED.note, updated_at = now()
 WHERE catalogue.brand_alias.brand IS DISTINCT FROM EXCLUDED.brand OR catalogue.brand_alias.note IS DISTINCT FROM EXCLUDED.note;

CREATE OR REPLACE FUNCTION catalogue.brand_key(p text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT NULLIF(upper(regexp_replace(btrim(coalesce(p, '')), '\s+', ' ', 'g')), '') $$;

-- The brand for a spelling: the exact spelling, then the same letters and digits ("VICTORREINZ" -> VICTOR REINZ)
-- when they point at one brand only, then the spelling itself in capitals.
CREATE OR REPLACE FUNCTION catalogue.brand_of(p text) RETURNS text
LANGUAGE sql STABLE PARALLEL SAFE AS $$
  SELECT CASE WHEN catalogue.brand_key(p) IS NULL THEN NULL ELSE coalesce(
    (SELECT a.brand FROM catalogue.brand_alias a WHERE a.spelling = catalogue.brand_key(p)),
    (SELECT min(a.brand) FROM catalogue.brand_alias a
      WHERE regexp_replace(a.spelling, '[^[:alnum:]]', '', 'g') = regexp_replace(catalogue.brand_key(p), '[^[:alnum:]]', '', 'g')
     HAVING count(DISTINCT a.brand) = 1),
    catalogue.brand_key(p)) END
$$;

GRANT USAGE ON SCHEMA catalogue TO PUBLIC;
GRANT SELECT ON catalogue.brand_alias TO PUBLIC;
GRANT EXECUTE ON FUNCTION catalogue.brand_key(text), catalogue.brand_of(text) TO PUBLIC;

-- Before-image (first run only)
CREATE TABLE IF NOT EXISTS catalogue_backup.oitm_brand_2026_12_10 AS
  SELECT id, item_code, original_supplier_name, original_brand_normalized FROM public.oitm;

CREATE TEMP TABLE brand_target ON COMMIT DROP AS
  SELECT o.id, o.item_code, o.original_brand_normalized AS before_brand, o.original_supplier_name AS before_original,
         coalesce(catalogue.brand_of(h."U_MdlTEST"), catalogue.brand_of(o.original_supplier_name),
                  catalogue.brand_of(o.original_brand_normalized), catalogue.brand_of(o.supplier_name), 'UNBRANDED') AS brand,
         coalesce(nullif(btrim(o.original_supplier_name), ''), nullif(btrim(h."U_MdlTEST"), '')) AS original
    FROM public.oitm o
    LEFT JOIN public."NeonAutoHubProducts" h ON h."ItemCode" = o.item_code;

INSERT INTO public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  SELECT t.id, 'item_detail_2026_12_10', 'normalise_brand', 'oitm',
         jsonb_build_object('original_brand_normalized', t.before_brand, 'original_supplier_name', t.before_original),
         jsonb_build_object('original_brand_normalized', t.brand, 'original_supplier_name', t.original),
         jsonb_build_object('item_code', t.item_code, 'rule', 'catalogue.brand_of(SAP U_MdlTEST, then catalogue fields)')
    FROM brand_target t
   WHERE t.before_brand IS DISTINCT FROM t.brand OR t.before_original IS DISTINCT FROM t.original;

UPDATE public.oitm o SET original_brand_normalized = t.brand, original_supplier_name = t.original, write_date = now()
  FROM brand_target t
 WHERE t.id = o.id AND (o.original_brand_normalized IS DISTINCT FROM t.brand OR o.original_supplier_name IS DISTINCT FROM t.original);

-- VAG10079: unused, dropped (owner, 10 Dec 2026). Children backed up, row archived, then removed (children cascade).
CREATE TABLE IF NOT EXISTS catalogue_backup.vag10079_2026_12_10 AS
  SELECT 'oitm' AS tbl, to_jsonb(o) - 'search_vector' AS row FROM public.oitm o WHERE o.item_code = 'VAG10079'
  UNION ALL SELECT 'oitm_cross_reference', to_jsonb(x) FROM public.oitm_cross_reference x JOIN public.oitm o ON o.id = x.oitm_id WHERE o.item_code = 'VAG10079'
  UNION ALL SELECT 'oitm_specification', to_jsonb(x) FROM public.oitm_specification x JOIN public.oitm o ON o.id = x.oitm_id WHERE o.item_code = 'VAG10079'
  UNION ALL SELECT 'oitm_article_criteria', to_jsonb(x) FROM public.oitm_article_criteria x JOIN public.oitm o ON o.id = x.oitm_id WHERE o.item_code = 'VAG10079'
  UNION ALL SELECT 'oitm_category', to_jsonb(x) FROM public.oitm_category x JOIN public.oitm o ON o.id = x.oitm_id WHERE o.item_code = 'VAG10079'
  UNION ALL SELECT 'oitm_compatible_vehicle', to_jsonb(x) FROM public.oitm_compatible_vehicle x JOIN public.oitm o ON o.id = x.oitm_id WHERE o.item_code = 'VAG10079'
  UNION ALL SELECT 'oitm_extracted_oems', to_jsonb(x) FROM public.oitm_extracted_oems x JOIN public.oitm o ON o.id = x.oitm_id WHERE o.item_code = 'VAG10079'
  UNION ALL SELECT 'oitm_factory_codes', to_jsonb(x) FROM public.oitm_factory_codes x JOIN public.oitm o ON o.id = x.oitm_id WHERE o.item_code = 'VAG10079'
  UNION ALL SELECT 'oitm_image', to_jsonb(x) FROM public.oitm_image x JOIN public.oitm o ON o.id = x.oitm_id WHERE o.item_code = 'VAG10079'
  UNION ALL SELECT 'oitm_related_parts', to_jsonb(x) FROM public.oitm_related_parts x JOIN public.oitm o ON o.id IN (x.oitm_id, x.related_oitm_id) WHERE o.item_code = 'VAG10079';

insert into public.oitm_ghost_archive ("id", "tecdoc_article_id", "article_number", "name", "supplier_name", "supplier_id", "canonical_oem_number", "ean_barcode", "weight_kg", "specs_json", "spec_count", "last_enriched_date", "create_date", "write_date", "source", "batch_id", "lookup_status", "compatible_vehicles_count", "categories_count", "item_code", "stock_on_hand", "group_id_17vin", "epc_id_17vin", "current_oem_17vin", "oem_lookup_status", "image_url", "match_candidates", "article_criteria", "febi_article_id", "febi_article_no", "enrichment_confidence", "primary_category_id", "cleanup_status", "is_kit", "kit_component_count", "metadata_corrections", "pass_3_verified_at", "pass_3_enriched_at", "pass_3_verification_status", "pass_3_id_corrected", "pass_3_verification_coverage", "product_slug", "seo_meta_description", "search_vector", "pass_4_processed_at", "pass_4_codes_found", "pass_4_candidates_tried", "pass_4_new_specs_added", "sell_price_tzs", "price_last_updated", "part_group", "part_component", "part_group_confidence", "original_supplier_name", "original_brand_normalized", "supplier_truth_updated_at", "not_sellable_reason", "related_parts") select "id", "tecdoc_article_id", "article_number", "name", "supplier_name", "supplier_id", "canonical_oem_number", "ean_barcode", "weight_kg", "specs_json", "spec_count", "last_enriched_date", "create_date", "write_date", "source", "batch_id", "lookup_status", "compatible_vehicles_count", "categories_count", "item_code", "stock_on_hand", "group_id_17vin", "epc_id_17vin", "current_oem_17vin", "oem_lookup_status", "image_url", "match_candidates", "article_criteria", "febi_article_id", "febi_article_no", "enrichment_confidence", "primary_category_id", "cleanup_status", "is_kit", "kit_component_count", "metadata_corrections", "pass_3_verified_at", "pass_3_enriched_at", "pass_3_verification_status", "pass_3_id_corrected", "pass_3_verification_coverage", "product_slug", "seo_meta_description", "search_vector", "pass_4_processed_at", "pass_4_codes_found", "pass_4_candidates_tried", "pass_4_new_specs_added", "sell_price_tzs", "price_last_updated", "part_group", "part_component", "part_group_confidence", "original_supplier_name", "original_brand_normalized", "supplier_truth_updated_at", "not_sellable_reason", "related_parts" from public.oitm where id = (select id from public.oitm where item_code = 'VAG10079');

INSERT INTO public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  SELECT o.id, 'item_detail_2026_12_10', 'retire_unused_item', 'oitm', to_jsonb(o) - 'search_vector', NULL,
         jsonb_build_object('item_code', o.item_code, 'reason', 'unused item, dropped by the owner; deactivate in SAP by hand')
    FROM public.oitm o WHERE o.item_code = 'VAG10079';

DELETE FROM public.oitm_related_parts WHERE oitm_id IN (SELECT id FROM public.oitm WHERE item_code = 'VAG10079')
                                         OR related_oitm_id IN (SELECT id FROM public.oitm WHERE item_code = 'VAG10079');
DELETE FROM public.oitm_cross_reference WHERE oitm_id IN (SELECT id FROM public.oitm WHERE item_code = 'VAG10079');
DELETE FROM public.oitm WHERE item_code = 'VAG10079';

COMMIT;

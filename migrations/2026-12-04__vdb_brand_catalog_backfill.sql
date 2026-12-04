-- vdb_brand_catalog_backfill: the record of the one-time backfill of VIKA, DPA and Borsehung items from their brand
-- catalogue pages (the Tantivy scrape in public.neon_tantivy_scraped). APPLIED ONCE to Parts_Catalog on 2026-12-04.
-- DO NOT RUN AGAIN: it reads the review tables in schema vdb_backfill, made by load.py, and creates its backup
-- tables there (re-running fails on "relation already exists" and changes nothing).
--
-- Scope: items matched to the brand page on brand + article number only (never OEM numbers) that have no TecDoc
-- article of their own, so their details were borrowed from a donor part or were missing (492 oitm rows).
-- What it does, in one transaction:
--   * names from the brand page (126) and canonical OEM numbers fixed or filled (331 + VAG15840 below);
--   * brand OEM numbers (oitm_cross_reference 'oem') and aftermarket numbers ('iam_equivalent'), and the OEM
--     numbers into oitm_extracted_oems (extracted_by 'vdb_brand_catalog');
--   * vehicles from the brand's list (fitment_source 'brand_catalog'); borrowed links to makes the part cannot fit
--     removed (vdb_backfill.vehicle_remove); other borrowed links the brand does not list relabelled
--     'borrowed_not_in_brand';
--   * brand specifications added; brand value replaces ours where agreed (vdb_backfill.spec_brand_wins);
--   * 47 duplicate oitm rows with no item code merged into the item's row, archived to oitm_ghost_archive and
--     deleted; the 16 invoice lines that pointed at them matched to the existing item.
-- Pictures are NOT changed: the brand pictures cannot be linked to (their storage refuses other sites).
-- Undo: every changed or deleted row is in vdb_backfill.bak_*; header changes are logged in
-- oitm_cleanup_audit with pass_name = 'vdb_backfill'.

BEGIN;

create table vdb_backfill.vehicle_remove as
  select r.oitm_id, r.vehicle_tecdoc_id, r.item_code, mk.name as make
    from vdb_backfill.fitment_review r
    join public.tecdoc_vehicle v on v.tecdoc_id = r.vehicle_tecdoc_id
    join public.tecdoc_vehicle_model vm on vm.id = v.model_id
    join public.tecdoc_manufacturer mk on mk.id = vm.manufacturer_id
   where r.brand_status = 'not_listed_by_brand'
     and (r.item_code, upper(mk.name)) in (('BM13081','MERCEDES-BENZ'),('VAG15774','MERCEDES-BENZ'),('BM13091','FORD'),
                                          ('VAG15761','AUDI'),('VAG15761','BMW'),('VAG15761','FORD'));

create table vdb_backfill.spec_brand_wins as
  select distinct oitm_id, lower(regexp_replace(spec_key, '\s*[\[(].*$', '')) as key_norm, item_code, spec_key
    from vdb_backfill.spec_review
   where oitm_id is not null and (status = 'more_specific' or (status = 'conflict' and (lower(spec_key) = 'paired article number'
      or (item_code, spec_key) in (('BM13103','Fitting Position'),('MB101545','Fitting Position'),('MB101546','Fitting Position'),
          ('VAG15816','Fitting Position'),('VAG15818','Fitting Position'),('VAG15801','Fitting Position'),
          ('BM13177','Control/Trailing Arm Type'),('VAG15834','Alternator Charging Current [A]'),('BM13032','Length [mm]'),
          ('VAG15609','Shock Absorber Design'),('VAG15609','Shock Absorber Type'),('MB101627','Shock Absorber Design')))));

create table vdb_backfill.bak_oitm as select * from public.oitm where id in (select oitm_id from vdb_backfill.item_match where in_scope and oitm_id is not null) or id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire') or id in (select kept_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

create table vdb_backfill.bak_vehicle as select cv.* from public.oitm_compatible_vehicle cv
         join vdb_backfill.fitment_review r on r.oitm_id = cv.oitm_id and r.vehicle_tecdoc_id = cv.vehicle_id
        where r.brand_status = 'not_listed_by_brand';

create table vdb_backfill.bak_specification as select s.* from public.oitm_specification s
         join vdb_backfill.spec_brand_wins w on w.oitm_id = s.oitm_id and lower(regexp_replace(s.attr_key, '\s*[\[(].*$', '')) = w.key_norm;

create table vdb_backfill.bak_article_criteria as select c.* from public.oitm_article_criteria c
         join vdb_backfill.spec_brand_wins w on w.oitm_id = c.oitm_id and lower(regexp_replace(c.criteria_name, '\s*[\[(].*$', '')) = w.key_norm;

create table vdb_backfill.bak_doc_lines as select l.* from public.staging_document_line l
         join vdb_backfill.doc_line_repoint d on d.line_id = l."Id" where d.action like 'match to existing%';

create table vdb_backfill.bak_orphan_oitm_cross_reference as select * from public.oitm_cross_reference where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

create table vdb_backfill.bak_orphan_oitm_compatible_vehicle as select * from public.oitm_compatible_vehicle where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

create table vdb_backfill.bak_orphan_oitm_article_criteria as select * from public.oitm_article_criteria where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

create table vdb_backfill.bak_orphan_oitm_specification as select * from public.oitm_specification where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

create table vdb_backfill.bak_orphan_oitm_category as select * from public.oitm_category where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

create table vdb_backfill.bak_orphan_oitm_extracted_oems as select * from public.oitm_extracted_oems where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

create table vdb_backfill.bak_orphan_oitm_factory_codes as select * from public.oitm_factory_codes where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

create table vdb_backfill.bak_orphan_oitm_related_parts as select * from public.oitm_related_parts where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire') or related_oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

insert into public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  select f.oitm_id, 'vdb_backfill', 'name_from_brand', 'oitm', jsonb_build_object('name', f.current_name), jsonb_build_object('name', f.brand_name),
         jsonb_build_object('item_code', f.item_code, 'name_status', f.name_status)
    from vdb_backfill.oitm_fix f where f.name_status in ('current_empty','different') and f.brand_name is not null;

update public.oitm o set name = f.brand_name, write_date = now()
    from vdb_backfill.oitm_fix f where f.oitm_id = o.id and f.name_status in ('current_empty','different') and f.brand_name is not null;

insert into public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  select f.oitm_id, 'vdb_backfill', 'canonical_oem', 'oitm', jsonb_build_object('canonical_oem_number', f.current_canonical_oem),
         jsonb_build_object('canonical_oem_number', f.proposed_canonical_oem), jsonb_build_object('item_code', f.item_code, 'status', f.canonical_oem_status)
    from vdb_backfill.oitm_fix f where f.proposed_canonical_oem is not null;

update public.oitm o set canonical_oem_number = f.proposed_canonical_oem, write_date = now()
    from vdb_backfill.oitm_fix f where f.oitm_id = o.id and f.proposed_canonical_oem is not null;

insert into public.oitm_cross_reference (oitm_id, oem_number, oem_number_normalized, manufacturer_name, manufacturer_id, source, created_at,
          reference_type, source_provider, provenance_tier, source_article_id, source_article_number, source_supplier_id, verification_status,
          verification_method, verified_at)
  select distinct on (m.kept_oitm_id, x.oem_number_normalized) m.kept_oitm_id, x.oem_number, x.oem_number_normalized, x.manufacturer_name,
         x.manufacturer_id, x.source, x.created_at, x.reference_type, x.source_provider, x.provenance_tier, x.source_article_id,
         x.source_article_number, x.source_supplier_id, x.verification_status, x.verification_method, x.verified_at
    from vdb_backfill.orphan_merge m join public.oitm_cross_reference x on x.oitm_id = m.orphan_oitm_id
   where m.action = 'merge_then_retire'
     and not exists (select 1 from public.oitm_cross_reference k where k.oitm_id = m.kept_oitm_id and k.oem_number_normalized = x.oem_number_normalized)
   order by m.kept_oitm_id, x.oem_number_normalized, x.id;

insert into public.oitm_compatible_vehicle (oitm_id, vehicle_id, model_id, fitment_source)
  select distinct on (m.kept_oitm_id, v.vehicle_id) m.kept_oitm_id, v.vehicle_id, v.model_id, v.fitment_source
    from vdb_backfill.orphan_merge m join public.oitm_compatible_vehicle v on v.oitm_id = m.orphan_oitm_id
   where m.action = 'merge_then_retire'
     and not exists (select 1 from public.oitm_compatible_vehicle k where k.oitm_id = m.kept_oitm_id and k.vehicle_id = v.vehicle_id)
   order by m.kept_oitm_id, v.vehicle_id, v.id;

insert into public.oitm_article_criteria (oitm_id, febi_article_id, febi_article_no, criteria_name, criteria_value, source, created_at,
          conflict_info, supplier_used, criteria_type)
  select m.kept_oitm_id, c.febi_article_id, c.febi_article_no, c.criteria_name, c.criteria_value, c.source, c.created_at, c.conflict_info,
         c.supplier_used, c.criteria_type
    from vdb_backfill.orphan_merge m join public.oitm_article_criteria c on c.oitm_id = m.orphan_oitm_id
   where m.action = 'merge_then_retire'
     and not exists (select 1 from public.oitm_article_criteria k where k.oitm_id = m.kept_oitm_id and k.criteria_name = c.criteria_name);

update public.oitm_factory_codes f set oitm_id = m.kept_oitm_id
    from vdb_backfill.orphan_merge m
   where m.action = 'merge_then_retire' and f.oitm_id = m.orphan_oitm_id
     and not exists (select 1 from public.oitm_factory_codes k where k.oitm_id = m.kept_oitm_id and k.code = f.code and k.code_type is not distinct from f.code_type)
     and f.id = (select min(f2.id) from public.oitm_factory_codes f2 join vdb_backfill.orphan_merge m2 on m2.orphan_oitm_id = f2.oitm_id
                  where m2.action = 'merge_then_retire' and m2.kept_oitm_id = m.kept_oitm_id
                    and f2.code = f.code and f2.code_type is not distinct from f.code_type);

insert into public.oitm_cross_reference (oitm_id, oem_number, oem_number_normalized, manufacturer_name, source, created_at, reference_type,
          source_provider, source_article_number, source_supplier_id)
  select distinct on (r.oitm_id, r.oem_number_normalized) r.oitm_id, r.oem_number, r.oem_number_normalized, r.manufacturer_name, r.source, now(),
         r.reference_type, case when m.brand = 'BORSEHUNG' then 'parts.borsehung.de' else 'catalogue.vikadpa.com' end, m.scraped_article, case m.brand when 'VIKA' then 4346 when 'DPA' then 4353 when 'BORSEHUNG' then 4815 end
    from vdb_backfill.oem_ref r join vdb_backfill.item_match m on m.item_code = r.item_code
   where r.oitm_id is not null and r.action in ('add','add_aftermarket')
     and not exists (select 1 from public.oitm_cross_reference k where k.oitm_id = r.oitm_id
                       and regexp_replace(upper(coalesce(k.oem_number_normalized,'')), '[^A-Z0-9]', '', 'g') in (r.oem_number_normalized, 'A' || r.oem_number_normalized))
   order by r.oitm_id, r.oem_number_normalized;

insert into public.oitm_extracted_oems (oitm_id, position, raw_token, normalized, classification, llm_confidence, llm_reasoning,
          suspected_manufacturer, extracted_by, extracted_at, promoted_to_xref, promoted_at)
  select r.oitm_id,
         coalesce((select max(position) from public.oitm_extracted_oems e where e.oitm_id = r.oitm_id), 0)
           + row_number() over (partition by r.oitm_id order by r.in_sap_oe_numbers desc, r.oem_number),
         r.oem_number, r.oem_number_normalized, 'oem', 95, 'OE number listed on the brand catalogue page (Tantivy scrape)',
         r.manufacturer_name, 'vdb_brand_catalog', now(), true, now()
    from (select distinct on (oitm_id, oem_number_normalized) * from vdb_backfill.oem_ref
           where oitm_id is not null and reference_type = 'oem' order by oitm_id, oem_number_normalized) r
   where not exists (select 1 from public.oitm_extracted_oems e where e.oitm_id = r.oitm_id
                       and ltrim(regexp_replace(upper(coalesce(e.normalized,'')), '[^A-Z0-9]', '', 'g'), 'A') = ltrim(r.oem_number_normalized, 'A'));

delete from public.oitm_compatible_vehicle cv using vdb_backfill.vehicle_remove x
   where cv.oitm_id = x.oitm_id and cv.vehicle_id = x.vehicle_tecdoc_id and cv.fitment_source = 'borrowed';

update public.oitm_compatible_vehicle cv set fitment_source = 'borrowed_not_in_brand'
    from vdb_backfill.fitment_review r
   where r.oitm_id = cv.oitm_id and r.vehicle_tecdoc_id = cv.vehicle_id and r.brand_status = 'not_listed_by_brand'
     and cv.fitment_source = 'borrowed';

insert into public.oitm_compatible_vehicle (oitm_id, vehicle_id, model_id, fitment_source)
  select distinct on (v.oitm_id, v.vehicle_tecdoc_id) v.oitm_id, v.vehicle_tecdoc_id, vm.tecdoc_id, 'brand_catalog'
    from vdb_backfill.vehicle_map v join public.tecdoc_vehicle_model vm on vm.id = v.tecdoc_model_id
   where v.oitm_id is not null and v.match_level = 'vehicle'
     and not exists (select 1 from public.oitm_compatible_vehicle k where k.oitm_id = v.oitm_id and k.vehicle_id = v.vehicle_tecdoc_id)
   order by v.oitm_id, v.vehicle_tecdoc_id;

delete from public.oitm_specification s using vdb_backfill.spec_brand_wins w
   where w.oitm_id = s.oitm_id and lower(regexp_replace(s.attr_key, '\s*[\[(].*$', '')) = w.key_norm;

delete from public.oitm_article_criteria c using vdb_backfill.spec_brand_wins w
   where w.oitm_id = c.oitm_id and lower(regexp_replace(c.criteria_name, '\s*[\[(].*$', '')) = w.key_norm;

create table vdb_backfill.spec_apply as
  select r.oitm_id, r.item_code, r.spec_key, r.brand_value, m.brand,
         btrim(regexp_replace(r.spec_key, '\s*[\[(]([^\])]+)[\])]\s*$', '')) as attr_key,
         coalesce(substring(r.spec_key from '[\[(]([^\])]+)[\])]\s*$'), '') as attr_unit,
         case when r.spec_key ~ '\[' then 'measurement'
              when r.spec_key ~* '(fitting position|position)' then 'fitment'
              when r.spec_key ~* '(article number|oe number|reference)' then 'reference'
              else 'categorical' end as criteria_type,
         row_number() over (partition by r.oitm_id order by r.spec_key, r.brand_value) as rn
    from vdb_backfill.spec_review r join vdb_backfill.item_match m on m.item_code = r.item_code
   where r.oitm_id is not null
     and (r.status = 'add' or exists (select 1 from vdb_backfill.spec_brand_wins w where w.oitm_id = r.oitm_id and w.key_norm = lower(regexp_replace(r.spec_key, '\s*[\[(].*$', ''))));

insert into public.oitm_specification (oitm_id, attr_type, attr_key, attr_value, attr_unit, sort_order, criteria_type)
  select a.oitm_id, case a.criteria_type when 'measurement' then 'Dimension' when 'fitment' then 'Fitting' else 'General' end,
         a.attr_key, a.brand_value, a.attr_unit,
         coalesce((select max(sort_order) from public.oitm_specification s where s.oitm_id = a.oitm_id), -1) + a.rn, a.criteria_type
    from vdb_backfill.spec_apply a;

insert into public.oitm_article_criteria (oitm_id, criteria_name, criteria_value, source, created_at, supplier_used, criteria_type)
  select a.oitm_id, a.spec_key, a.brand_value, case when a.brand = 'BORSEHUNG' then 'borsehung_scrape' else 'vikadpa_scrape' end, now(),
         case a.brand when 'VIKA' then 4346 when 'DPA' then 4353 when 'BORSEHUNG' then 4815 end, a.criteria_type
    from vdb_backfill.spec_apply a;

update public.staging_document_line l set
         "ReviewStatus" = 'matched', "MatchStrategy" = 'tier2_article', "MatchedItemCode" = d.existing_item_code,
         "MatchedOitmId" = null, "NeonOitmId" = null, "EnrichmentOitmId" = null, "EnrichmentSource" = null, "EnrichmentStatus" = null,
         "EnrichmentConfirmationRequired" = false, "SuggestedDonorItemCode" = null, "SuggestedDonorOitmId" = null,
         "SuggestedDonorSupplier" = null, "BorrowedFromArticle" = null, "BorrowedFromSupplier" = null,
         "EditedAt" = now(), "EditedBy" = 'vdb_backfill'
    from vdb_backfill.doc_line_repoint d where d.line_id = l."Id" and d.action like 'match to existing%';

insert into public.oitm_ghost_archive ("id", "tecdoc_article_id", "article_number", "name", "supplier_name", "supplier_id", "canonical_oem_number", "ean_barcode", "weight_kg", "specs_json", "spec_count", "last_enriched_date", "create_date", "write_date", "source", "batch_id", "lookup_status", "compatible_vehicles_count", "categories_count", "item_code", "stock_on_hand", "group_id_17vin", "epc_id_17vin", "current_oem_17vin", "oem_lookup_status", "image_url", "match_candidates", "article_criteria", "febi_article_id", "febi_article_no", "enrichment_confidence", "primary_category_id", "cleanup_status", "is_kit", "kit_component_count", "metadata_corrections", "pass_3_verified_at", "pass_3_enriched_at", "pass_3_verification_status", "pass_3_id_corrected", "pass_3_verification_coverage", "product_slug", "seo_meta_description", "search_vector", "pass_4_processed_at", "pass_4_codes_found", "pass_4_candidates_tried", "pass_4_new_specs_added", "sell_price_tzs", "price_last_updated", "part_group", "part_component", "part_group_confidence", "original_supplier_name", "original_brand_normalized", "supplier_truth_updated_at", "not_sellable_reason", "related_parts") select "id", "tecdoc_article_id", "article_number", "name", "supplier_name", "supplier_id", "canonical_oem_number", "ean_barcode", "weight_kg", "specs_json", "spec_count", "last_enriched_date", "create_date", "write_date", "source", "batch_id", "lookup_status", "compatible_vehicles_count", "categories_count", "item_code", "stock_on_hand", "group_id_17vin", "epc_id_17vin", "current_oem_17vin", "oem_lookup_status", "image_url", "match_candidates", "article_criteria", "febi_article_id", "febi_article_no", "enrichment_confidence", "primary_category_id", "cleanup_status", "is_kit", "kit_component_count", "metadata_corrections", "pass_3_verified_at", "pass_3_enriched_at", "pass_3_verification_status", "pass_3_id_corrected", "pass_3_verification_coverage", "product_slug", "seo_meta_description", "search_vector", "pass_4_processed_at", "pass_4_codes_found", "pass_4_candidates_tried", "pass_4_new_specs_added", "sell_price_tzs", "price_last_updated", "part_group", "part_component", "part_group_confidence", "original_supplier_name", "original_brand_normalized", "supplier_truth_updated_at", "not_sellable_reason", "related_parts" from public.oitm where id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

insert into public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  select m.orphan_oitm_id, 'vdb_backfill', 'retire_duplicate', 'oitm', to_jsonb(o) - 'search_vector', null,
         jsonb_build_object('kept_oitm_id', m.kept_oitm_id, 'item_code', m.item_code, 'reason', m.reason)
    from vdb_backfill.orphan_merge m join public.oitm o on o.id = m.orphan_oitm_id where m.action = 'merge_then_retire';

delete from public.oitm_related_parts where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire') or related_oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

delete from public.oitm_cross_reference where oitm_id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

delete from public.oitm where id in (select orphan_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

update public.oitm o set
         compatible_vehicles_count = (select count(*) from public.oitm_compatible_vehicle v where v.oitm_id = o.id),
         spec_count = (select count(*) from public.oitm_specification s where s.oitm_id = o.id),
         last_enriched_date = now(), write_date = now()
   where o.id in (select oitm_id from vdb_backfill.item_match where in_scope and oitm_id is not null) or o.id in (select kept_oitm_id from vdb_backfill.orphan_merge where action = 'merge_then_retire');

alter table vdb_backfill.run_info add column if not exists applied_at timestamptz;

update vdb_backfill.run_info set applied_at = now();

COMMIT;

-- Follow-up run the same day: one canonical OEM still written as Python tuple text.
BEGIN;
insert into public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  select id, 'vdb_backfill', 'canonical_oem', 'oitm', jsonb_build_object('canonical_oem_number', canonical_oem_number),
         jsonb_build_object('canonical_oem_number', '1K0820859S'), jsonb_build_object('item_code', item_code, 'status', 'tuple_text')
    from public.oitm where item_code = 'VAG15840' and canonical_oem_number = '(''1K0820859S'', None)';
update public.oitm set canonical_oem_number = '1K0820859S', write_date = now()
 where item_code = 'VAG15840' and canonical_oem_number = '(''1K0820859S'', None)';
COMMIT;

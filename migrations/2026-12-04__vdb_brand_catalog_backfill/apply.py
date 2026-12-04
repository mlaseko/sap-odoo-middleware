"""Apply the VIKA / DPA / Borsehung brand-catalogue backfill from vdb_backfill.* — ONE transaction.

Decisions (agreed in chat, 2026-12-04):
  * match on brand + article number only
  * names: brand part name replaces empty (88) and different (38) names
  * canonical OEM: fix tuple-text values, fill empty ones from the brand OEM list SAP also carries
  * OEM refs: add brand OEMs (reference_type oem) and aftermarket numbers (iam_equivalent)
  * oitm_extracted_oems: add brand OEMs an item does not already show
  * vehicles: add brand vehicles (fitment_source brand_catalog); remove group B (wrong make, no evidence);
              flag every other borrowed link the brand does not list (fitment_source borrowed_not_in_brand)
  * specs: add brand specs where missing; brand wins on paired article numbers, 13 real disagreements and
           2 more-specific fitting positions; ours kept where the brand's data is wrong or only spelled differently
  * leftover oitm rows (no item code, same TecDoc article as the active item's row): copy missing refs /
           vehicles / criteria / factory codes to the active row, archive to oitm_ghost_archive, delete
  * open document lines that pointed at leftover rows: matched to the existing item (tier2_article)
  * no oitm rows are created
Every changed or deleted row is copied to vdb_backfill.bak_* first.
"""
import sys, os, json
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from q import q, qtx

S = "vdb_backfill"
SCOPE = f"(select oitm_id from {S}.item_match where in_scope and oitm_id is not null)"
MERGE = f"(select orphan_oitm_id from {S}.orphan_merge where action = 'merge_then_retire')"
KEPT = f"(select kept_oitm_id from {S}.orphan_merge where action = 'merge_then_retire')"
KEYN = lambda col: f"lower(regexp_replace({col}, '\\s*[\\[(].*$', ''))"
NORM = lambda col: f"regexp_replace(upper(coalesce({col},'')), '[^A-Z0-9]', '', 'g')"
SUP_ID = "case m.brand when 'VIKA' then 4346 when 'DPA' then 4353 when 'BORSEHUNG' then 4815 end"
SRC_PROVIDER = "case when m.brand = 'BORSEHUNG' then 'parts.borsehung.de' else 'catalogue.vikadpa.com' end"

ghost_cols = [r["column_name"] for r in q("select column_name from information_schema.columns where table_schema='public' and table_name='oitm_ghost_archive' order by ordinal_position")["rows"]]
GC = ", ".join(f'"{c}"' for c in ghost_cols)

st = []
add = lambda sql: st.append((sql, None))

# ---------------------------------------------------------------- decisions
add(f"""create table {S}.vehicle_remove as
  select r.oitm_id, r.vehicle_tecdoc_id, r.item_code, mk.name as make
    from {S}.fitment_review r
    join public.tecdoc_vehicle v on v.tecdoc_id = r.vehicle_tecdoc_id
    join public.tecdoc_vehicle_model vm on vm.id = v.model_id
    join public.tecdoc_manufacturer mk on mk.id = vm.manufacturer_id
   where r.brand_status = 'not_listed_by_brand'
     and (r.item_code, upper(mk.name)) in (('BM13081','MERCEDES-BENZ'),('VAG15774','MERCEDES-BENZ'),('BM13091','FORD'),
                                          ('VAG15761','AUDI'),('VAG15761','BMW'),('VAG15761','FORD'))""")
add(f"""create table {S}.spec_brand_wins as
  select distinct oitm_id, {KEYN('spec_key')} as key_norm, item_code, spec_key
    from {S}.spec_review
   where oitm_id is not null and (status = 'more_specific' or (status = 'conflict' and (lower(spec_key) = 'paired article number'
      or (item_code, spec_key) in (('BM13103','Fitting Position'),('MB101545','Fitting Position'),('MB101546','Fitting Position'),
          ('VAG15816','Fitting Position'),('VAG15818','Fitting Position'),('VAG15801','Fitting Position'),
          ('BM13177','Control/Trailing Arm Type'),('VAG15834','Alternator Charging Current [A]'),('BM13032','Length [mm]'),
          ('VAG15609','Shock Absorber Design'),('VAG15609','Shock Absorber Type'),('MB101627','Shock Absorber Design')))))""")

# ---------------------------------------------------------------- backups
add(f"create table {S}.bak_oitm as select * from public.oitm where id in {SCOPE} or id in {MERGE} or id in {KEPT}")
add(f"""create table {S}.bak_vehicle as select cv.* from public.oitm_compatible_vehicle cv
         join {S}.fitment_review r on r.oitm_id = cv.oitm_id and r.vehicle_tecdoc_id = cv.vehicle_id
        where r.brand_status = 'not_listed_by_brand'""")
add(f"""create table {S}.bak_specification as select s.* from public.oitm_specification s
         join {S}.spec_brand_wins w on w.oitm_id = s.oitm_id and {KEYN('s.attr_key')} = w.key_norm""")
add(f"""create table {S}.bak_article_criteria as select c.* from public.oitm_article_criteria c
         join {S}.spec_brand_wins w on w.oitm_id = c.oitm_id and {KEYN('c.criteria_name')} = w.key_norm""")
add(f"""create table {S}.bak_doc_lines as select l.* from public.staging_document_line l
         join {S}.doc_line_repoint d on d.line_id = l."Id" where d.action like 'match to existing%'""")
for t in ["oitm_cross_reference", "oitm_compatible_vehicle", "oitm_article_criteria", "oitm_specification", "oitm_category",
          "oitm_extracted_oems", "oitm_factory_codes"]:
    add(f"create table {S}.bak_orphan_{t} as select * from public.{t} where oitm_id in {MERGE}")
add(f"create table {S}.bak_orphan_oitm_related_parts as select * from public.oitm_related_parts where oitm_id in {MERGE} or related_oitm_id in {MERGE}")

# ---------------------------------------------------------------- header fields (audited)
add(f"""insert into public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  select f.oitm_id, 'vdb_backfill', 'name_from_brand', 'oitm', jsonb_build_object('name', f.current_name), jsonb_build_object('name', f.brand_name),
         jsonb_build_object('item_code', f.item_code, 'name_status', f.name_status)
    from {S}.oitm_fix f where f.name_status in ('current_empty','different') and f.brand_name is not null""")
add(f"""update public.oitm o set name = f.brand_name, write_date = now()
    from {S}.oitm_fix f where f.oitm_id = o.id and f.name_status in ('current_empty','different') and f.brand_name is not null""")
add(f"""insert into public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  select f.oitm_id, 'vdb_backfill', 'canonical_oem', 'oitm', jsonb_build_object('canonical_oem_number', f.current_canonical_oem),
         jsonb_build_object('canonical_oem_number', f.proposed_canonical_oem), jsonb_build_object('item_code', f.item_code, 'status', f.canonical_oem_status)
    from {S}.oitm_fix f where f.proposed_canonical_oem is not null""")
add(f"""update public.oitm o set canonical_oem_number = f.proposed_canonical_oem, write_date = now()
    from {S}.oitm_fix f where f.oitm_id = o.id and f.proposed_canonical_oem is not null""")

# ---------------------------------------------------------------- leftover rows: copy what the active row lacks
add(f"""insert into public.oitm_cross_reference (oitm_id, oem_number, oem_number_normalized, manufacturer_name, manufacturer_id, source, created_at,
          reference_type, source_provider, provenance_tier, source_article_id, source_article_number, source_supplier_id, verification_status,
          verification_method, verified_at)
  select distinct on (m.kept_oitm_id, x.oem_number_normalized) m.kept_oitm_id, x.oem_number, x.oem_number_normalized, x.manufacturer_name,
         x.manufacturer_id, x.source, x.created_at, x.reference_type, x.source_provider, x.provenance_tier, x.source_article_id,
         x.source_article_number, x.source_supplier_id, x.verification_status, x.verification_method, x.verified_at
    from {S}.orphan_merge m join public.oitm_cross_reference x on x.oitm_id = m.orphan_oitm_id
   where m.action = 'merge_then_retire'
     and not exists (select 1 from public.oitm_cross_reference k where k.oitm_id = m.kept_oitm_id and k.oem_number_normalized = x.oem_number_normalized)
   order by m.kept_oitm_id, x.oem_number_normalized, x.id""")
add(f"""insert into public.oitm_compatible_vehicle (oitm_id, vehicle_id, model_id, fitment_source)
  select distinct on (m.kept_oitm_id, v.vehicle_id) m.kept_oitm_id, v.vehicle_id, v.model_id, v.fitment_source
    from {S}.orphan_merge m join public.oitm_compatible_vehicle v on v.oitm_id = m.orphan_oitm_id
   where m.action = 'merge_then_retire'
     and not exists (select 1 from public.oitm_compatible_vehicle k where k.oitm_id = m.kept_oitm_id and k.vehicle_id = v.vehicle_id)
   order by m.kept_oitm_id, v.vehicle_id, v.id""")
add(f"""insert into public.oitm_article_criteria (oitm_id, febi_article_id, febi_article_no, criteria_name, criteria_value, source, created_at,
          conflict_info, supplier_used, criteria_type)
  select m.kept_oitm_id, c.febi_article_id, c.febi_article_no, c.criteria_name, c.criteria_value, c.source, c.created_at, c.conflict_info,
         c.supplier_used, c.criteria_type
    from {S}.orphan_merge m join public.oitm_article_criteria c on c.oitm_id = m.orphan_oitm_id
   where m.action = 'merge_then_retire'
     and not exists (select 1 from public.oitm_article_criteria k where k.oitm_id = m.kept_oitm_id and k.criteria_name = c.criteria_name)""")
add(f"""update public.oitm_factory_codes f set oitm_id = m.kept_oitm_id
    from {S}.orphan_merge m
   where m.action = 'merge_then_retire' and f.oitm_id = m.orphan_oitm_id
     and not exists (select 1 from public.oitm_factory_codes k where k.oitm_id = m.kept_oitm_id and k.code = f.code and k.code_type is not distinct from f.code_type)
     and f.id = (select min(f2.id) from public.oitm_factory_codes f2 join {S}.orphan_merge m2 on m2.orphan_oitm_id = f2.oitm_id
                  where m2.action = 'merge_then_retire' and m2.kept_oitm_id = m.kept_oitm_id
                    and f2.code = f.code and f2.code_type is not distinct from f.code_type)""")

# ---------------------------------------------------------------- brand OEM + aftermarket references
add(f"""insert into public.oitm_cross_reference (oitm_id, oem_number, oem_number_normalized, manufacturer_name, source, created_at, reference_type,
          source_provider, source_article_number, source_supplier_id)
  select distinct on (r.oitm_id, r.oem_number_normalized) r.oitm_id, r.oem_number, r.oem_number_normalized, r.manufacturer_name, r.source, now(),
         r.reference_type, {SRC_PROVIDER}, m.scraped_article, {SUP_ID}
    from {S}.oem_ref r join {S}.item_match m on m.item_code = r.item_code
   where r.oitm_id is not null and r.action in ('add','add_aftermarket')
     and not exists (select 1 from public.oitm_cross_reference k where k.oitm_id = r.oitm_id
                       and {NORM('k.oem_number_normalized')} in (r.oem_number_normalized, 'A' || r.oem_number_normalized))
   order by r.oitm_id, r.oem_number_normalized""")

# ---------------------------------------------------------------- OEM numbers on item rows (oitm_extracted_oems)
add(f"""insert into public.oitm_extracted_oems (oitm_id, position, raw_token, normalized, classification, llm_confidence, llm_reasoning,
          suspected_manufacturer, extracted_by, extracted_at, promoted_to_xref, promoted_at)
  select r.oitm_id,
         coalesce((select max(position) from public.oitm_extracted_oems e where e.oitm_id = r.oitm_id), 0)
           + row_number() over (partition by r.oitm_id order by r.in_sap_oe_numbers desc, r.oem_number),
         r.oem_number, r.oem_number_normalized, 'oem', 95, 'OE number listed on the brand catalogue page (Tantivy scrape)',
         r.manufacturer_name, 'vdb_brand_catalog', now(), true, now()
    from (select distinct on (oitm_id, oem_number_normalized) * from {S}.oem_ref
           where oitm_id is not null and reference_type = 'oem' order by oitm_id, oem_number_normalized) r
   where not exists (select 1 from public.oitm_extracted_oems e where e.oitm_id = r.oitm_id
                       and ltrim({NORM('e.normalized')}, 'A') = ltrim(r.oem_number_normalized, 'A'))""")

# ---------------------------------------------------------------- vehicles
add(f"""delete from public.oitm_compatible_vehicle cv using {S}.vehicle_remove x
   where cv.oitm_id = x.oitm_id and cv.vehicle_id = x.vehicle_tecdoc_id and cv.fitment_source = 'borrowed'""")
add(f"""update public.oitm_compatible_vehicle cv set fitment_source = 'borrowed_not_in_brand'
    from {S}.fitment_review r
   where r.oitm_id = cv.oitm_id and r.vehicle_tecdoc_id = cv.vehicle_id and r.brand_status = 'not_listed_by_brand'
     and cv.fitment_source = 'borrowed'""")
add(f"""insert into public.oitm_compatible_vehicle (oitm_id, vehicle_id, model_id, fitment_source)
  select distinct on (v.oitm_id, v.vehicle_tecdoc_id) v.oitm_id, v.vehicle_tecdoc_id, vm.tecdoc_id, 'brand_catalog'
    from {S}.vehicle_map v join public.tecdoc_vehicle_model vm on vm.id = v.tecdoc_model_id
   where v.oitm_id is not null and v.match_level = 'vehicle'
     and not exists (select 1 from public.oitm_compatible_vehicle k where k.oitm_id = v.oitm_id and k.vehicle_id = v.vehicle_tecdoc_id)
   order by v.oitm_id, v.vehicle_tecdoc_id""")

# ---------------------------------------------------------------- specs
add(f"""delete from public.oitm_specification s using {S}.spec_brand_wins w
   where w.oitm_id = s.oitm_id and {KEYN('s.attr_key')} = w.key_norm""")
add(f"""delete from public.oitm_article_criteria c using {S}.spec_brand_wins w
   where w.oitm_id = c.oitm_id and {KEYN('c.criteria_name')} = w.key_norm""")
add(f"""create table {S}.spec_apply as
  select r.oitm_id, r.item_code, r.spec_key, r.brand_value, m.brand,
         btrim(regexp_replace(r.spec_key, '\\s*[\\[(]([^\\])]+)[\\])]\\s*$', '')) as attr_key,
         coalesce(substring(r.spec_key from '[\\[(]([^\\])]+)[\\])]\\s*$'), '') as attr_unit,
         case when r.spec_key ~ '\\[' then 'measurement'
              when r.spec_key ~* '(fitting position|position)' then 'fitment'
              when r.spec_key ~* '(article number|oe number|reference)' then 'reference'
              else 'categorical' end as criteria_type,
         row_number() over (partition by r.oitm_id order by r.spec_key, r.brand_value) as rn
    from {S}.spec_review r join {S}.item_match m on m.item_code = r.item_code
   where r.oitm_id is not null
     and (r.status = 'add' or exists (select 1 from {S}.spec_brand_wins w where w.oitm_id = r.oitm_id and w.key_norm = {KEYN('r.spec_key')}))""")
add(f"""insert into public.oitm_specification (oitm_id, attr_type, attr_key, attr_value, attr_unit, sort_order, criteria_type)
  select a.oitm_id, case a.criteria_type when 'measurement' then 'Dimension' when 'fitment' then 'Fitting' else 'General' end,
         a.attr_key, a.brand_value, a.attr_unit,
         coalesce((select max(sort_order) from public.oitm_specification s where s.oitm_id = a.oitm_id), -1) + a.rn, a.criteria_type
    from {S}.spec_apply a""")
add(f"""insert into public.oitm_article_criteria (oitm_id, criteria_name, criteria_value, source, created_at, supplier_used, criteria_type)
  select a.oitm_id, a.spec_key, a.brand_value, case when a.brand = 'BORSEHUNG' then 'borsehung_scrape' else 'vikadpa_scrape' end, now(),
         case a.brand when 'VIKA' then 4346 when 'DPA' then 4353 when 'BORSEHUNG' then 4815 end, a.criteria_type
    from {S}.spec_apply a""")

# ---------------------------------------------------------------- document lines: match to the existing item
add(f"""update public.staging_document_line l set
         "ReviewStatus" = 'matched', "MatchStrategy" = 'tier2_article', "MatchedItemCode" = d.existing_item_code,
         "MatchedOitmId" = null, "NeonOitmId" = null, "EnrichmentOitmId" = null, "EnrichmentSource" = null, "EnrichmentStatus" = null,
         "EnrichmentConfirmationRequired" = false, "SuggestedDonorItemCode" = null, "SuggestedDonorOitmId" = null,
         "SuggestedDonorSupplier" = null, "BorrowedFromArticle" = null, "BorrowedFromSupplier" = null,
         "EditedAt" = now(), "EditedBy" = 'vdb_backfill'
    from {S}.doc_line_repoint d where d.line_id = l."Id" and d.action like 'match to existing%'""")

# ---------------------------------------------------------------- retire leftover rows
add(f"insert into public.oitm_ghost_archive ({GC}) select {GC} from public.oitm where id in {MERGE}")
add(f"""insert into public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  select m.orphan_oitm_id, 'vdb_backfill', 'retire_duplicate', 'oitm', to_jsonb(o) - 'search_vector', null,
         jsonb_build_object('kept_oitm_id', m.kept_oitm_id, 'item_code', m.item_code, 'reason', m.reason)
    from {S}.orphan_merge m join public.oitm o on o.id = m.orphan_oitm_id where m.action = 'merge_then_retire'""")
add(f"delete from public.oitm_related_parts where oitm_id in {MERGE} or related_oitm_id in {MERGE}")
add(f"delete from public.oitm_cross_reference where oitm_id in {MERGE}")
add(f"delete from public.oitm where id in {MERGE}")   # cascades vehicles, criteria, specification, category, extracted OEMs, factory codes left

# ---------------------------------------------------------------- counts on touched rows
add(f"""update public.oitm o set
         compatible_vehicles_count = (select count(*) from public.oitm_compatible_vehicle v where v.oitm_id = o.id),
         spec_count = (select count(*) from public.oitm_specification s where s.oitm_id = o.id),
         last_enriched_date = now(), write_date = now()
   where o.id in {SCOPE} or o.id in {KEPT}""")
add(f"alter table {S}.run_info add column if not exists applied_at timestamptz")
add(f"update {S}.run_info set applied_at = now()")

if __name__ == "__main__":
    if "--print" in sys.argv:
        for s_, _ in st: print(s_.strip() + ";\n")
        sys.exit()
    if "--dry" in sys.argv: st.append(("select 1/0 as dry_run_rollback", None))
    print(len(st), "statements; running as one transaction ...")
    r = qtx(st)
    if "error" in r:
        print("ROLLED BACK:", r["detail"][:1500]); sys.exit(1)
    for (s_, _), res in zip(st, r["results"]):
        print(f"{res.get('command'):7} {str(res.get('rowCount')):>7}  {' '.join(s_.split())[:95]}")

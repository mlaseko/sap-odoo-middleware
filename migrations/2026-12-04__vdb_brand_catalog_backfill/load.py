"""Create schema vdb_backfill in Parts_Catalog and load the staging rows from data/stage/*.json.
Creates new tables only. Touches no existing table."""
import json, sys, os, datetime
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from q import q

S = "vdb_backfill"
T = {
 "item_match": ("One row per scraped VIKA/DPA/Borsehung item: how it resolves to SAP and oitm on brand + article number. "
                "in_scope = matched and the item has no TecDoc article of its own (its data was borrowed or is missing).", [
   ("item_code","text"),("brand","text"),("sap_article","text"),("scraped_article","text"),("sap_active","boolean"),
   ("sap_on_hand","numeric"),("sap_item_description","text"),("scrape_status","text"),("brand_part_name","text"),("brand_url","text"),
   ("oitm_id","integer"),("oitm_article","text"),("oitm_source","text"),("oitm_name","text"),("own_tecdoc_article","boolean"),
   ("match_status","text"),("hold_reason","text"),("in_scope","boolean"),("needs_oitm_row","boolean")]),
 "oem_ref": ("Brand-published reference numbers for in-scope items. reference_type follows oitm_cross_reference (oem / iam_equivalent). "
             "action: add (new OEM), add_aftermarket (new aftermarket number), exists (already on the item).", [
   ("item_code","text"),("oitm_id","integer"),("oem_number","text"),("oem_number_normalized","text"),("reference_type","text"),
   ("manufacturer_name","text"),("source","text"),("already_present","boolean"),("in_sap_oe_numbers","boolean"),("action","text")]),
 "vehicle_map": ("Brand vehicle lines for in-scope items mapped to TecDoc vehicles (model name + years + engine size/fuel). "
                 "vehicle_tecdoc_id is the value oitm_compatible_vehicle.vehicle_id stores.", [
   ("item_code","text"),("oitm_id","integer"),("line_no","integer"),("make","text"),("model","text"),("model_type","text"),
   ("period","text"),("engines","text"),("tecdoc_model_id","integer"),("vehicle_tecdoc_id","integer"),("match_level","text"),
   ("already_linked","boolean")]),
 "fitment_review": ("Existing fitment rows on in-scope items, checked against the brand's own vehicle list.", [
   ("item_code","text"),("oitm_id","integer"),("vehicle_tecdoc_id","integer"),("fitment_source","text"),("brand_status","text")]),
 "spec_review": ("Brand specifications (junk entries removed) against what the item holds. status: add / same / conflict / more_specific / less_specific.", [
   ("item_code","text"),("oitm_id","integer"),("spec_key","text"),("brand_value","text"),("current_values","text"),("status","text")]),
 "oitm_fix": ("Header fields on in-scope oitm rows: name against the brand's part name, and canonical OEM "
              "(tuple_text = written as a Python tuple by the /mint_item bug; empty = none).", [
   ("item_code","text"),("oitm_id","integer"),("oitm_source","text"),("current_name","text"),("brand_name","text"),("name_status","text"),
   ("current_canonical_oem","text"),("proposed_canonical_oem","text"),("canonical_oem_status","text")]),
 "orphan_merge": ("oitm rows with no item code that carry the same brand article as an active item. "
                  "merge_then_retire = copy missing refs/vehicles into the active item's row, then retire.", [
   ("orphan_oitm_id","integer"),("article_number","text"),("orphan_supplier","text"),("orphan_source","text"),
   ("orphan_tecdoc_article_id","integer"),("kept_oitm_id","integer"),("item_code","text"),("action","text"),("reason","text")]),
}

def run(sql, params=None):
    r = q(sql, "PARTSCATALOG_NEON_URL", params)
    if r is None: raise SystemExit("FAILED: " + sql[:150])
    return r

run(f"create schema if not exists {S}")
run(f"comment on schema {S} is 'Staging for the VIKA/DPA/Borsehung brand-catalogue backfill. Review only; nothing here is applied to oitm yet.'")
for t, (comment, cols) in T.items():
    run(f"drop table if exists {S}.{t}")
    run(f"create table {S}.{t} (" + ", ".join(f"{c} {ty}" for c, ty in cols) + ")")
    run(f"comment on table {S}.{t} is $c${comment}$c$")
    data = json.load(open(f"data/stage/{t}.json"))
    colspec = ", ".join(f"{c} {ty}" for c, ty in cols); names = ", ".join(c for c, _ in cols)
    for i in range(0, len(data), 4000):
        chunk = [{c: r.get(c) for c, _ in cols} for r in data[i:i+4000]]
        run(f"insert into {S}.{t} ({names}) select {names} from jsonb_to_recordset($1::jsonb) as x({colspec})", [json.dumps(chunk)])
    n = run(f"select count(*) n from {S}.{t}")["rows"][0]["n"]
    print(t, len(data), "->", n)

# aftermarket maker names, from how the same numbers are already labelled in oitm_cross_reference
run(f"""update {S}.oem_ref r set manufacturer_name = x.m from (
        select distinct on (oem_number_normalized) oem_number_normalized n, manufacturer_name m
          from public.oitm_cross_reference
         where reference_type = 'iam_equivalent' and coalesce(manufacturer_name,'') <> ''
           and oem_number_normalized in (select oem_number_normalized from {S}.oem_ref where reference_type = 'iam_equivalent')
         group by 1, 2 order by 1, count(*) desc) x
     where r.reference_type = 'iam_equivalent' and r.manufacturer_name is null and x.n = r.oem_number_normalized""")

# what each leftover row would bring to the active item's row
run(f"alter table {S}.orphan_merge add column refs_to_copy integer, add column vehicles_to_copy integer, add column criteria_to_copy integer")
run(f"""update {S}.orphan_merge m set
 refs_to_copy = (select count(distinct x.oem_number_normalized) from public.oitm_cross_reference x where x.oitm_id = m.orphan_oitm_id
     and not exists (select 1 from public.oitm_cross_reference k where k.oitm_id = m.kept_oitm_id and k.oem_number_normalized = x.oem_number_normalized)),
 vehicles_to_copy = (select count(distinct v.vehicle_id) from public.oitm_compatible_vehicle v where v.oitm_id = m.orphan_oitm_id
     and not exists (select 1 from public.oitm_compatible_vehicle k where k.oitm_id = m.kept_oitm_id and k.vehicle_id = v.vehicle_id)),
 criteria_to_copy = (select count(distinct c.criteria_name) from public.oitm_article_criteria c where c.oitm_id = m.orphan_oitm_id
     and not exists (select 1 from public.oitm_article_criteria k where k.oitm_id = m.kept_oitm_id and k.criteria_name = c.criteria_name))
 where m.kept_oitm_id is not null""")

# document lines pointing at leftover rows
run(f"drop table if exists {S}.doc_line_repoint")
run(f"""create table {S}.doc_line_repoint as
  select l."Id" as line_id, l."DocumentId" as document_id, l."SupplierArticleNumber" as supplier_article, l."ReviewStatus" as review_status,
         l."MatchStrategy" as match_strategy, l."NeonOitmId" as current_oitm_id, m.kept_oitm_id as proposed_oitm_id,
         m.item_code as existing_item_code,
         case when l."ReviewStatus" in ('created') then 'none: already created'
              when m.action = 'merge_then_retire' then 'match to existing item, repoint to kept oitm row'
              else 'hold: ' || m.reason end as action
    from public.staging_document_line l join {S}.orphan_merge m on m.orphan_oitm_id = l."NeonOitmId" """)
run(f"comment on table {S}.doc_line_repoint is 'Invoice/document lines whose NeonOitmId points at a leftover oitm row. Open create-new lines here would create duplicate SAP items.'")
print("doc_line_repoint", run(f"select count(*) n from {S}.doc_line_repoint")["rows"][0]["n"])

run(f"drop table if exists {S}.run_info")
run(f"create table {S}.run_info as select now() as built_at, 'brand + article number only (OEM never used to match)'::text as match_rule, "
    f"'neon_tantivy_scraped, NeonAutoHubProducts (active flag, article, brand), MolasAutoHub.Products (U_OE_Numbers)'::text as inputs")
print("done")

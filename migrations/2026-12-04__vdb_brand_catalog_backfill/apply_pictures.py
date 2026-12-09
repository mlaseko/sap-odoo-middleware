"""Point the in-scope items at their Tantivy pictures (stored in catalogue_media.oitm_image_file, served by the middleware), replacing donor pictures. One transaction, backed up and audited.
--print shows the SQL, --dry runs it and rolls back."""
import sys, os, json
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from q import qtx
S = "vdb_backfill"
st = []
add = lambda s: st.append((s, None))
BASE = "https://molas-api.app/autohub/catalogue-images/"
add(f"""create table {S}.image_map as
  select f.item_code, f.oitm_id, m.brand, m.scraped_article as article, '{BASE}' || f.id || '.jpg' as image_url, f.byte_size as bytes, f.sha1
    from catalogue_media.oitm_image_file f
    join {S}.item_match m on m.oitm_id = f.oitm_id and m.in_scope
   where f.source = 'tantivy_catalog'""")
add(f"comment on table {S}.image_map is 'Tantivy product picture per in-scope item (matched on brand + article number), stored in catalogue_media.oitm_image_file and served by the middleware. Replaces donor pictures.'")
add(f"create table {S}.bak_image_oitm as select id, item_code, image_url from public.oitm where id in (select oitm_id from {S}.image_map)")
add(f"create table {S}.bak_oitm_image as select * from public.oitm_image where oitm_id in (select oitm_id from {S}.image_map)")
add(f"""insert into public.oitm_cleanup_audit (oitm_id, pass_name, action, affected_table, before_value, after_value, context)
  select o.id, 'vdb_backfill', 'image_from_tantivy', 'oitm', jsonb_build_object('image_url', o.image_url), jsonb_build_object('image_url', m.image_url),
         jsonb_build_object('item_code', m.item_code, 'article', m.article, 'had_donor_picture', o.image_url is not null)
    from {S}.image_map m join public.oitm o on o.id = m.oitm_id where o.image_url is distinct from m.image_url""")
add(f"update public.oitm o set image_url = m.image_url, write_date = now() from {S}.image_map m where m.oitm_id = o.id and o.image_url is distinct from m.image_url")
add(f"delete from public.oitm_image where oitm_id in (select oitm_id from {S}.image_map)")
add(f"""insert into public.oitm_image (oitm_id, url, media_type, description, sort_order, source)
  select oitm_id, image_url, 'JPG', 'Picture', 0, 'tantivy_catalog' from {S}.image_map""")
if __name__ == "__main__":
    if "--print" in sys.argv:
        for s, _ in st: print(s.strip() + ";\n")
        sys.exit()
    if "--dry" in sys.argv: st.append(("select 1/0 as dry_run_rollback", None))
    print(len(st), "statements, one transaction ...")
    r = qtx(st)
    if "error" in r: print("ROLLED BACK:", r["detail"][:800]); sys.exit(1)
    for res in r["results"]: print(res.get("command"), res.get("rowCount"))

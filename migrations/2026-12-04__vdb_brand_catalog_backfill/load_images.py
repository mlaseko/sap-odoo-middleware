"""Create oitm_image_file (migration) and load the checked Tantivy pictures into it. Idempotent."""
import sys, os, json, base64, re
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from q import q, qtx
mig = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "2026-12-09__oitm_image_file.sql")).read()
mig = re.sub(r"(?m)^--.*$", "", mig)
stmts = [s.strip() for s in mig.split(";") if s.strip() and s.strip().upper() not in ("BEGIN", "COMMIT")]
r = qtx([(s, None) for s in stmts]); print("migration:", r.get("error") or "ok", (r.get("detail") or "")[:300])
IMG = [o for o in json.load(open("data/tantivy_images.json")) if o["status"] == "ok"]
done = 0
for i in range(0, len(IMG), 20):
    chunk = [{"oitm_id": o["oitm_id"], "item_code": o["item_code"], "sha1": o["sha"], "byte_size": o["bytes"], "original_url": o["image_url"],
              "b64": base64.b64encode(open(f"imgs/{o['item_code']}.bin", "rb").read()).decode()} for o in IMG[i:i+20]]
    res = q("""insert into catalogue_media.oitm_image_file (oitm_id, item_code, source, content_type, byte_size, sha1, image, original_url)
               select x.oitm_id, x.item_code, 'tantivy_catalog', 'image/jpeg', x.byte_size, x.sha1, decode(x.b64, 'base64'), x.original_url
                 from jsonb_to_recordset($1::jsonb) as x(oitm_id int, item_code text, sha1 text, byte_size int, original_url text, b64 text)
               on conflict (oitm_id, sha1) do nothing""", params=[json.dumps(chunk)])
    if res is None: raise SystemExit(f"failed at chunk {i}")
    done += res["rowCount"]
print("inserted", done)
print(q("""select count(*) n, sum(byte_size) bytes, count(*) filter (where length(image) = byte_size and encode(sha256(image), 'hex') <> '') size_ok,
           count(distinct oitm_id) items from catalogue_media.oitm_image_file""")["rows"])

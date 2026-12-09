"""For each in-scope item: read the service's record by SAP item code, require the same brand + article number,
then download its picture and check it is a real image. Read-only on Neon."""
import sys, os, json, hashlib, subprocess, concurrent.futures as cf
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from q import q
H = "https://cari-unconcrete-unritually.ngrok-free.dev"
norm = lambda s: "".join(ch for ch in (s or "").upper() if ch.isalnum())
rows = q("""select m.item_code, m.brand, m.scraped_article, m.oitm_id, o.image_url cur_img
              from vdb_backfill.item_match m join public.oitm o on o.id = m.oitm_id where m.in_scope""")["rows"]
def curl(url, out=None):
    r = subprocess.run(["curl", "-s", "-m", "90", "-H", "ngrok-skip-browser-warning: 1", "-o", out or "-", "-w", "\n%{http_code} %{content_type}", url],
                       capture_output=True)
    body, meta = r.stdout.rsplit(b"\n", 1); code, _, ct = meta.decode().partition(" ")
    return int(code or 0), ct, body
def one(r):
    o = dict(r, api_article=None, api_brand=None, image_url=None, status=None, bytes=None, sha=None)
    for _ in range(3):
        code, ct, body = curl(f"{H}/api/autohub/tantivy/products/{r['item_code']}")
        if code == 200: break
    if code != 200: o["status"] = f"record_http_{code}"; return o
    x = json.loads(body); o["api_article"], o["api_brand"] = x.get("articleNo"), x.get("brand")
    if norm(x.get("articleNo")) != norm(r["scraped_article"]) or norm(x.get("brand")) != norm(r["brand"]):
        o["status"] = "article_or_brand_differs"; return o
    u = x.get("imageUrl")
    if not u: o["status"] = "no_picture"; return o
    u = "https://" + u.split("://", 1)[1]; o["image_url"] = u
    path = f"imgs/{r['item_code']}.bin"
    for _ in range(3):
        code, ct, _ = curl(u, path)
        if code == 200: break
    data = open(path, "rb").read() if os.path.exists(path) else b""
    o["bytes"], o["sha"] = len(data), hashlib.sha1(data).hexdigest()
    ok = code == 200 and ct.startswith("image/") and (data[:3] == b"\xff\xd8\xff" or data[:8] == b"\x89PNG\r\n\x1a\n" or data[:4] == b"RIFF") and len(data) > 1000
    o["status"] = "ok" if ok else f"bad_picture_{code}_{ct}_{len(data)}B"
    return o
os.makedirs("imgs", exist_ok=True)
with cf.ThreadPoolExecutor(3) as ex: res = list(ex.map(one, rows))
json.dump(res, open("data/tantivy_images.json", "w"), indent=0)
from collections import Counter
print(len(res), "items"); print(Counter(o["status"] for o in res))
dup = Counter(o["sha"] for o in res if o["status"] == "ok")
print("pictures shared by several items:", [(h[:8], n) for h, n in dup.items() if n > 1][:10])

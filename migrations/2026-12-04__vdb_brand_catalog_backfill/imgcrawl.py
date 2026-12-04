"""Fetch each in-scope item's brand page, take its product picture, check the picture link works. Read-only on Neon."""
import sys, os, re, json, time, urllib.request, urllib.parse, concurrent.futures as cf
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from q import q
rows = q("""select m.item_code, m.brand, m.scraped_article, m.oitm_id, t.product_url, o.image_url cur_img
              from vdb_backfill.item_match m
              join public.neon_tantivy_scraped t on t.item_code = m.item_code and upper(t.brand) = m.brand
              left join public.oitm o on o.id = m.oitm_id
             where m.in_scope""")["rows"]
print(len(rows), "in-scope items")
IMG = re.compile(r'<img\s+src="(https://(?:vd|bh)-media-eu\.s3\.[^"]+)"\s+alt="([^"]*)"')
UA = {"User-Agent": "Mozilla/5.0 (parts-catalogue image check)"}
def get(url, method="GET"):
    req = urllib.request.Request(url, headers=UA, method=method)
    with urllib.request.urlopen(req, timeout=40) as r:
        return r.status, r.headers.get("Content-Type", ""), int(r.headers.get("Content-Length") or 0), (r.read() if method == "GET" else b"")
def one(r):
    out = dict(r); out.update(brand_image=None, page_alt=None, image_status=None, image_bytes=None)
    url = r["product_url"]
    if not url: out["image_status"] = "no_brand_page"; return out
    p = urllib.parse.urlsplit(url); url = urllib.parse.urlunsplit(p._replace(query=urllib.parse.quote(p.query, safe="=&")))
    for attempt in range(3):
        try:
            st, ct, n, body = get(url); break
        except Exception as e:
            err = str(e); time.sleep(2 * (attempt + 1))
    else:
        out["image_status"] = "page_error: " + err[:80]; return out
    m = IMG.search(body.decode("utf-8", "replace"))
    if not m: out["image_status"] = "no_picture_on_page"; return out
    img = m.group(1).split("?")[0]; out["brand_image"] = img; out["page_alt"] = m.group(2)
    out["image_status"] = "ok" if m.group(2).replace(" ", "").upper() == (r["scraped_article"] or "").replace(" ", "").upper() else "alt_differs"
    return out
res = []
with cf.ThreadPoolExecutor(4) as ex:
    for i, o in enumerate(ex.map(one, rows)):
        res.append(o)
        if i % 100 == 0: print(i, flush=True)
json.dump(res, open("data/images.json", "w"), indent=0)
from collections import Counter
print(Counter(o["image_status"].split(":")[0] for o in res))

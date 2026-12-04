"""Build the vdb_backfill staging rows (VIKA / DPA / Borsehung brand-catalogue backfill).

Matching rule (agreed): brand + article number only. OEM numbers are never used to match.
  brand   = VIKA | DPA | BORSEHUNG (case-insensitive)
  article = upper-case, spaces/punctuation removed, leading zeros kept
Every row resolves to the single active SAP item for that brand + article, then to the oitm row
stamped with that item code whose article number is the same.

Reads Parts_Catalog and MolasAutoHub; writes nothing. Output: data/stage/*.json
"""
import json, re, sys, os, collections, datetime
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from q import q

OUT = "data/stage"; os.makedirs(OUT, exist_ok=True)
PC, MAH = "PARTSCATALOG_NEON_URL", "AUTOHUB_NEON_URL"

def rows(sql, db=PC, params=None):
    r = q(sql, db, params)
    if r is None: raise SystemExit("query failed: " + sql[:120])
    return r["rows"]

def norm(s): return re.sub(r"[^A-Z0-9]", "", (s or "").upper())
def brand(s):
    b = (s or "").upper().strip()
    return {"VIKA": "VIKA", "DPA": "DPA", "BORSEHUNG": "BORSEHUNG"}.get(b, b)
def jl(s):
    try: return json.loads(s) if s else []
    except Exception: return []
def num(x):
    try: return float(x)
    except Exception: return 0.0

# ---------------------------------------------------------------- load
scr = rows("select * from neon_tantivy_scraped")
codes = sorted({s["item_code"] for s in scr})
arts = sorted({norm(s["article_no"]) for s in scr})
nahp = {r["ItemCode"]: r for r in rows('select "ItemCode","ItemName","U_Item_Name","U_Article_No","U_MdlTEST","OnHandSap","IsActive" from "NeonAutoHubProducts"')}
mah = {r["ItemCode"]: r for r in rows('select "ItemCode","U_OE_Numbers" from public."Products"', MAH)}
oitm_all = rows("""select id,item_code,article_number,supplier_name,original_supplier_name,source,tecdoc_article_id,name,
                          canonical_oem_number,lookup_status,compatible_vehicles_count,spec_count
                     from oitm where upper(regexp_replace(article_number,'[^A-Za-z0-9]','','g')) = any($1::text[])
                        or item_code = any($2::text[])""", params=[arts, codes])
td_art = {r["tecdoc_article_id"]: r["article_number"] for r in rows(
    "select tecdoc_article_id, article_number from tecdoc_article where tecdoc_article_id = any($1::int[])",
    params=[sorted({o["tecdoc_article_id"] for o in oitm_all if o["tecdoc_article_id"]})])}
print("loaded", len(scr), "scraped,", len(oitm_all), "oitm rows")

by_code = collections.defaultdict(list); by_art = collections.defaultdict(list)
for o in oitm_all:
    if o["item_code"]: by_code[o["item_code"]].append(o)
    by_art[norm(o["article_number"])].append(o)

# active SAP item per brand + article
active_for = {}
for s in scr:
    p = nahp.get(s["item_code"], {})
    if p.get("IsActive") == "t":
        active_for.setdefault((brand(s["brand"]), norm(s["article_no"])), s["item_code"])

# ---------------------------------------------------------------- item_match
now = datetime.datetime.now(datetime.timezone.utc).isoformat()
item_match = []
for s in scr:
    code, br, a = s["item_code"], brand(s["brand"]), norm(s["article_no"])
    p = nahp.get(code, {})
    sap_a = norm(p.get("U_Article_No"))
    page_a = norm((s["part_name"] or "").split(" ")[0]) if s["scrape_status"] == "SCRAPED" else None
    cands = [o for o in by_code.get(code, [])]
    same = [o for o in cands if norm(o["article_number"]) == a]
    kept = max(same, key=lambda o: o["id"]) if same else (max(cands, key=lambda o: o["id"]) if cands else None)
    # own TecDoc article = the TecDoc article carries this same article number (VIKA and DPA share one catalogue)
    own_td = bool(kept and kept["tecdoc_article_id"] and norm(td_art.get(kept["tecdoc_article_id"], s["article_no"])) == a)
    status, reason = "matched", None
    if a == "REUSE":
        status, reason = "excluded", "SAP article is the placeholder RE USE"
    elif p.get("IsActive") != "t" and active_for.get((br, a)) not in (None, code):
        status, reason = "excluded", f"retired duplicate; active item {active_for[(br, a)]} holds this article"
    elif p.get("IsActive") != "t":
        status, reason = "excluded", "SAP item inactive"
    elif sap_a != a:
        status, reason = "held", f"SAP article {p.get('U_Article_No')} differs from scraped article {s['article_no']}"
    elif s["scrape_status"] != "SCRAPED":
        status, reason = "held", "article not found on the brand site"
    elif page_a and page_a != a:
        status, reason = "held", ("SAP article lost a leading zero; brand article is " + page_a) if page_a.lstrip("0") == a.lstrip("0") \
            else f"brand page is for article {page_a}, not {s['article_no']} (searched by OEM)"
    elif kept and norm(kept["article_number"]) != a:
        status, reason = "held", f"oitm row {kept['id']} on this item has article {kept['article_number']}"
    elif kept and brand(kept["original_supplier_name"] or kept["supplier_name"]) not in ("", br) and brand(kept["supplier_name"]) != br:
        status, reason = "held", f"brand label differs: SAP {p.get('U_MdlTEST')}, oitm {kept['supplier_name']}"
    in_scope = status == "matched" and not own_td
    item_match.append(dict(
        item_code=code, brand=br, sap_article=p.get("U_Article_No"), scraped_article=s["article_no"],
        sap_active=p.get("IsActive") == "t", sap_on_hand=num(p.get("OnHandSap")), sap_item_description=p.get("U_Item_Name"),
        scrape_status=s["scrape_status"], brand_part_name=re.sub(r"^\S+\s+", "", s["part_name"] or "") or None,
        brand_url=s["product_url"], oitm_id=kept["id"] if kept else None, oitm_article=kept["article_number"] if kept else None,
        oitm_source=kept["source"] if kept else None, oitm_name=kept["name"] if kept else None,
        own_tecdoc_article=own_td, match_status=status, hold_reason=reason,
        in_scope=in_scope, needs_oitm_row=in_scope and kept is None))
M = {m["item_code"]: m for m in item_match}
scope = [m for m in item_match if m["in_scope"]]
scope_ids = sorted({m["oitm_id"] for m in scope if m["oitm_id"]})
print("item_match", collections.Counter((m["match_status"], m["in_scope"]) for m in item_match))

# ---------------------------------------------------------------- current data for in-scope rows
xref_cur = collections.defaultdict(set)
for r in rows("select oitm_id, coalesce(nullif(oem_number_normalized,''), upper(regexp_replace(oem_number,'[^A-Za-z0-9]','','g'))) n from oitm_cross_reference where oitm_id = any($1::int[])", params=[scope_ids]):
    xref_cur[r["oitm_id"]].add(r["n"])
veh_cur = collections.defaultdict(list)
for r in rows("""select cv.oitm_id, cv.vehicle_id, cv.fitment_source, v.model_id from oitm_compatible_vehicle cv
                 left join tecdoc_vehicle v on v.tecdoc_id = cv.vehicle_id where cv.oitm_id = any($1::int[])""", params=[scope_ids]):
    veh_cur[r["oitm_id"]].append(r)
spec_cur = collections.defaultdict(lambda: collections.defaultdict(set))
for r in rows("select oitm_id, attr_key k, attr_value v from oitm_specification where oitm_id = any($1::int[])", params=[scope_ids]):
    spec_cur[r["oitm_id"]][(r["k"] or "").strip().lower()].add((r["v"] or "").strip())
for r in rows("select oitm_id, criteria_name k, criteria_value v from oitm_article_criteria where oitm_id = any($1::int[])", params=[scope_ids]):
    spec_cur[r["oitm_id"]][re.sub(r"\s*[\[(].*$", "", (r["k"] or "")).strip().lower()].add((r["v"] or "").strip())
canon = {o["id"]: o["canonical_oem_number"] for o in oitm_all}

# ---------------------------------------------------------------- OEM references
GROUP = {"VW": "VAG", "AUDI": "VAG", "SEAT": "VAG", "SKODA": "VAG", "CUPRA": "VAG", "PORSCHE": "VAG",
         "BMW": "BMW", "MINI": "BMW", "MERCEDES-BENZ": "MB", "SMART": "MB"}
PREFIX = {"VAG": "VAG", "BM": "BMW", "MINI": "BMW", "MB": "MB"}
def make_group(m): return GROUP.get(re.sub(r"\s*\(.*\)$", "", (m or "").upper()).strip())
SUFFIX = re.compile(r"(KIT|SK\d?|S\d)$")
def oem_base(n):
    """Strip kit/variant suffixes: -kit, -SK, -SK1, S3, and a revision letter in front of -kit (A0009931078A-kit)."""
    b = SUFFIX.sub("", n)
    if b != n and re.fullmatch(r"A?\d{10}[A-C]", b): b = b[:-1]
    return b
VAG_RX = re.compile(r"^(WHT\d{6}[A-Z]?|N\d{7,9}|[0-9][0-9A-Z]{2}\d{6}[A-Z]{0,3})$")
BMW_RX = re.compile(r"^\d{5}[0-9A-Z]{6}$")
MB_RX  = re.compile(r"^A?(\d{10}|\d{12}|\d{14})$")     # 10 digits, + 2-digit variant (ES) suffix, + 4-digit colour code
MB_N   = re.compile(r"^N\d{12}$")                      # Mercedes standard parts (Normteile)
def classify(b, groups, refset):
    """b = suffix-stripped number. Returns (reference_type, manufacturer, key) where key de-duplicates A-twins."""
    if MB_N.match(b): return "oem", "MERCEDES-BENZ", b
    if VAG_RX.match(b): return "oem", "VAG", b
    if MB_RX.match(b):
        digits = b.lstrip("A")
        twin = ("A" + digits) in refset and digits in refset
        if b.startswith("A") or twin: return "oem", "MERCEDES-BENZ", digits
        if "MB" in groups and not (len(digits) == 10 and re.match(r"0[1-9]", digits)):   # 0[1-9]xxxxxxxx without A-twin = Bosch-style
            return "oem", "MERCEDES-BENZ", digits
    if BMW_RX.match(b) and "BMW" in groups: return "oem", "BMW", b
    return "iam_equivalent", None, b

oem_ref = []
scr_by = {s["item_code"]: s for s in scr}
for m in scope:
    s = scr_by[m["item_code"]]
    if s["scrape_status"] != "SCRAPED": continue
    apps = [a for a in jl(s["applications"]) if isinstance(a, list) and len(a) == 5]
    groups = ({make_group(a[0]) for a in apps} | {PREFIX.get(re.match(r"[A-Z]+", m["item_code"]).group(0))}) - {None}
    sap_oe = set()
    for t in re.split(r"[/,;+\s]+", (mah.get(m["item_code"]) or {}).get("U_OE_Numbers") or ""):
        b = oem_base(norm(t))
        if b: sap_oe |= {b, b.lstrip("A") if MB_RX.match(b) else b}
    have = set()
    for h in xref_cur.get(m["oitm_id"], set()):
        h = oem_base(norm(h)); have |= {h, h.lstrip("A") if MB_RX.match(h) else h}
    raws = [(r or "").strip() for r in jl(s["reference_numbers"])]
    refset = {oem_base(norm(re.sub(r"\+$", "", r))) for r in raws}
    src = "borsehung_scrape" if m["brand"] == "BORSEHUNG" else "vikadpa_scrape"
    best = {}
    for raw in raws:
        raw = re.sub(r"\+$", "", raw)
        n = norm(raw)
        if not n: continue
        b = oem_base(n)
        rtype, mfr, key = classify(b, groups, refset)
        cur = best.get(key)
        # prefer the A-form for Mercedes numbers, else the first spelling seen
        if cur is None or (mfr == "MERCEDES-BENZ" and raw.upper().startswith("A") and not cur["oem_number"].upper().startswith("A")):
            exists = key in have or b in have
            best[key] = dict(item_code=m["item_code"], oitm_id=m["oitm_id"], oem_number=raw, oem_number_normalized=key,
                             reference_type=rtype, manufacturer_name=mfr, source=src, already_present=exists,
                             in_sap_oe_numbers=(key in sap_oe or b in sap_oe),
                             action="exists" if exists else ("add" if rtype == "oem" else "add_aftermarket"))
    oem_ref.extend(best.values())
print("oem_ref", collections.Counter((r["reference_type"], r["action"]) for r in oem_ref))
print("oem_ref by maker", collections.Counter(r["manufacturer_name"] for r in oem_ref if r["reference_type"] == "oem"))

# ---------------------------------------------------------------- vehicles
mfr_rows = rows("select id, name from tecdoc_manufacturer")
mfr_name = {r["id"]: (r["name"] or "").upper() for r in mfr_rows}
models = rows("select id, tecdoc_id, name, manufacturer_id from tecdoc_vehicle_model")
model_by = collections.defaultdict(list)
for mo in models: model_by[re.sub(r"\s+", " ", (mo["name"] or "").upper()).strip()].append(mo)
vehicles = rows("select tecdoc_id, model_id, name, capacity_cc, fuel_type, year_from, year_to from tecdoc_vehicle")
veh_by_model = collections.defaultdict(list)
for v in vehicles: veh_by_model[v["model_id"]].append(v)
def ym(s, end=False):
    if not s: return 999912 if end else 0
    m_ = re.match(r"(\d{4})[.-](\d{2})", s); return int(m_.group(1)) * 100 + int(m_.group(2)) if m_ else (999912 if end else 0)
def engines(spec):
    out = []
    for t in (spec or "").split(","):
        m_ = re.match(r"^\s*(\d+\.\d)\s*([LD]?)\s*$", t)
        if m_: out.append((float(m_.group(1)), {"L": "petrol", "D": "diesel", "": None}[m_.group(2)]))
    return out
def fuel_ok(want, fuel):
    f = (fuel or "").lower()
    if want is None: return True
    if want == "diesel": return "diesel" in f
    return "diesel" not in f

vehicle_map = []; brand_vehicles = collections.defaultdict(set); brand_models = collections.defaultdict(set)
for m in scope:
    s = scr_by[m["item_code"]]
    if s["scrape_status"] != "SCRAPED": continue
    for i, a in enumerate([a for a in jl(s["applications"]) if isinstance(a, list) and len(a) == 5]):
        make, model, mtype, period, eng = a
        key = re.sub(r"\s+", " ", mtype.upper()).strip()
        mk_up = make.upper().strip()
        cands = model_by.get(key, [])
        exact = [mo for mo in cands if mfr_name.get(mo["manufacturer_id"]) == mk_up]
        cands = exact or (cands if len(cands) == 1 else [])
        p_from, p_to = (period.split("-") + [""])[:2]
        p0, p1 = ym(p_from), ym(p_to, True)
        ens = engines(eng)
        base = dict(item_code=m["item_code"], oitm_id=m["oitm_id"], line_no=i + 1, make=make, model=model, model_type=mtype,
                    period=period, engines=eng)
        if not cands:
            vehicle_map.append({**base, "tecdoc_model_id": None, "vehicle_tecdoc_id": None, "match_level": "model_not_found", "already_linked": False}); continue
        mo = cands[0]; brand_models[m["item_code"]].add(mo["id"])
        hits = []
        for v in veh_by_model.get(mo["id"], []):
            if ym(v["year_from"]) > p1 or ym(v["year_to"], True) < p0: continue
            if ens:
                cap = round(num(v["capacity_cc"]) / 1000.0, 1)
                if not any(abs(cap - c) < 0.051 and fuel_ok(f, v["fuel_type"]) for c, f in ens): continue
            hits.append(v)
        if not hits:
            vehicle_map.append({**base, "tecdoc_model_id": mo["id"], "vehicle_tecdoc_id": None, "match_level": "model_only_no_vehicle", "already_linked": False}); continue
        linked = {r["vehicle_id"] for r in veh_cur.get(m["oitm_id"], [])}
        for v in hits:
            brand_vehicles[m["item_code"]].add(v["tecdoc_id"])
            vehicle_map.append({**base, "tecdoc_model_id": mo["id"], "vehicle_tecdoc_id": v["tecdoc_id"], "match_level": "vehicle",
                                "already_linked": v["tecdoc_id"] in linked})
print("vehicle_map", collections.Counter(r["match_level"] for r in vehicle_map), "new links:",
      len({(r["item_code"], r["vehicle_tecdoc_id"]) for r in vehicle_map if r["match_level"] == "vehicle" and not r["already_linked"]}))

fitment_review = []
for m in scope:
    if not m["oitm_id"] or scr_by[m["item_code"]]["scrape_status"] != "SCRAPED": continue
    for r in veh_cur.get(m["oitm_id"], []):
        st = "brand_confirms_vehicle" if r["vehicle_id"] in brand_vehicles[m["item_code"]] else \
             "brand_confirms_model" if r["model_id"] in brand_models[m["item_code"]] else "not_listed_by_brand"
        fitment_review.append(dict(item_code=m["item_code"], oitm_id=m["oitm_id"], vehicle_tecdoc_id=r["vehicle_id"],
                                   fitment_source=r["fitment_source"], brand_status=st))
print("fitment_review", collections.Counter(r["brand_status"] for r in fitment_review))

# ---------------------------------------------------------------- specs
JUNK = re.compile(r"^(NULL|N-.*随车.*|.*随车参数.*)$")
spec_review = []
for m in scope:
    s = scr_by[m["item_code"]]
    if s["scrape_status"] != "SCRAPED": continue
    cur = spec_cur.get(m["oitm_id"], {}) if m["oitm_id"] else {}
    for raw in jl(s["specifications"]):
        raw = (raw or "").strip()
        if not raw or JUNK.match(raw) or ":" not in raw: continue
        k, v = [x.strip() for x in raw.split(":", 1)]
        kk = re.sub(r"\s*[\[(].*$", "", k).strip().lower()
        have = cur.get(kk, set())
        lv = v.lower()
        if not have: st = "add"
        elif any(h.lower() == lv for h in have): st = "same"
        elif kk == "fitting position" and any(h.lower() in lv or lv in h.lower() for h in have): st = "more_specific" if all(len(lv) >= len(h) for h in have) else "less_specific"
        else: st = "conflict"
        spec_review.append(dict(item_code=m["item_code"], oitm_id=m["oitm_id"], spec_key=k, brand_value=v,
                                current_values=" | ".join(sorted(have)) or None, status=st))
print("spec_review", collections.Counter(r["status"] for r in spec_review))

# ---------------------------------------------------------------- header fixes (name, canonical OEM)
TUP = re.compile(r"^\('([^']*)',\s*'([^']*)'\)$")
STOP = set("for with and of the a kit set engine".split())
def toks(x): return {t[:-1] if t.endswith("s") else t for t in re.findall(r"[a-z]+", (x or "").lower()) if t not in STOP and len(t) > 2}
oitm_fix = []
for m in scope:
    if not m["oitm_id"]: continue
    c = canon.get(m["oitm_id"]); tm = TUP.match(c or "")
    bn, on = m["brand_part_name"], m["oitm_name"]
    if m["scrape_status"] != "SCRAPED" or not bn: name_st = "no_brand_name"
    elif not on: name_st = "current_empty"
    elif norm(on) == norm(bn): name_st = "same"
    elif toks(on) & toks(bn): name_st = "similar"
    else: name_st = "different"
    if not tm and not c:
        firsts = [r for r in oem_ref if r["item_code"] == m["item_code"] and r["reference_type"] == "oem"]
        pick = next((r for r in firsts if r["in_sap_oe_numbers"]), None)
        proposed = pick["oem_number"] if pick else None
    else:
        proposed = tm.group(1) if tm else None
    oitm_fix.append(dict(item_code=m["item_code"], oitm_id=m["oitm_id"], oitm_source=m["oitm_source"],
                         current_name=on, brand_name=bn, name_status=name_st,
                         current_canonical_oem=c, proposed_canonical_oem=proposed,
                         canonical_oem_status="tuple_text" if tm else ("empty" if not c else "ok")))
print("oitm_fix names", collections.Counter(r["name_status"] for r in oitm_fix), "canon", collections.Counter(r["canonical_oem_status"] for r in oitm_fix))

# ---------------------------------------------------------------- leftover oitm rows (no item code) to merge
orphan_merge = []
for (br, a), code in active_for.items():
    m = M[code]
    kept_id = m["oitm_id"]
    for o in by_art.get(a, []):
        if o["item_code"] or o["id"] == kept_id: continue
        if not kept_id or m["match_status"] != "matched":
            act, why = "hold", ("active item has no oitm row" if not kept_id else "active item is held: " + (m["hold_reason"] or ""))
        elif o["tecdoc_article_id"] and o["tecdoc_article_id"] == next((x["tecdoc_article_id"] for x in oitm_all if x["id"] == kept_id), None):
            act, why = "merge_then_retire", "same TecDoc article as the active item's row"
        else:
            act, why = "hold", "different or missing TecDoc article"
        orphan_merge.append(dict(orphan_oitm_id=o["id"], article_number=o["article_number"], orphan_supplier=o["supplier_name"],
                                 orphan_source=o["source"], orphan_tecdoc_article_id=o["tecdoc_article_id"],
                                 kept_oitm_id=kept_id, item_code=code, action=act, reason=why))
# B11392 leftover (no active item with that article)
for o in by_art.get("B11392", []):
    if not o["item_code"] and o["id"] not in {r["orphan_oitm_id"] for r in orphan_merge}:
        orphan_merge.append(dict(orphan_oitm_id=o["id"], article_number=o["article_number"], orphan_supplier=o["supplier_name"],
                                 orphan_source=o["source"], orphan_tecdoc_article_id=o["tecdoc_article_id"], kept_oitm_id=None,
                                 item_code=None, action="hold", reason="no active SAP item with this article (VAG12681 says B11393)"))
print("orphan_merge", collections.Counter(r["action"] for r in orphan_merge), len(orphan_merge))

for name, data in dict(item_match=item_match, oem_ref=oem_ref, vehicle_map=vehicle_map, fitment_review=fitment_review,
                       spec_review=spec_review, oitm_fix=oitm_fix, orphan_merge=orphan_merge).items():
    json.dump(data, open(f"{OUT}/{name}.json", "w"))
print("written", OUT, now)

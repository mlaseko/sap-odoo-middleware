import os, sys, json, urllib.request, urllib.parse
def q(sql, db="PARTSCATALOG_NEON_URL", params=None):
    cs = os.environ[db]
    host = urllib.parse.urlparse(cs).hostname
    host = host.replace("-pooler", "")
    body = json.dumps({"query": sql, "params": params or []}).encode()
    req = urllib.request.Request(f"https://{host}/sql", data=body, headers={
        "Neon-Connection-String": cs, "Content-Type": "application/json",
        "Neon-Raw-Text-Output": "true", "Neon-Array-Mode": "false"})
    try:
        r = json.load(urllib.request.urlopen(req, timeout=300))
    except urllib.error.HTTPError as e:
        print("ERR", e.code, e.read().decode()[:2000]); return None
    return r
if __name__ == "__main__":
    db = sys.argv[1]; sql = sys.argv[2] if len(sys.argv)>2 else sys.stdin.read()
    r = q(sql, db)
    if r:
        rows = r.get("rows", [])
        if rows:
            cols = list(rows[0].keys())
            print(" | ".join(cols))
            for row in rows: print(" | ".join("" if row[c] is None else str(row[c]) for c in cols))
        print(f"({r.get('rowCount')} rows, {r.get('command')})")

def qtx(statements, db="PARTSCATALOG_NEON_URL", timeout=900):
    """Run [(sql, params), ...] as ONE transaction (Neon HTTP batch). All or nothing."""
    cs = os.environ[db]
    host = urllib.parse.urlparse(cs).hostname.replace("-pooler", "")
    body = json.dumps({"queries": [{"query": s, "params": p or []} for s, p in statements]}).encode()
    req = urllib.request.Request(f"https://{host}/sql", data=body, headers={
        "Neon-Connection-String": cs, "Content-Type": "application/json",
        "Neon-Raw-Text-Output": "true", "Neon-Batch-Isolation-Level": "ReadCommitted"})
    try:
        return json.load(urllib.request.urlopen(req, timeout=timeout))
    except urllib.error.HTTPError as e:
        return {"error": e.code, "detail": e.read().decode()[:3000]}

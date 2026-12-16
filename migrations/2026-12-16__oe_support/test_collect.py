"""Tests for 02_collect_oe_support.py: the rules, and paging against a fake API.  python3 test_collect.py"""
import http.server
import importlib.util
import json
import os
import tempfile
import threading
import unittest
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))

# A fake "Equivalent OEM Numbers": 3 pages of 100 rows for 7L0698151Q; rows repeat per image (same articleId twice).
ARTICLES = []
for i in range(150):
    oem = [{"oemBrand": "VW", "oemDisplayNo": "7L0 698 151 Q"}]
    if i < 120:
        oem.append({"oemBrand": "AUDI", "oemDisplayNo": "7L0698151H"})   # on 120 of 150 articles: covered, skipped
    if i < 30:
        oem.append({"oemBrand": "VAG", "oemDisplayNo": "7L0698151A"})    # on 30 of 150
    if i < 2:
        oem.append({"oemBrand": "HYUNDAI", "oemDisplayNo": "7L0698151S"})  # a make we do not deal in: not counted
    ARTICLES.append({"articleId": 1000 + i, "articleNo": f"P{i}", "oemNo": oem})
ROWS = [r for a in ARTICLES for r in (a, a)]  # 300 rows, each article twice
PAGES = {"7L0698151Q": ROWS}
REQUESTS = []


class Fake(http.server.BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        u = urllib.parse.urlparse(self.path)
        number = urllib.parse.unquote(u.path.rsplit("/", 1)[1])
        qs = urllib.parse.parse_qs(u.query)
        page, per = int(qs["page"][0]), int(qs["perPage"][0])
        REQUESTS.append((number, page, self.headers.get("X-RapidAPI-Host")))
        rows = PAGES.get(number.replace(" ", ""), [])
        if not rows:
            self.send_response(404); self.end_headers(); return
        total = (len(rows) + per - 1) // per
        body = {"countArticles": len(rows), "page": page, "perPage": per, "totalPages": total,
                "articles": rows[(page - 1) * per: page * per]}
        data = json.dumps(body).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(data)

    def log_message(self, *a):
        pass


srv = http.server.HTTPServer(("127.0.0.1", 0), Fake)
threading.Thread(target=srv.serve_forever, daemon=True).start()
os.environ["OE_SUPPORT_API_BASE"] = f"http://127.0.0.1:{srv.server_port}"
os.environ["OE_SUPPORT_NET_WAIT"] = "1"
spec = importlib.util.spec_from_file_location("collect", os.path.join(HERE, "02_collect_oe_support.py"))
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
OURS = ["VAG", "VW", "VOLKSWAGEN", "AUDI", "BMW", "MINI", "MERCEDES", "LANDROVER", "FORD", "VOLVO"]


class Rules(unittest.TestCase):
    def test_norm(self):
        for x in ("7L0 698 151 H", "7L0-698-151H", "7l0.698.151h+"):
            self.assertEqual(c.norm(x), "7L0698151H")

    def test_candidates_skip_the_article_and_keep_three(self):
        # VAG10575: VIKA's article number is not an OE number
        self.assertEqual(c.candidates("7L0698151Q/7L0698151H/66980007901", "66980007901", "VAG10575", False, "7L0698151F"),
                         [("7L0698151Q", "7L0698151Q"), ("7L0698151H", "7L0698151H")])
        # AUTOSTAR BM10855: the article is BMW's number (a cross reference says so), so it is searched; at most 3
        self.assertEqual([n for n, _ in c.candidates("37146784696/37146778811/37141093699/37140141444/37146784696",
                                                       "37146784696", "BM10855", True, None)],
                         ["37146784696", "37146778811", "37141093699"])
        # nothing in ItemName but the article: the catalogue's main OE number
        self.assertEqual(c.candidates("GL0724", "GL0724", "LR1", False, "LR084108"), [("LR084108", "LR084108")])
        self.assertEqual(c.candidates("", None, "BM11615", False, None), [])

    def test_compact_counts_articles_once(self):
        self.assertEqual(len(c.compact(ROWS)), 150)

    def test_skip_rule_and_support(self):
        fetched = []

        def fetch(n, shown):
            fetched.append(n)
            return c.compact(PAGES.get(n, []))

        cands = [("7L0698151Q", "7L0698151Q"), ("7L0698151H", "7L0698151H"), ("7L0698151A", "7L0698151A")]
        arts, searched, skipped = c.plan_item(cands, lambda n: None, fetch)
        # H is on 120/150 articles (80%): skipped. A is on 30/150 (20%): searched (here it has no articles of its own).
        self.assertEqual(searched, ["7L0698151Q", "7L0698151A"])
        self.assertEqual(skipped, [{"number": "7L0698151H", "reason": "covered by the earlier searches", "share": 0.8}])
        rows = {r["number"]: r for r in c.support(arts, OURS)}
        self.assertEqual(rows["7L0698151Q"]["articles"], 150)
        self.assertEqual(rows["7L0698151H"]["articles"], 120)
        self.assertEqual(rows["7L0698151A"]["articles"], 30)
        self.assertNotIn("7L0698151S", rows)  # only under HYUNDAI
        self.assertEqual(rows["7L0698151Q"]["display"], "7L0 698 151 Q")

    def test_cached_search_is_not_fetched(self):
        arts, searched, _ = c.plan_item([("7L0698151Q", "7L0698151Q")], lambda n: c.compact(ROWS),
                                        lambda n, s: self.fail("fetched a cached number"))
        self.assertEqual((len(arts), searched), (150, ["7L0698151Q"]))


class Paging(unittest.TestCase):
    def test_all_pages_then_stop(self):
        REQUESTS.clear()
        with tempfile.TemporaryDirectory() as d:
            api = c.Api("dummy", None, os.path.join(d, "calls.csv"))
            arts, pages = api.search("7L0 698 151 Q", 10)
        self.assertEqual((len(arts), pages, api.calls), (150, 3, 3))
        self.assertEqual([r[1] for r in REQUESTS], [1, 2, 3])
        self.assertEqual(REQUESTS[0][2], c.API_HOST)

    def test_not_found_and_max_calls(self):
        with tempfile.TemporaryDirectory() as d:
            api = c.Api("dummy", 2, os.path.join(d, "calls.csv"))
            self.assertEqual(api.search("NOSUCH1", 10), ([], 1))
            with self.assertRaises(RuntimeError):
                api.search("7L0698151Q", 10)  # needs 3 calls, 1 left


class Network(unittest.TestCase):
    def test_network_down_stops_cleanly(self):
        import socket
        dead = socket.socket(); dead.bind(("127.0.0.1", 0)); port = dead.getsockname()[1]; dead.close()
        old = c.API_BASE
        c.API_BASE = f"http://127.0.0.1:{port}"   # nothing listens: connection refused
        try:
            with tempfile.TemporaryDirectory() as d:
                api = c.Api("dummy", None, os.path.join(d, "calls.csv"))
                with self.assertRaises(c.NetworkDown):
                    api.search("7L0698151Q", 10)
        finally:
            c.API_BASE = old

    def test_network_back_within_the_wait(self):
        state = {"n": 0}

        def flaky():
            state["n"] += 1
            if state["n"] == 1:
                raise ConnectionError("down")
            return "ok"
        self.assertEqual(c.with_network("test", flaky), "ok")


if __name__ == "__main__":
    unittest.main(verbosity=2)

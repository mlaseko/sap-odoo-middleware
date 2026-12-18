-- 01  Tables for the OE support counts: how many supplier articles list each OE number of an item.  (2026-12-16)
--
-- Why (owner, 11-16 Dec 2026): the 25 OE numbers an item shows should be the ones most supplier articles list. That
-- count is not in our data (Parts_Catalog holds TecDoc OE lists only for the articles behind our own items), so
-- 02_collect_oe_support.py asks the Auto Parts Catalog API ("Equivalent OEM Numbers") and stores the answers here.
-- The reader (catalogue.item_detail, 04 of 2026-12-10__item_detail) ranks the OE numbers by these counts.
--
--   catalogue.oe_search        one row per OE number searched: the articles carrying it, each with its OE list.
--                              Shared by every item carrying that number, so a number is searched once.
--   catalogue.oe_support_item  one row per item: which of its numbers were searched, which skipped and why.
--   catalogue.oe_support       one row per item and car-maker OE number (makes we deal in): how many distinct
--                              supplier articles list it, among the articles found for the item's searched numbers.
--
-- Run as the database owner (neondb_owner): paste into the Neon SQL Editor, or psql -f. Safe to run twice.

BEGIN;

CREATE SCHEMA IF NOT EXISTS catalogue;

CREATE TABLE IF NOT EXISTS catalogue.oe_search (
    number      text PRIMARY KEY,                -- normalised: capitals, no spaces, dots, dashes or trailing '+'
    display     text NOT NULL,                   -- as it was searched (from SAP's ItemName)
    status      text NOT NULL,                   -- ok | none (no article carries it) | error
    articles    integer NOT NULL DEFAULT 0,      -- distinct articles found
    pages       integer NOT NULL DEFAULT 0,
    calls       integer NOT NULL DEFAULT 0,      -- API calls spent, retries included
    result      jsonb,                           -- [{"a": articleId, "n": articleNo, "o": [[oemBrand, oemDisplayNo], ...]}]
    error       text,
    fetched_at  timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE catalogue.oe_search IS 'Auto Parts Catalog API answers to "Equivalent OEM Numbers" (/articles-oem/search-all-equal-oem-no), one per OE number searched. Filled by sap-odoo-middleware migrations/2026-12-16__oe_support/02_collect_oe_support.py.';

CREATE TABLE IF NOT EXISTS catalogue.oe_support_item (
    oitm_id      integer PRIMARY KEY,
    item_code    text NOT NULL,
    candidates   text[] NOT NULL,                -- up to 3 OE numbers from SAP's ItemName (or the main OE number)
    searched     text[] NOT NULL,
    skipped      jsonb NOT NULL DEFAULT '[]',    -- [{"number": ..., "reason": ..., "share": 0.83}]
    articles     integer NOT NULL DEFAULT 0,     -- distinct articles found for the item
    computed_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS catalogue.oe_support (
    oitm_id      integer NOT NULL,
    item_code    text NOT NULL,
    number       text NOT NULL,                  -- normalised
    display      text NOT NULL,                  -- the most common spelling among the articles
    makers       text[] NOT NULL,                -- car makers the articles give for it (makes we deal in only)
    articles     integer NOT NULL,               -- distinct supplier articles listing it
    computed_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (oitm_id, number)
);
CREATE INDEX IF NOT EXISTS oe_support_number_idx ON catalogue.oe_support (number);

GRANT SELECT ON catalogue.oe_search, catalogue.oe_support_item, catalogue.oe_support TO PUBLIC;

COMMIT;

SELECT 'oe_search' AS t, count(*) FROM catalogue.oe_search
UNION ALL SELECT 'oe_support_item', count(*) FROM catalogue.oe_support_item
UNION ALL SELECT 'oe_support', count(*) FROM catalogue.oe_support;

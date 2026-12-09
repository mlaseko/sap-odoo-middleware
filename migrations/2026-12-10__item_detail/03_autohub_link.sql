-- 03  Live SAP identity, stock and prices inside Parts_Catalog, read through a link (no copy, no sync).  (2026-12-10)
--
-- Why: Parts_Catalog's own SAP copies are stale (NeonAutoHubProducts / oitm.stock_on_hand last synced
-- 5 Dec 2026, oitm.sell_price_tzs last set 9 Aug 2026), and the Odoo website shop showed them.
-- The MolasAutoHub mirror (same Neon server, kept within minutes of SAP by the SAP-side sync) has the
-- current values. postgres_fdw lets the item reader (05) read them in the same query: one database
-- read per page, no API call, nothing copied.
--
-- What it creates:
--   extension postgres_fdw, server molas_autohub (database MolasAutoHub on this Neon server),
--   a user mapping for the role running this file (the owner of catalogue.item_detail),
--   schema autohub_live with three foreign tables, read-only by design:
--     "Products"            identity: ItemName, U_Item_Name, U_Article_No, U_MdlTEST, TotalOnHand, LastUpdated
--     "WarehouseInventory"  stock per warehouse: OnHand, IsCommitted, AvailableToSell, OnOrder, LastUpdated
--     "ItemPriceLists"      prices per SAP list (1 cost, 2/3/4 retail, 5 sister company), LastUpdatedUtc
--   Nobody else gets rights on autohub_live: apps read it only through catalogue.item_detail,
--   which never returns cost (list 1).
--
-- Before running: create a login on MolasAutoHub that can only read those three tables, e.g. in the
-- MolasAutoHub database:
--     CREATE ROLE catalogue_reader LOGIN PASSWORD '...';
--     GRANT USAGE ON SCHEMA public TO catalogue_reader;
--     GRANT SELECT ON public."Products", public."WarehouseInventory", public."ItemPriceLists" TO catalogue_reader;
-- Then run this file against Parts_Catalog as the database owner, giving the host and the login as psql variables
-- (host = the Neon endpoint host without "-pooler"; never commit the password):
--     psql "$PARTSCATALOG_NEON_URL" -v autohub_host=ep-xxxx.region.aws.neon.tech \
--          -v autohub_user=catalogue_reader -v autohub_password='...' -f 03_autohub_link.sql
-- Re-running updates the host and the password. The full contract: docs/ITEM_DATA.md.

\set ON_ERROR_STOP on

BEGIN;

CREATE EXTENSION IF NOT EXISTS postgres_fdw;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_foreign_server WHERE srvname = 'molas_autohub') THEN
    CREATE SERVER molas_autohub FOREIGN DATA WRAPPER postgres_fdw OPTIONS (dbname 'MolasAutoHub', port '5432', sslmode 'require');
  END IF;
END $$;

ALTER SERVER molas_autohub OPTIONS (SET dbname 'MolasAutoHub');
SELECT set_config('catalogue.autohub_host', :'autohub_host', true);
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_foreign_server s, unnest(s.srvoptions) o WHERE s.srvname = 'molas_autohub' AND o LIKE 'host=%') THEN
    EXECUTE format('ALTER SERVER molas_autohub OPTIONS (SET host %L)', current_setting('catalogue.autohub_host'));
  ELSE
    EXECUTE format('ALTER SERVER molas_autohub OPTIONS (ADD host %L)', current_setting('catalogue.autohub_host'));
  END IF;
END $$;

DROP USER MAPPING IF EXISTS FOR CURRENT_USER SERVER molas_autohub;
CREATE USER MAPPING FOR CURRENT_USER SERVER molas_autohub OPTIONS (user :'autohub_user', password :'autohub_password');

CREATE SCHEMA IF NOT EXISTS autohub_live;
COMMENT ON SCHEMA autohub_live IS 'MolasAutoHub mirror tables, read live through postgres_fdw (server molas_autohub). Read only through catalogue.item_detail. Contract: sap-odoo-middleware docs/ITEM_DATA.md.';
REVOKE ALL ON SCHEMA autohub_live FROM PUBLIC;

DROP FOREIGN TABLE IF EXISTS autohub_live."Products", autohub_live."WarehouseInventory", autohub_live."ItemPriceLists";
IMPORT FOREIGN SCHEMA public LIMIT TO ("Products", "WarehouseInventory", "ItemPriceLists")
  FROM SERVER molas_autohub INTO autohub_live;

COMMIT;

-- Check: one item, live (should match SAP within minutes)
SELECT "ItemCode", "U_MdlTEST", "TotalOnHand", "LastUpdated" FROM autohub_live."Products" ORDER BY "LastUpdated" DESC NULLS LAST LIMIT 3;

-- catalogue_media.oitm_image_file: product pictures kept inside Parts_Catalog, for parts whose picture has no other home.
-- The VIKA/DPA/Borsehung brand pictures can't be linked to directly: the brands' own storage refuses
-- other sites, and the Tantivy service that collected them runs on an office computer behind ngrok.
-- So the picture bytes live here, and the middleware serves them publicly at
--   GET /autohub/catalogue-images/{id}.jpg   (outside /api, so no API key; cached for a year)
-- oitm.image_url and oitm_image.url then point at that address.
-- A row's bytes never change: a new picture gets a new row (and a new id/address), so caches stay correct.
--
-- Own schema because sap_odoo_role (the middleware's role) may create schemas but not tables in public.
-- No foreign key to public.oitm for the same reason (no REFERENCES grant); oitm_id is the oitm row's id.
-- Additive and idempotent. Run against the Autohub Neon (Parts_Catalog) database as sap_odoo_role.

BEGIN;

CREATE SCHEMA IF NOT EXISTS catalogue_media;

CREATE TABLE IF NOT EXISTS catalogue_media.oitm_image_file (
    id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    oitm_id       INTEGER      NOT NULL,
    item_code     VARCHAR(50)  NULL,
    source        VARCHAR(50)  NOT NULL,
    content_type  TEXT         NOT NULL CHECK (content_type IN ('image/jpeg', 'image/png', 'image/webp')),
    byte_size     INTEGER      NOT NULL CHECK (byte_size > 0),
    sha1          CHAR(40)     NOT NULL,
    image         BYTEA        NOT NULL,
    original_url  TEXT         NULL,
    created_at    TIMESTAMPTZ  NOT NULL DEFAULT now(),
    UNIQUE (oitm_id, sha1)
);

CREATE INDEX IF NOT EXISTS ix_oitm_image_file_oitm ON catalogue_media.oitm_image_file (oitm_id);

COMMENT ON TABLE catalogue_media.oitm_image_file IS
  'Product picture bytes for parts with no other picture host (first use: Tantivy brand pictures for VIKA/DPA/Borsehung). '
  'Served by the middleware at /autohub/catalogue-images/{id}.jpg. Rows are immutable.';

-- Read access for the database owner (admin tools, backups of the app's data).
GRANT USAGE ON SCHEMA catalogue_media TO neondb_owner;
GRANT SELECT ON catalogue_media.oitm_image_file TO neondb_owner;

COMMIT;

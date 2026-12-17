-- Runs as the database owner, the way a user loads data.
\set ON_ERROR_STOP on
CREATE EXTENSION IF NOT EXISTS hstore;
CREATE EXTENSION IF NOT EXISTS citext;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS postgis;

CREATE COLLATION smoke_de_icu (provider = icu, locale = 'de-DE');
CREATE COLLATION smoke_en_libc (provider = libc, locale = 'en_US.utf8');

CREATE TABLE items (
  id bigint PRIMARY KEY,
  name_libc text COLLATE "en_US.utf8" NOT NULL,
  name_icu text COLLATE "und-x-icu" NOT NULL,
  name_de text COLLATE smoke_de_icu NOT NULL,
  name_en text COLLATE smoke_en_libc NOT NULL,
  email citext NOT NULL,
  attrs hstore,
  geom geometry(Point, 4326),
  embedding vector(3)
);

INSERT INTO items
SELECT i, s, s, s, s,
       lower(s) || '.' || i || '@Example.COM',
       hstore('k' || (i % 7), s),
       ST_SetSRID(ST_MakePoint(i % 360 - 180, i % 180 - 90), 4326),
       ARRAY[i % 13, i % 17, i % 19]::vector
FROM (
  SELECT i, w[1 + i % array_length(w, 1)] || ' ' || (i * 7919 % 10007) AS s
  FROM generate_series(1, 20000) AS i,
       (SELECT ARRAY['Äpfel', 'apfel', 'Apfel', 'Zebra', 'zebra', 'ß', 'ss', 'co-op',
                     'coop', 'Ølsen', 'Olsen', 'école', 'Ecole', 'ecole', '_x', 'X1',
                     'x10', 'x2', 'Ångström', 'angstrom', 'ﬁle', 'file', 'Ǆ', 'dž'] AS w) AS words
) AS src;

CREATE INDEX items_name_libc ON items (name_libc);
CREATE INDEX items_name_icu ON items (name_icu);
CREATE INDEX items_name_de ON items (name_de);
CREATE INDEX items_name_en ON items (name_en, id);
CREATE UNIQUE INDEX items_email ON items (email);
CREATE INDEX items_name_trgm ON items USING gin (name_icu gin_trgm_ops);
CREATE INDEX items_attrs ON items USING gin (attrs);
CREATE INDEX items_geom ON items USING gist (geom);
CREATE INDEX items_embedding ON items USING hnsw (embedding vector_l2_ops);
ANALYZE items;

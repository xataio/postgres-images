-- State that must not change when the image changes. Runs on database xata.
\set ON_ERROR_STOP on
SELECT 'ext', extname, extversion FROM pg_extension ORDER BY 2;
SELECT 'db', datname, datlocprovider, datcollate, datctype, coalesce(datcollversion, '-'),
       coalesce(pg_database_collation_actual_version(oid), '-')
FROM pg_database ORDER BY 2;
SELECT 'coll', collname, collprovider, coalesce(collversion, '-'),
       coalesce(pg_collation_actual_version(oid), '-')
FROM pg_collation
WHERE collname IN ('en_US.utf8', 'und-x-icu', 'smoke_de_icu', 'smoke_en_libc')
ORDER BY 2;
SELECT 'coll_mismatch', count(*) FROM pg_collation
WHERE collversion IS NOT NULL AND collversion IS DISTINCT FROM pg_collation_actual_version(oid);
SELECT 'rows', count(*) FROM items;
SELECT 'order_libc', md5(string_agg(name_libc, '|' ORDER BY name_libc, id)) FROM items;
SELECT 'order_icu', md5(string_agg(name_icu, '|' ORDER BY name_icu, id)) FROM items;
SELECT 'order_de', md5(string_agg(name_de, '|' ORDER BY name_de, id)) FROM items;
SELECT 'order_en', md5(string_agg(name_en, '|' ORDER BY name_en, id)) FROM items;
SELECT 'email', md5(string_agg(email::text, '|' ORDER BY email)) FROM items;
SELECT 'geom', md5(string_agg(ST_AsText(geom), '|' ORDER BY id)) FROM items;
SELECT 'vector', md5(string_agg(embedding::text, '|' ORDER BY id)) FROM items;
SELECT 'hstore', count(*) FROM items WHERE attrs ? 'k3';
SELECT 'trgm', count(*) FROM items WHERE name_icu % 'apfel 42';
SELECT 'bbox', count(*) FROM items WHERE geom && ST_MakeEnvelope(-10, -10, 10, 10, 4326);
SET enable_seqscan = off;
SET enable_sort = off;
SELECT 'idx_order_icu', md5(string_agg(name_icu, '|')) FROM (SELECT name_icu FROM items ORDER BY name_icu) s;
SELECT 'idx_order_libc', md5(string_agg(name_libc, '|')) FROM (SELECT name_libc FROM items ORDER BY name_libc) s;
SELECT 'idx_lookup', count(*) FROM items WHERE name_de BETWEEN 'a' AND 'f';

-- Apply as the schema owner after 004. Provision dbaas_catalog_importer as a
-- separate LOGIN without role memberships or ownership before this migration.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE TABLE dbaas.catalog_revisions (
    code text PRIMARY KEY,
    digest text NOT NULL CHECK (digest = encode(sha256(manifest), 'hex')),
    manifest bytea NOT NULL,
    engine text NOT NULL,
    engine_version text NOT NULL,
    spec jsonb NOT NULL,
    UNIQUE (code, digest)
);
ALTER TABLE dbaas.catalog_revisions ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER immutable_catalog_revision BEFORE UPDATE OR DELETE ON dbaas.catalog_revisions
    FOR EACH ROW EXECUTE FUNCTION dbaas.immutable();

-- Schema 1 uses compact ASCII JSON with lexically sorted keys and integer
-- numbers. Comparing the serialization also rejects duplicate object keys.
CREATE FUNCTION dbaas.canonical_catalog_json(value jsonb) RETURNS text
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE jsonb_typeof(value)
        WHEN 'object' THEN (
            SELECT '{' || coalesce(string_agg(to_jsonb(k)::text || ':' ||
                dbaas.canonical_catalog_json(v), ',' ORDER BY k COLLATE "C"), '') || '}'
            FROM jsonb_each(value) AS e(k, v)
        )
        WHEN 'array' THEN (
            SELECT '[' || coalesce(string_agg(dbaas.canonical_catalog_json(v), ',' ORDER BY n), '') || ']'
            FROM jsonb_array_elements(value) WITH ORDINALITY AS e(v, n)
        )
        WHEN 'number' THEN CASE WHEN value::text ~ '^-?(0|[1-9][0-9]*)$' THEN value::text END
        ELSE value::text
    END
$$;
REVOKE ALL ON FUNCTION dbaas.canonical_catalog_json(jsonb) FROM PUBLIC;

CREATE FUNCTION dbaas.import_catalog_revision(artifact bytea, expected_digest text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    doc jsonb;
    profile_code text;
    profile_spec jsonb;
    storage_class text;
    artifact_text text;
    previous bytea;
    keys constant text[] := ARRAY['schemaVersion', 'code', 'engine', 'engineVersion', 'capabilities', 'spec'];
BEGIN
    IF session_user <> 'dbaas_catalog_importer' THEN
        RAISE insufficient_privilege;
    END IF;
    IF artifact IS NULL OR octet_length(artifact) NOT BETWEEN 1 AND 65536 OR
       expected_digest IS DISTINCT FROM encode(sha256(artifact), 'hex') THEN
        RAISE EXCEPTION 'invalid catalog digest or size' USING ERRCODE = '22023';
    END IF;

    artifact_text := convert_from(artifact, 'UTF8');
    doc := artifact_text::jsonb;
    IF artifact_text COLLATE "C" !~ '^[ -~]+$' OR
       convert_to(dbaas.canonical_catalog_json(doc), 'UTF8') IS DISTINCT FROM artifact THEN
        RAISE EXCEPTION 'invalid canonical catalog JSON' USING ERRCODE = '22023';
    END IF;

    profile_code := doc->>'code';
    profile_spec := doc->'spec';
    storage_class := profile_spec #>> '{componentSpecs,0,volumeClaimTemplates,0,spec,storageClassName}';
    IF jsonb_typeof(doc) <> 'object' OR NOT (doc ?& keys) OR doc - keys <> '{}'::jsonb OR
       doc->'schemaVersion' <> '1'::jsonb OR jsonb_typeof(doc->'code') <> 'string' OR
       profile_code !~ '^[a-z][a-z0-9-]{0,62}@[1-9][0-9]{0,8}$' OR
       doc->'engine' <> '"postgresql"'::jsonb OR doc->'engineVersion' <> '"17.5.0"'::jsonb OR
       doc->'capabilities' <> '{"tls":"instance-v1"}'::jsonb OR
       jsonb_typeof(profile_spec) <> 'object' OR profile_spec->>'clusterDef' IS DISTINCT FROM 'postgresql' OR
       profile_spec->>'x-dbaas-tls' IS DISTINCT FROM 'instance-v1' OR
       jsonb_typeof(profile_spec->'componentSpecs') IS DISTINCT FROM 'array' OR
       jsonb_typeof(profile_spec->'componentSpecs'->0) IS DISTINCT FROM 'object' OR
       jsonb_typeof(profile_spec #> '{componentSpecs,0,volumeClaimTemplates,0,spec,storageClassName}') IS DISTINCT FROM 'string' OR
       storage_class IS NULL OR storage_class !~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' OR
       (profile_spec #- '{componentSpecs,0,volumeClaimTemplates,0,spec,storageClassName}') IS DISTINCT FROM
       '{"clusterDef":"postgresql","componentSpecs":[{"componentDef":"postgresql-17-1.0.2","name":"postgresql","replicas":1,"resources":{"limits":{"cpu":"500m","memory":"512Mi"},"requests":{"cpu":"500m","memory":"512Mi"}},"serviceVersion":"17.5.0","volumeClaimTemplates":[{"name":"data","spec":{"accessModes":["ReadWriteOnce"],"resources":{"requests":{"storage":"2Gi"}}}}]}],"topology":"replication","x-dbaas-tls":"instance-v1"}'::jsonb THEN
        RAISE EXCEPTION 'unsupported catalog schema or profile' USING ERRCODE = '22023';
    END IF;

    -- Serialize the check and insert for one revision. A competing import
    -- in READ COMMITTED reads the winner before attempting any write.
    PERFORM pg_advisory_xact_lock(hashtextextended(profile_code, 257005));
    SELECT manifest INTO previous FROM dbaas.catalog_revisions WHERE code = profile_code;
    IF FOUND THEN
        IF previous = artifact THEN RETURN false; END IF;
        RAISE EXCEPTION 'catalog revision already has different bytes' USING ERRCODE = '23505';
    END IF;

    BEGIN
        INSERT INTO dbaas.catalog_revisions (code, digest, manifest, engine, engine_version, spec)
            VALUES (profile_code, expected_digest, artifact, doc->>'engine', doc->>'engineVersion', profile_spec);
    EXCEPTION WHEN unique_violation THEN
        -- A REPEATABLE READ snapshot taken before the winning transaction
        -- cannot see its row after waiting. Restart the whole transaction;
        -- treating this as drift would mislabel an identical concurrent import.
        RAISE EXCEPTION 'concurrent catalog import requires transaction retry' USING ERRCODE = '40001';
    END;
    RETURN true;
END
$$;
REVOKE ALL ON FUNCTION dbaas.import_catalog_revision(bytea, text) FROM PUBLIC;
GRANT USAGE ON SCHEMA dbaas TO dbaas_catalog_importer;
GRANT EXECUTE ON FUNCTION dbaas.import_catalog_revision(bytea, text) TO dbaas_catalog_importer;

ALTER TABLE dbaas.offerings ADD COLUMN catalog_digest text,
    ADD FOREIGN KEY (code, catalog_digest) REFERENCES dbaas.catalog_revisions (code, digest);
ALTER TABLE dbaas.instances ADD COLUMN catalog_digest text,
    ADD FOREIGN KEY (offering_code, catalog_digest) REFERENCES dbaas.catalog_revisions (code, digest);

-- Publishing a new offering is a separate owner action. Project grants
-- continue through enable_revision under the existing API authorization.
CREATE FUNCTION dbaas.bind_catalog_offering() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    SELECT engine, engine_version, spec INTO NEW.engine, NEW.engine_version, NEW.spec
    FROM dbaas.catalog_revisions WHERE code = NEW.code AND digest = NEW.catalog_digest;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'catalog revision unavailable for offering' USING ERRCODE = '23503';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER bind_catalog_offering BEFORE INSERT ON dbaas.offerings
    FOR EACH ROW WHEN (NEW.catalog_digest IS NOT NULL) EXECUTE FUNCTION dbaas.bind_catalog_offering();
CREATE TRIGGER immutable_catalog_binding BEFORE UPDATE OF catalog_digest ON dbaas.offerings
    FOR EACH ROW EXECUTE FUNCTION dbaas.immutable();

-- All instance writers, including API binaries using the old INSERT, pin
-- the published artifact along with the existing immutable spec snapshot.
CREATE FUNCTION dbaas.pin_instance_catalog_revision() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    published dbaas.offerings%ROWTYPE;
BEGIN
    SELECT * INTO published FROM dbaas.offerings WHERE code = NEW.offering_code;
    IF (NEW.catalog_digest IS NOT NULL AND NEW.catalog_digest IS DISTINCT FROM published.catalog_digest)
        OR (published.catalog_digest IS NOT NULL AND
            (NEW.engine, NEW.engine_version, NEW.spec) IS DISTINCT FROM
            (published.engine, published.engine_version, published.spec)) THEN
        RAISE EXCEPTION 'instance does not match published catalog revision' USING ERRCODE = '23514';
    END IF;
    NEW.catalog_digest := published.catalog_digest;
    RETURN NEW;
END
$$;
CREATE TRIGGER pin_instance_catalog_revision BEFORE INSERT ON dbaas.instances
    FOR EACH ROW EXECUTE FUNCTION dbaas.pin_instance_catalog_revision();
REVOKE ALL ON FUNCTION dbaas.bind_catalog_offering(), dbaas.pin_instance_catalog_revision() FROM PUBLIC;
COMMIT;

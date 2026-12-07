-- Local supervised proof gate. Existing descriptors remain recovery fences.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE SEQUENCE dbaas.connection_binding_epoch AS bigint;
CREATE TABLE dbaas.connection_bindings (
    epoch bigint PRIMARY KEY DEFAULT nextval('dbaas.connection_binding_epoch'::regclass),
    revoked_epoch bigint CHECK (revoked_epoch > epoch),
    placement_id uuid NOT NULL REFERENCES dbaas.placements,
    project_id uuid NOT NULL,
    instance_id uuid NOT NULL,
    revision text NOT NULL CHECK (revision COLLATE "C" ~ '^[a-f0-9]{64}$'),
    remote_uid text NOT NULL CHECK (remote_uid <> ''),
    prober oid NOT NULL,
    host text NOT NULL CHECK (length(host) <= 253
        AND host COLLATE "C" ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*\.[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'),
    port integer NOT NULL CHECK (port BETWEEN 1 AND 65535),
    approved_address inet NOT NULL CHECK (masklen(approved_address) = CASE family(approved_address) WHEN 4 THEN 32 ELSE 128 END),
    target_database text NOT NULL CHECK (target_database COLLATE "C" ~ '^[a-z_][a-z0-9_]{0,62}$'),
    app_role text NOT NULL CHECK (app_role COLLATE "C" ~ '^[a-z_][a-z0-9_]{0,62}$'),
    target_id uuid NOT NULL,
    -- References identify immutable versions in the owner's fixture. Never
    -- reissue a reference, even when reenrolling the same underlying material.
    ca_ref uuid UNIQUE NOT NULL,
    broker_ref uuid UNIQUE NOT NULL,
    ca_sha256 text NOT NULL CHECK (ca_sha256 COLLATE "C" ~ '^[a-f0-9]{64}$'),
    leaf_sha256 text NOT NULL CHECK (leaf_sha256 COLLATE "C" ~ '^[a-f0-9]{64}$'),
    credential_until timestamptz NOT NULL CHECK (isfinite(credential_until))
);
ALTER TABLE dbaas.connection_bindings ENABLE ROW LEVEL SECURITY;
ALTER SEQUENCE dbaas.connection_binding_epoch OWNED BY dbaas.connection_bindings.epoch;
CREATE UNIQUE INDEX connection_binding_current ON dbaas.connection_bindings(placement_id) WHERE revoked_epoch IS NULL;

CREATE TABLE dbaas.connection_proofs (
    placement_id uuid PRIMARY KEY REFERENCES dbaas.placements,
    epoch bigint NOT NULL REFERENCES dbaas.connection_bindings,
    attempt uuid NOT NULL UNIQUE,
    enqueue_order bigint NOT NULL,
    generation bigint NOT NULL CHECK (generation > 0),
    started_at timestamptz NOT NULL CHECK (isfinite(started_at)),
    expires_at timestamptz CHECK (isfinite(expires_at) AND expires_at > started_at
        AND expires_at <= started_at + interval '5 minutes')
);

ALTER TABLE dbaas.connection_proofs ENABLE ROW LEVEL SECURITY;

-- Select the latest row before filtering. A pending or untrusted operation
-- must not fall back to an older successful observation.
CREATE VIEW dbaas.connection_proof_observations AS
SELECT latest.* FROM (
    SELECT DISTINCT ON (placement_id) placement_id, remote_uid, enqueue_order,
        generation, observed_at, created_at, state, enqueue_order_trusted, observed_generation
    FROM dbaas.operations ORDER BY placement_id, enqueue_order DESC
) latest
WHERE enqueue_order_trusted AND state = 'succeeded'
    AND generation > 0 AND generation = observed_generation
    AND isfinite(observed_at) AND observed_at >= created_at;

CREATE FUNCTION dbaas.connection_prober_is_dedicated(login_oid oid) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT EXISTS (
        SELECT FROM pg_roles r
        WHERE r.oid = login_oid AND r.rolcanlogin AND r.rolname NOT IN
            ('dbaas_api', 'dbaas_worker', 'dbaas_catalog_importer', 'dbaas_backup_writer', 'dbaas_restore_operator')
          AND NOT (r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls)
          AND NOT EXISTS (SELECT FROM pg_auth_members m WHERE m.member = r.oid)
          AND NOT EXISTS (SELECT FROM pg_database d WHERE d.datname = current_database() AND d.datdba = r.oid)
          AND NOT EXISTS (SELECT FROM pg_namespace n WHERE n.nspname = 'dbaas' AND n.nspowner = r.oid)
    );
$$;

-- Match enqueue and owner publication: instance, placement, then proof state.
-- Never lock operation rows: Record acquires those before the placement.
CREATE FUNCTION dbaas.lock_connection_placement(p uuid, inst uuid, pl uuid) RETURNS boolean
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'connection proof writes require read committed';
    END IF;
    PERFORM 1 FROM dbaas.instances i WHERE i.id = inst AND i.project_id = p FOR NO KEY UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM dbaas.placements a WHERE a.id = pl AND a.instance_id = inst AND a.project_id = p
        FOR NO KEY UPDATE;
    RETURN FOUND;
END
$$;

-- Owner-only enrollment after verifying the external target, materials and ACL.
-- An active enrollment must first be invalidated in a committed transaction.
CREATE FUNCTION dbaas.enroll_connection_binding(
    p uuid, inst uuid, pl uuid, expected_revision text, uid text, prober_login regrole,
    hostname text, target_port integer, db text, app text, identity uuid,
    ca_version uuid, credential_version uuid, ca_digest text, leaf_digest text, valid_until timestamptz, approved_ip inet
) RETURNS bigint
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE new_epoch bigint;
BEGIN
    IF NOT dbaas.lock_connection_placement(p, inst, pl)
        OR NOT dbaas.connection_prober_is_dedicated(prober_login::oid)
        OR valid_until <= clock_timestamp()
        OR NOT EXISTS (
            SELECT FROM dbaas.placements a JOIN dbaas.instances i ON i.id = a.instance_id
            JOIN dbaas.catalog_revisions cr ON (cr.code, cr.digest) = (i.catalog_code, i.catalog_digest)
            WHERE a.id = pl AND a.phase IN ('assigned', 'serving') AND a.remote_uid = uid
              AND cr.digest = expected_revision AND cr.engine = 'postgresql' AND cr.engine_version = '17.5.0'
        ) OR EXISTS (SELECT FROM dbaas.connection_bindings b WHERE b.placement_id = pl AND b.revoked_epoch IS NULL)
    THEN
        RAISE EXCEPTION 'connection binding not eligible for enrollment';
    END IF;
    INSERT INTO dbaas.connection_bindings(placement_id, project_id, instance_id, revision, remote_uid, prober,
        host, port, target_database, app_role, target_id, ca_ref, broker_ref, ca_sha256, leaf_sha256, credential_until, approved_address)
    VALUES (pl, p, inst, expected_revision, uid, prober_login::oid, hostname, target_port, db, app, identity,
        ca_version, credential_version, ca_digest, leaf_digest, valid_until, approved_ip)
    RETURNING epoch INTO new_epoch;
    RETURN new_epoch;
END
$$;

CREATE FUNCTION dbaas.invalidate_connection_binding(p uuid, inst uuid, pl uuid, expected_epoch bigint) RETURNS boolean
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NOT dbaas.lock_connection_placement(p, inst, pl) THEN RETURN false; END IF;
    UPDATE dbaas.connection_bindings b SET revoked_epoch = nextval('dbaas.connection_binding_epoch'::regclass)
    WHERE b.placement_id = pl AND b.epoch = expected_epoch AND b.revoked_epoch IS NULL;
    RETURN FOUND;
END
$$;

-- Called by the two prober functions after taking the placement locks.
CREATE FUNCTION dbaas.live_connection_binding(p uuid, inst uuid, pl uuid) RETURNS dbaas.connection_bindings
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT b.* FROM dbaas.connection_bindings b
    JOIN dbaas.instances i ON (i.id, i.project_id, i.catalog_digest) = (b.instance_id, b.project_id, b.revision)
    JOIN dbaas.placements a ON (a.id, a.instance_id, a.project_id, a.remote_uid)
        = (b.placement_id, b.instance_id, b.project_id, b.remote_uid)
    WHERE b.project_id = p AND b.instance_id = inst AND b.placement_id = pl AND b.revoked_epoch IS NULL
        AND a.phase IN ('assigned', 'serving') AND b.prober = (SELECT r.oid FROM pg_roles r WHERE r.rolname = session_user)
        AND dbaas.connection_prober_is_dedicated(b.prober);
$$;

CREATE FUNCTION dbaas.begin_connection_probe(p uuid, inst uuid, pl uuid)
RETURNS TABLE(attempt uuid, remote_uid text, host text, port integer, target_database text, app_role text,
    target_id uuid, ca_ref uuid, broker_ref uuid, ca_sha256 text, leaf_sha256 text, approved_address text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    b dbaas.connection_bindings;
    obs dbaas.connection_proof_observations;
    started timestamptz;
    token uuid;
BEGIN
    -- Scope before locking, then recheck after any concurrent change.
    b := dbaas.live_connection_binding(p, inst, pl);
    IF b.epoch IS NULL OR NOT dbaas.lock_connection_placement(p, inst, pl) THEN RETURN; END IF;
    b := dbaas.live_connection_binding(p, inst, pl);
    SELECT * INTO obs FROM dbaas.connection_proof_observations o WHERE o.placement_id = pl;
    started := clock_timestamp();
    IF b.epoch IS NULL OR b.credential_until <= started OR obs.placement_id IS NULL
        OR obs.remote_uid IS DISTINCT FROM b.remote_uid
        OR obs.observed_at NOT BETWEEN started - interval '5 minutes' AND started
    THEN RETURN; END IF;

    token := gen_random_uuid();
    INSERT INTO dbaas.connection_proofs(placement_id, epoch, attempt, enqueue_order, generation, started_at)
        VALUES (pl, b.epoch, token, obs.enqueue_order, obs.generation, started)
    ON CONFLICT (placement_id) DO UPDATE SET epoch = excluded.epoch, attempt = excluded.attempt,
        enqueue_order = excluded.enqueue_order, generation = excluded.generation,
        started_at = excluded.started_at, expires_at = NULL;

    RETURN QUERY SELECT token, b.remote_uid, b.host, b.port, b.target_database, b.app_role,
        b.target_id, b.ca_ref, b.broker_ref, b.ca_sha256, b.leaf_sha256, host(b.approved_address);
END
$$;

CREATE FUNCTION dbaas.finish_connection_probe(p uuid, inst uuid, pl uuid, token uuid, chain_until timestamptz)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    b dbaas.connection_bindings;
    proof dbaas.connection_proofs;
    obs dbaas.connection_proof_observations;
    checked_at timestamptz;
    deadline timestamptz;
BEGIN
    b := dbaas.live_connection_binding(p, inst, pl);
    IF b.epoch IS NULL OR NOT dbaas.lock_connection_placement(p, inst, pl) THEN RETURN false; END IF;
    b := dbaas.live_connection_binding(p, inst, pl);
    SELECT * INTO proof FROM dbaas.connection_proofs f WHERE f.placement_id = pl AND f.attempt = token;
    SELECT * INTO obs FROM dbaas.connection_proof_observations o WHERE o.placement_id = pl;
    checked_at := clock_timestamp();
    deadline := least(proof.started_at + interval '5 minutes', b.credential_until, chain_until);
    IF b.epoch IS NULL OR proof.attempt IS NULL OR proof.epoch <> b.epoch OR proof.expires_at IS NOT NULL
        OR obs.enqueue_order IS DISTINCT FROM proof.enqueue_order OR obs.generation IS DISTINCT FROM proof.generation
        OR obs.remote_uid IS DISTINCT FROM b.remote_uid
        OR obs.observed_at NOT BETWEEN checked_at - interval '5 minutes' AND checked_at
        OR checked_at < proof.started_at OR checked_at >= proof.started_at + interval '30 seconds'
        OR isfinite(chain_until) IS NOT TRUE OR deadline <= checked_at
    THEN RETURN false; END IF;

    INSERT INTO dbaas.connection_descriptors(placement_id, remote_uid, host, port, broker_ref, ca_ref)
        VALUES (pl, b.remote_uid, b.host, b.port, b.broker_ref, b.ca_ref)
    ON CONFLICT (placement_id) DO UPDATE SET remote_uid = excluded.remote_uid, host = excluded.host,
        port = excluded.port, broker_ref = excluded.broker_ref, ca_ref = excluded.ca_ref;
    UPDATE dbaas.placements SET phase = 'serving' WHERE id = pl AND phase = 'assigned';
    UPDATE dbaas.connection_proofs SET expires_at = deadline WHERE placement_id = pl;
    INSERT INTO dbaas.access_audit(project_id, issuer, subject, action, resource)
        VALUES (p, 'database-role', session_user, 'attest_connection', inst::text);
    IF clock_timestamp() >= least(deadline, proof.started_at + interval '30 seconds') THEN
        RAISE EXCEPTION 'connection attempt expired during publication';
    END IF;
    RETURN true;
END
$$;

CREATE OR REPLACE FUNCTION dbaas.connection_access(p uuid, inst uuid)
RETURNS TABLE(decision text, host text, port integer, broker_ref uuid, ca_ref uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    i text := current_setting('dbaas.issuer', true);
    s text := current_setting('dbaas.subject', true);
    result record;
BEGIN
    -- One snapshot covers the reader grant, proof, observation and descriptor.
    SELECT candidate.descriptor, candidate.valid_through INTO result
    FROM dbaas.connection_readers reader
    JOIN dbaas.instances ins ON ins.project_id = reader.project_id AND ins.id = inst
    LEFT JOIN LATERAL (
        SELECT cd AS descriptor, least(f.expires_at, b.credential_until, o.observed_at + interval '5 minutes') AS valid_through
        FROM dbaas.placements pl
        JOIN dbaas.connection_bindings b ON (b.placement_id, b.project_id, b.instance_id, b.remote_uid, b.revision)
            = (pl.id, pl.project_id, pl.instance_id, pl.remote_uid, ins.catalog_digest)
        JOIN dbaas.connection_descriptors cd ON (cd.placement_id, cd.remote_uid, cd.host, cd.port, cd.broker_ref, cd.ca_ref)
            = (b.placement_id, b.remote_uid, b.host, b.port, b.broker_ref, b.ca_ref)
        JOIN dbaas.connection_proofs f ON (f.placement_id, f.epoch) = (pl.id, b.epoch)
        JOIN dbaas.connection_proof_observations o ON o.placement_id = pl.id
            AND o.remote_uid = b.remote_uid AND o.generation = f.generation AND o.enqueue_order >= f.enqueue_order
        CROSS JOIN LATERAL (
            SELECT clock_timestamp() AS checked_at WHERE f.expires_at IS NOT NULL OFFSET 0
        ) decision_time
        WHERE pl.project_id = p AND pl.instance_id = inst AND pl.phase = 'serving'
            AND b.revoked_epoch IS NULL AND dbaas.connection_prober_is_dedicated(b.prober)
            AND decision_time.checked_at >= f.started_at
            AND decision_time.checked_at < least(f.expires_at, b.credential_until)
            AND o.observed_at BETWEEN decision_time.checked_at - interval '5 minutes' AND decision_time.checked_at
            AND NOT EXISTS (
                SELECT FROM dbaas.operations later WHERE later.placement_id = pl.id
                  AND later.enqueue_order > f.enqueue_order AND later.enqueue_order_trusted
                  AND (later.state = 'blocked' OR
                       (later.generation IS NOT NULL AND later.generation <> f.generation))
            )
    ) candidate ON true
    WHERE reader.project_id = p AND reader.issuer = i AND reader.subject = s;
    IF NOT FOUND THEN RETURN; END IF;
    IF (result.descriptor).placement_id IS NULL THEN
        RETURN QUERY SELECT 'pending'::text, NULL::text, NULL::integer, NULL::uuid, NULL::uuid;
        RETURN;
    END IF;
    BEGIN
        INSERT INTO dbaas.access_audit(project_id, issuer, subject, action, resource)
            VALUES (p, i, s, 'read_connection', inst::text);
        -- Roll back the success audit if its insert waited beyond eligibility.
        IF clock_timestamp() >= result.valid_through THEN
            RAISE EXCEPTION USING ERRCODE = 'P0409', MESSAGE = 'connection proof expired while auditing';
        END IF;
    EXCEPTION WHEN SQLSTATE 'P0409' THEN
        RETURN QUERY SELECT 'pending'::text, NULL::text, NULL::integer, NULL::uuid, NULL::uuid;
        RETURN;
    END;
    RETURN QUERY SELECT 'available'::text, (result.descriptor).host, (result.descriptor).port,
        (result.descriptor).broker_ref, (result.descriptor).ca_ref;
END
$$;

REVOKE ALL ON dbaas.connection_bindings, dbaas.connection_proofs, dbaas.connection_proof_observations
    FROM PUBLIC, dbaas_api, dbaas_worker, dbaas_catalog_importer, dbaas_backup_writer, dbaas_restore_operator;
REVOKE ALL ON SEQUENCE dbaas.connection_binding_epoch
    FROM PUBLIC, dbaas_api, dbaas_worker, dbaas_catalog_importer, dbaas_backup_writer, dbaas_restore_operator;
REVOKE ALL ON FUNCTION dbaas.connection_prober_is_dedicated(oid),
    dbaas.lock_connection_placement(uuid, uuid, uuid),
    dbaas.enroll_connection_binding(uuid, uuid, uuid, text, text, regrole, text, integer, text, text, uuid, uuid, uuid, text, text, timestamptz, inet),
    dbaas.invalidate_connection_binding(uuid, uuid, uuid, bigint),
    dbaas.live_connection_binding(uuid, uuid, uuid),
    dbaas.begin_connection_probe(uuid, uuid, uuid),
    dbaas.finish_connection_probe(uuid, uuid, uuid, uuid, timestamptz)
    FROM PUBLIC, dbaas_api, dbaas_worker, dbaas_catalog_importer, dbaas_backup_writer, dbaas_restore_operator;
COMMIT;

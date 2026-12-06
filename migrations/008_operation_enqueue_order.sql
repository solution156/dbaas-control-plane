-- Apply after 007, before starting the API that reads enqueue_order.
BEGIN;
SET LOCAL lock_timeout = '5s';

ALTER TABLE dbaas.operations ADD COLUMN enqueue_order bigint,
    ADD COLUMN enqueue_order_trusted boolean;
CREATE SEQUENCE dbaas.operation_enqueue_order AS bigint CACHE 1
    OWNED BY dbaas.operations.enqueue_order;
REVOKE ALL ON SEQUENCE dbaas.operation_enqueue_order FROM PUBLIC, dbaas_api, dbaas_worker;

-- The exclusive table lock lasts through commit. Backfill only the new
-- columns, without replaying worker transitions or their side effects.
-- Historical timestamps supply display order. A placement with more than one
-- historical operation has no provable latest operation until a new enqueue.
ALTER TABLE dbaas.operations DISABLE TRIGGER validate_operation;
ALTER TABLE dbaas.operations DISABLE TRIGGER record_observation;
WITH history AS (
    SELECT id, row_number() OVER (ORDER BY created_at, id) AS enqueue_order,
        count(*) OVER (PARTITION BY placement_id) = 1 AS enqueue_order_trusted
    FROM dbaas.operations
)
UPDATE dbaas.operations o SET enqueue_order = history.enqueue_order,
    enqueue_order_trusted = history.enqueue_order_trusted
FROM history WHERE o.id = history.id;
ALTER TABLE dbaas.operations ENABLE TRIGGER validate_operation;
ALTER TABLE dbaas.operations ENABLE TRIGGER record_observation;
SELECT setval('dbaas.operation_enqueue_order'::regclass, coalesce(max(enqueue_order), 1), count(*) > 0)
FROM dbaas.operations;
ALTER TABLE dbaas.operations ALTER COLUMN enqueue_order SET NOT NULL,
    ALTER COLUMN enqueue_order_trusted SET NOT NULL;

CREATE OR REPLACE FUNCTION dbaas.operation_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF current_setting('dbaas.contract', true) IS DISTINCT FROM '2' THEN
        RAISE EXCEPTION 'v2 writer required';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.state <> 'pending' OR NEW.fence <> 0 OR NEW.lease_until IS NOT NULL THEN
            RAISE EXCEPTION 'invalid initial operation';
        END IF;
        -- Hold the instance lock through commit so concurrent inserts for
        -- this instance cannot allocate sequence values out of enqueue order.
        PERFORM 1 FROM dbaas.instances WHERE id = NEW.instance_id FOR NO KEY UPDATE;
        SELECT id, remote_uid INTO STRICT NEW.placement_id, NEW.remote_uid
            FROM dbaas.placements WHERE instance_id = NEW.instance_id
              AND cluster_id = NEW.cluster_id AND phase <> 'retired' FOR SHARE;
        IF NEW.op_type = 'RECONCILE' AND NEW.remote_uid IS NULL THEN
            RAISE EXCEPTION 'no known UID to reconcile';
        END IF;
        NEW.enqueue_order := nextval('dbaas.operation_enqueue_order'::regclass);
        NEW.enqueue_order_trusted := true;
    ELSIF OLD.enqueue_order IS DISTINCT FROM NEW.enqueue_order
        OR OLD.enqueue_order_trusted IS DISTINCT FROM NEW.enqueue_order_trusted
        OR OLD.state IN ('succeeded', 'blocked') OR (
        (OLD.state IN ('pending', 'provisioning') AND NEW.state = 'provisioning' AND NEW.fence = OLD.fence + 1
           AND coalesce(OLD.lease_until <= clock_timestamp(), true) AND NEW.lease_until > clock_timestamp()) OR
        (OLD.state = 'provisioning' AND NEW.state IN ('provisioning', 'blocked', 'succeeded') AND NEW.fence = OLD.fence
           AND OLD.lease_until > clock_timestamp() AND NEW.lease_until IS NULL)
    ) IS NOT TRUE THEN
        RAISE EXCEPTION 'invalid operation transition';
    END IF;
    RETURN NEW;
END
$$;

DROP INDEX dbaas.operations_latest_placement;
CREATE UNIQUE INDEX operations_latest_placement ON dbaas.operations (placement_id, enqueue_order DESC);

-- The newest row is selected before checking trust, with no fallback to an
-- older success. SECURITY INVOKER keeps instance reads under operation RLS.
CREATE FUNCTION dbaas.placement_observation(placement uuid, uid text, checked_at timestamptz DEFAULT statement_timestamp())
RETURNS TABLE(runtime text, observed_at timestamptz, ready boolean)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE
        WHEN o.state = 'blocked' OR o.observed_at IS NULL
             OR o.remote_uid IS DISTINCT FROM nullif(uid, '') THEN 'unknown'
        WHEN o.observed_at < checked_at - interval '5 minutes' THEN 'stale'
        WHEN o.state = 'succeeded' AND o.generation > 0 AND o.generation = o.observed_generation THEN 'operator_ready'
        WHEN o.generation IS NOT NULL THEN 'converging'
        ELSE 'unknown'
    END, o.observed_at,
        o.state = 'succeeded' AND o.remote_uid = nullif(uid, '')
        AND o.observed_at >= checked_at - interval '5 minutes'
    FROM (
        SELECT op.state, op.remote_uid, op.observed_at, op.generation, op.observed_generation, op.enqueue_order_trusted
        FROM dbaas.operations op WHERE op.placement_id = placement ORDER BY op.enqueue_order DESC LIMIT 1
    ) o
    WHERE o.enqueue_order_trusted;
$$;
-- A fresh, trusted legacy success can gate an existing descriptor even when
-- it predates the generation fields required for operator_ready.
REVOKE ALL ON FUNCTION dbaas.placement_observation(uuid, text, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION dbaas.placement_observation(uuid, text, timestamptz) TO dbaas_api;

CREATE OR REPLACE FUNCTION dbaas.connection_access(p uuid, inst uuid)
RETURNS TABLE(decision text, host text, port integer, broker_ref uuid, ca_ref uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    i text := current_setting('dbaas.issuer', true);
    s text := current_setting('dbaas.subject', true);
    d dbaas.connection_descriptors;
BEGIN
    -- Read the grant, instance and descriptor from one READ COMMITTED
    -- snapshot; never combine an old grant with a newly visible descriptor.
    SELECT candidate.* INTO d
    FROM dbaas.connection_readers reader
    JOIN dbaas.instances ins ON ins.project_id = reader.project_id AND ins.id = inst
    LEFT JOIN LATERAL (
        SELECT cd.*
        FROM dbaas.placements pl JOIN dbaas.connection_descriptors cd
          ON cd.placement_id = pl.id AND cd.remote_uid = pl.remote_uid
        JOIN LATERAL dbaas.placement_observation(pl.id, pl.remote_uid, clock_timestamp()) o ON o.ready
        WHERE pl.project_id = p AND pl.instance_id = inst AND pl.phase = 'serving'
    ) candidate ON true
    WHERE reader.project_id = p AND reader.issuer = i AND reader.subject = s;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    IF d.placement_id IS NULL THEN
        RETURN QUERY SELECT 'pending'::text, NULL::text, NULL::integer, NULL::uuid, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO dbaas.access_audit(project_id, issuer, subject, action, resource)
        VALUES (p, i, s, 'read_connection', inst::text);
    RETURN QUERY SELECT 'available'::text, d.host, d.port, d.broker_ref, d.ca_ref;
END
$$;

REVOKE SELECT ON dbaas.instances FROM dbaas_api;
-- Keep the scoped identity used by the DB-02 direct operation INSERT probe
-- so its rejection still tests the write policy.
GRANT SELECT (id, project_id, tenant_id, cluster_id, name, offering_code, revision, catalog_digest)
    ON dbaas.instances TO dbaas_api;
COMMIT;

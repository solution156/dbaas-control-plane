-- Allow a new GET-only RECONCILE to inspect an uncertain blocked CREATE.
-- Migration 008's ordering, security definer and lease guards stay intact.
-- Deploy only with a Worker that guarantees RECONCILE never POSTs.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL search_path = pg_catalog, pg_temp;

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
        PERFORM 1 FROM dbaas.instances WHERE id = NEW.instance_id FOR NO KEY UPDATE;
        SELECT id, remote_uid INTO STRICT NEW.placement_id, NEW.remote_uid
            FROM dbaas.placements WHERE instance_id = NEW.instance_id
              AND cluster_id = NEW.cluster_id AND phase <> 'retired' FOR SHARE;
        IF NEW.op_type = 'RECONCILE' AND NEW.remote_uid IS NULL AND NOT EXISTS (
            SELECT FROM dbaas.operations prior
            JOIN dbaas.reservations reservation ON reservation.instance_id = prior.instance_id
            JOIN dbaas.placements placement ON placement.id = prior.placement_id
            WHERE prior.instance_id = NEW.instance_id AND prior.placement_id = NEW.placement_id
              AND prior.op_type = 'CREATE' AND prior.state = 'blocked' AND prior.remote_uid IS NULL
              AND NOT prior.no_write AND reservation.phase = 'held' AND placement.phase = 'assigned'
        ) THEN
            RAISE EXCEPTION 'no eligible uncertain create to inspect';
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
COMMIT;

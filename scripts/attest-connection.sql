-- Historical 001–008 workflow only. On 009 use cmd/connection-probe.
-- Descriptor stores opaque references, never a password, token, kube Secret or URI.
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout='5s';
DO $$
BEGIN
    IF to_regclass('dbaas.connection_bindings') IS NOT NULL THEN
        RAISE EXCEPTION 'legacy attestation is disabled; use connection-probe';
    END IF;
END $$;
CREATE TEMP TABLE expected ON COMMIT DROP AS SELECT :'project_id'::uuid AS project_id,:'instance_id'::uuid AS instance_id,:'placement_id'::uuid AS placement_id,:'remote_uid'::text AS uid;
DO $$
DECLARE
    target dbaas.placements;
BEGIN
    -- Match the enqueue lock order and keep new operations out until commit.
    PERFORM 1 FROM dbaas.instances i JOIN pg_temp.expected e
      ON (i.id, i.project_id) = (e.instance_id, e.project_id)
      FOR NO KEY UPDATE OF i;
    SELECT p.* INTO STRICT target FROM dbaas.placements p JOIN pg_temp.expected e
      ON (p.id, p.project_id, p.instance_id, p.remote_uid) = (e.placement_id, e.project_id, e.instance_id, e.uid)
      WHERE p.phase IN ('assigned', 'serving') FOR NO KEY UPDATE OF p;

    -- Workers can hold operation locks before updating the placement. Read
    -- committed state after both locks without waiting for any operation lock.
    IF (SELECT ready FROM dbaas.placement_observation(target.id, target.remote_uid, clock_timestamp())) IS NOT TRUE THEN
        RAISE EXCEPTION 'placement not ready for owner attestation';
    END IF;
    UPDATE dbaas.placements SET phase='serving' WHERE id=target.id;
END $$;
INSERT INTO dbaas.connection_descriptors SELECT placement_id,uid,:'verified_hostname',:'verified_port'::integer,:'broker_ref'::uuid,:'ca_ref'::uuid FROM pg_temp.expected;
INSERT INTO dbaas.access_audit(project_id,issuer,subject,action,resource) SELECT project_id,'database-role',session_user,'attest_connection',instance_id::text FROM pg_temp.expected;
COMMIT;

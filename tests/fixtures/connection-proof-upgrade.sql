-- The same stored descriptor and audit that qualified on 008 survive 009.
BEGIN;
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM dbaas.connection_descriptors cd
        JOIN dbaas.placements p ON p.id = cd.placement_id AND p.remote_uid = cd.remote_uid
        WHERE p.instance_id = '40000000-0000-4000-8000-000000000001' AND p.phase = 'serving'
          AND cd.host = 'database.fixture.invalid' AND cd.port = 5432)
        OR EXISTS (SELECT FROM dbaas.connection_proofs) OR EXISTS (SELECT FROM dbaas.connection_bindings)
    THEN RAISE EXCEPTION 'unexpected migration of legacy descriptors'; END IF;
END $$;
SET LOCAL ROLE dbaas_api;
SELECT set_config('dbaas.issuer', 'https://idp.example.invalid', true), set_config('dbaas.subject', 'alice', true);
DO $$
BEGIN
    IF (SELECT decision FROM dbaas.connection_access('10000000-0000-4000-8000-000000000001',
        '40000000-0000-4000-8000-000000000001')) IS DISTINCT FROM 'pending'
    THEN RAISE EXCEPTION 'legacy descriptor qualified without proof'; END IF;
END $$;
SELECT set_config('dbaas.subject', 'viewer', true);
DO $$
BEGIN
    IF EXISTS (SELECT FROM dbaas.connection_access('10000000-0000-4000-8000-000000000001',
        '40000000-0000-4000-8000-000000000001'))
    THEN RAISE EXCEPTION 'viewer without broker permission'; END IF;
END $$;
RESET ROLE;
DO $$
BEGIN
    IF (SELECT count(*) FROM dbaas.access_audit WHERE action = 'read_connection' AND subject = 'alice') <> 1
    THEN RAISE EXCEPTION 'denial emitted a success audit'; END IF;
END $$;
ROLLBACK;

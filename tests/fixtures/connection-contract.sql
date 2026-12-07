-- Disposable 008 control. Keep the rows only when preparing the 009 upgrade.
BEGIN;
CREATE TEMP TABLE connection_fixture AS SELECT p.id,p.instance_id,p.remote_uid,p.project_id FROM dbaas.placements p JOIN dbaas.operations o ON o.placement_id=p.id WHERE o.state='succeeded' AND p.instance_id='40000000-0000-4000-8000-000000000001';
UPDATE dbaas.placements SET phase='serving' WHERE id IN (SELECT id FROM connection_fixture);
INSERT INTO dbaas.connection_descriptors SELECT id,remote_uid,'database.fixture.invalid',5432,gen_random_uuid(),gen_random_uuid() FROM connection_fixture;
INSERT INTO dbaas.connection_readers SELECT project_id,issuer,subject FROM dbaas.project_principals WHERE subject='alice';
SET LOCAL ROLE dbaas_api;
SELECT set_config('dbaas.issuer','https://idp.example.invalid',true),set_config('dbaas.subject','alice',true);
DO $$ BEGIN IF (SELECT decision FROM dbaas.connection_access('10000000-0000-4000-8000-000000000001','40000000-0000-4000-8000-000000000001')) IS DISTINCT FROM 'available' THEN RAISE EXCEPTION 'descriptor unavailable'; END IF; END $$;
SELECT set_config('dbaas.subject','viewer',true);
DO $$ BEGIN IF EXISTS(SELECT FROM dbaas.connection_access('10000000-0000-4000-8000-000000000001','40000000-0000-4000-8000-000000000001')) THEN RAISE EXCEPTION 'viewer without broker permission'; END IF; END $$;
RESET ROLE;
DO $$ BEGIN IF (SELECT count(*) FROM dbaas.access_audit WHERE action='read_connection' AND subject='alice')<>1 THEN RAISE EXCEPTION 'missing descriptor audit'; END IF; END $$;
\if :{?wp2_keep_connection_fixture}
COMMIT;
\else
ROLLBACK;
\endif

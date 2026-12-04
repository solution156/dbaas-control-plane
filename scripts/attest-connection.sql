-- Run as schema owner ONLY after independent SQL/TLS evidence and broker ACL verification.
-- Descriptor stores opaque references, never a password, token, kube Secret or URI.
BEGIN;
SET LOCAL lock_timeout='5s';
CREATE TEMP TABLE expected ON COMMIT DROP AS SELECT :'project_id'::uuid AS project_id,:'instance_id'::uuid AS instance_id,:'placement_id'::uuid AS placement_id,:'remote_uid'::text AS uid;
DO $$ DECLARE target dbaas.placements; BEGIN
 SELECT p.* INTO STRICT target FROM dbaas.placements p JOIN pg_temp.expected e ON (p.id,p.project_id,p.instance_id,p.remote_uid)=(e.placement_id,e.project_id,e.instance_id,e.uid) WHERE phase IN ('assigned','serving') FOR UPDATE OF p;
 IF (SELECT state='succeeded' AND remote_uid=target.remote_uid AND observed_at>=now()-interval '5 minutes' FROM dbaas.operations WHERE placement_id=target.id ORDER BY created_at DESC,id DESC LIMIT 1) IS NOT TRUE THEN RAISE EXCEPTION 'placement not ready for owner attestation'; END IF;
 UPDATE dbaas.placements SET phase='serving' WHERE id=target.id;
END $$;
INSERT INTO dbaas.connection_descriptors SELECT placement_id,uid,:'verified_hostname',:'verified_port'::integer,:'broker_ref'::uuid,:'ca_ref'::uuid FROM pg_temp.expected;
INSERT INTO dbaas.access_audit(project_id,issuer,subject,action,resource) SELECT project_id,'database-role',session_user,'attest_connection',instance_id::text FROM pg_temp.expected;
COMMIT;

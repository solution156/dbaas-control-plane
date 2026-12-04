-- Only after 001_foundation.sql and seed.sql on a new, disposable test DB.
-- One known UID and one ambiguous remote result. Preserve history and holds.
BEGIN;
INSERT INTO dbaas.instances (id,project_id,tenant_id,cluster_id,namespace,resource_name,name,offering_code,engine,engine_version,spec)
SELECT ('40000000-0000-4000-8000-' || right(p.id::text,12))::uuid, p.id,p.tenant_id,p.cluster_id,p.namespace,
       'db-40000000-0000-4000-8000-' || right(p.id::text,12),'legacy-db',o.code,o.engine,o.engine_version,o.spec
FROM dbaas.projects p CROSS JOIN dbaas.offerings o WHERE o.code='postgres@1';
INSERT INTO dbaas.operations (id,instance_id,project_id,tenant_id,cluster_id,issuer,subject,idem_key,fingerprint,state,fence,remote_uid,observed_at)
SELECT ('50000000-0000-4000-8000-' || right(i.id::text,12))::uuid,i.id,i.project_id,i.tenant_id,i.cluster_id,
       p.issuer,p.subject,'legacy-first',sha256(convert_to('{"name":"legacy-db","offering":"postgres@1"}','UTF8')),
       CASE WHEN p.subject='alice' THEN 'succeeded' ELSE 'blocked' END,2,'fixture-uid-' || p.subject,now()
FROM dbaas.instances i JOIN dbaas.project_principals p ON p.project_id=i.project_id AND p.can_provision;
INSERT INTO dbaas.audit (id,operation_id,action,principal)
SELECT ('60000000-0000-4000-8000-' || right(id::text,12))::uuid,id,'create_requested',subject FROM dbaas.operations;
UPDATE dbaas.projects SET reserved=1;
UPDATE dbaas.tenants SET reserved=1;
COMMIT;

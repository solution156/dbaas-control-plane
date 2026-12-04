-- psql -X -v ON_ERROR_STOP=1 with -v variables described in the dev runbook.
-- Run once as the metadata schema owner, AFTER Kubernetes smoke + SELECT 1.
BEGIN;
CREATE TEMP TABLE approved_spec(spec jsonb NOT NULL CHECK ((spec->>'x-dbaas-tls') IS NOT DISTINCT FROM 'instance-v1')) ON COMMIT DROP;
INSERT INTO approved_spec VALUES (:'offering_spec'::jsonb);
INSERT INTO dbaas.domains(id,name) VALUES(:'domain_id',:'domain_name');
INSERT INTO dbaas.tenants (id,name,instance_limit,domain_id) VALUES (:'tenant_id','talos-dev',1,:'domain_id');
INSERT INTO dbaas.clusters (id,region) VALUES (:'cluster_id',:'region');
INSERT INTO dbaas.projects (id,tenant_id,cluster_id,namespace,instance_limit)
VALUES (:'project_id',:'tenant_id',:'cluster_id',:'project_namespace',1);
INSERT INTO dbaas.project_principals (project_id,issuer,subject,can_provision)
VALUES (:'project_id',:'issuer',:'subject',true);
INSERT INTO dbaas.worker_bindings (principal,cluster_id) VALUES (:'worker_login',:'cluster_id');
INSERT INTO dbaas.offerings (code,engine,engine_version,spec,enabled)
SELECT 'postgresql-dev@1','postgresql','17.5.0',spec,true FROM approved_spec;
-- Publish only. The enrolled admin enables this approved revision through the API.
INSERT INTO dbaas.catalog_admins VALUES (:'project_id',:'admin_issuer',:'admin_subject',:'admin_client_id');
INSERT INTO dbaas.connection_readers VALUES (:'project_id',:'issuer',:'subject');
COMMIT;

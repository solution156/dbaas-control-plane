-- psql -X -v ON_ERROR_STOP=1 with -v variables described in the dev runbook.
-- Run once as the metadata schema owner, AFTER Kubernetes smoke + SELECT 1.
BEGIN;
INSERT INTO dbaas.tenants (id,name,instance_limit) VALUES (:'tenant_id','talos-dev',1);
INSERT INTO dbaas.clusters (id,region) VALUES (:'cluster_id',:'region');
INSERT INTO dbaas.projects (id,tenant_id,cluster_id,namespace,instance_limit)
VALUES (:'project_id',:'tenant_id',:'cluster_id',:'project_namespace',1);
INSERT INTO dbaas.project_principals (project_id,issuer,subject,can_provision)
VALUES (:'project_id',:'issuer',:'subject',true);
INSERT INTO dbaas.worker_bindings (principal,cluster_id) VALUES (:'worker_login',:'cluster_id');
INSERT INTO dbaas.offerings (code,engine,engine_version,spec,enabled)
VALUES ('postgresql-dev@1','postgresql','17.5.0',:'offering_spec'::jsonb,true);
INSERT INTO dbaas.project_offerings (project_id,offering_code) VALUES (:'project_id','postgresql-dev@1');
COMMIT;

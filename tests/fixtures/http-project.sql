-- Dedicated scope for HTTP/worker integration; never competes with the quota-race fixture.
BEGIN;
INSERT INTO dbaas.tenants(id,name,instance_limit,domain_id) VALUES ('30000000-0000-4000-8000-000000000003','fixture-http',1,'71000000-0000-4000-8000-000000000001');
INSERT INTO dbaas.clusters VALUES ('20000000-0000-4000-8000-000000000003','fixture-http');
INSERT INTO dbaas.projects(id,tenant_id,cluster_id,namespace,instance_limit) VALUES ('10000000-0000-4000-8000-000000000003','30000000-0000-4000-8000-000000000003','20000000-0000-4000-8000-000000000003','fixture-http',1);
INSERT INTO dbaas.worker_bindings VALUES ('dbaas_worker','20000000-0000-4000-8000-000000000003');
INSERT INTO dbaas.project_principals VALUES ('10000000-0000-4000-8000-000000000003','https://fixture.invalid','member',true);
INSERT INTO dbaas.project_offerings VALUES ('10000000-0000-4000-8000-000000000003','postgres@1');
INSERT INTO dbaas.catalog_admins VALUES ('10000000-0000-4000-8000-000000000003','https://fixture.invalid','admin','admin-ui');
INSERT INTO dbaas.connection_readers VALUES ('10000000-0000-4000-8000-000000000003','https://fixture.invalid','member');
INSERT INTO dbaas.offerings(code,engine,engine_version,spec,enabled) SELECT 'http-pg@1',engine,engine_version,spec,true FROM dbaas.offerings WHERE code='postgres@1';
COMMIT;

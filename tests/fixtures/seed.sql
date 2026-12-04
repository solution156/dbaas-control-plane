-- Synthetic fixtures for a disposable database. Never seed a customer database.
\if :{?wp2_seed}
INSERT INTO dbaas.domains(id,name) VALUES ('71000000-0000-4000-8000-000000000001','fixture-domain');
INSERT INTO dbaas.tenants(id,name,instance_limit,domain_id) SELECT id::uuid,name,1,'71000000-0000-4000-8000-000000000001'::uuid FROM (VALUES('30000000-0000-4000-8000-000000000001','fixture-a'),('30000000-0000-4000-8000-000000000002','fixture-b')) t(id,name);
\else
INSERT INTO dbaas.tenants (id,name,instance_limit) VALUES
 ('30000000-0000-4000-8000-000000000001','fixture-a',1),
 ('30000000-0000-4000-8000-000000000002','fixture-b',1);
\endif
INSERT INTO dbaas.clusters VALUES
 ('20000000-0000-4000-8000-000000000001','fixture-region'),
 ('20000000-0000-4000-8000-000000000002','fixture-region');
INSERT INTO dbaas.projects (id,tenant_id,cluster_id,namespace,instance_limit) VALUES
 ('10000000-0000-4000-8000-000000000001','30000000-0000-4000-8000-000000000001','20000000-0000-4000-8000-000000000001','fixture-db-a',1),
 ('10000000-0000-4000-8000-000000000002','30000000-0000-4000-8000-000000000002','20000000-0000-4000-8000-000000000001','fixture-db-b',1);
INSERT INTO dbaas.project_principals VALUES
 ('10000000-0000-4000-8000-000000000001','https://idp.example.invalid','alice',true),
 ('10000000-0000-4000-8000-000000000001','https://idp.example.invalid','viewer',false),
 ('10000000-0000-4000-8000-000000000002','https://idp.example.invalid','bob',true);
INSERT INTO dbaas.worker_bindings VALUES ('dbaas_worker','20000000-0000-4000-8000-000000000001');
INSERT INTO dbaas.offerings (code,engine,engine_version,spec,enabled) VALUES
 ('postgres@1','postgresql','fixture','{"componentSpecs":[{"name":"postgresql","replicas":1}]}',true),
 ('redis@1','redis','fixture','{"componentSpecs":[{"name":"redis","replicas":1}]}',true);
INSERT INTO dbaas.project_offerings SELECT p.id,o.code FROM dbaas.projects p CROSS JOIN dbaas.offerings o;

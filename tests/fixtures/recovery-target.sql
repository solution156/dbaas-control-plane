-- A new same-project target, not connected to customers. Simulate successful create on the restored fixture only.
BEGIN; SET LOCAL dbaas.contract='2';
UPDATE dbaas.tenants SET instance_limit=instance_limit+1,reserved=reserved+1 WHERE id='30000000-0000-4000-8000-000000000001';
UPDATE dbaas.projects SET instance_limit=instance_limit+1,reserved=reserved+1 WHERE id='10000000-0000-4000-8000-000000000001';
INSERT INTO dbaas.instances(id,project_id,tenant_id,cluster_id,namespace,resource_name,name,offering_code,engine,engine_version,spec) SELECT '40000000-0000-4000-8000-000000000003',project_id,tenant_id,cluster_id,namespace,'db-40000000-0000-4000-8000-000000000003','new-target',offering_code,engine,engine_version,spec FROM dbaas.instances WHERE id='40000000-0000-4000-8000-000000000001';
INSERT INTO dbaas.operations(id,instance_id,project_id,tenant_id,cluster_id,issuer,subject,idem_key,fingerprint) SELECT gen_random_uuid(),id,project_id,tenant_id,cluster_id,'fixture','operator','new-target',sha256('recovery') FROM dbaas.instances WHERE name='new-target';
UPDATE dbaas.operations SET state='provisioning',lease_until=now()+interval '2 minutes',fence=1 WHERE idem_key='new-target';
UPDATE dbaas.operations SET state='succeeded',lease_until=NULL,remote_uid='target-uid',generation=1,observed_generation=1,observed_at=now() WHERE idem_key='new-target';COMMIT;

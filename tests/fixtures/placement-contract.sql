-- Metadata-only cutover rehearsal; rollback all changes and never touch a workload.
BEGIN;
DO $$ DECLARE old dbaas.placements; new_id uuid; snapshot text; BEGIN
 SELECT p.* INTO STRICT old FROM dbaas.placements p JOIN dbaas.instances i ON i.id=p.instance_id WHERE i.id='40000000-0000-4000-8000-000000000001';
 SELECT revision INTO STRICT snapshot FROM dbaas.instances WHERE id=old.instance_id;
 BEGIN UPDATE dbaas.offerings SET engine_version='other' WHERE code='postgres@1'; RAISE EXCEPTION 'revision mutation passed' USING ERRCODE='23514'; EXCEPTION WHEN raise_exception THEN NULL; END;
 INSERT INTO dbaas.offerings(code,engine,engine_version,spec) VALUES ('postgres@2','postgresql','new','{}');
 IF snapshot IS DISTINCT FROM (SELECT revision FROM dbaas.instances WHERE id=old.instance_id) THEN RAISE EXCEPTION 'instance pin changed'; END IF;
 -- A second active target (even one not yet serving) must conflict.
 BEGIN INSERT INTO dbaas.placements(instance_id,project_id,tenant_id,cluster_id,namespace,resource_name,phase) VALUES(old.instance_id,old.project_id,old.tenant_id,old.cluster_id,old.namespace,'test-new','assigned'); RAISE EXCEPTION 'two active targets'; EXCEPTION WHEN unique_violation THEN NULL; END;
 UPDATE dbaas.placements SET phase='retired',retired_at=now() WHERE id=old.id;
 INSERT INTO dbaas.placements(instance_id,project_id,tenant_id,cluster_id,namespace,resource_name,phase) VALUES(old.instance_id,old.project_id,old.tenant_id,old.cluster_id,old.namespace,'test-new','assigned') RETURNING id INTO new_id;
 IF old.id=new_id OR (SELECT count(*) FROM dbaas.placements WHERE instance_id=old.instance_id)<>2 OR (SELECT count(*) FROM dbaas.operations WHERE instance_id=old.instance_id AND placement_id=old.id)<>1 THEN RAISE EXCEPTION 'placement history lost'; END IF;
 BEGIN UPDATE dbaas.placements SET phase='assigned',retired_at=NULL WHERE id=old.id; RAISE EXCEPTION 'retired placement reopened' USING ERRCODE='23514'; EXCEPTION WHEN raise_exception THEN NULL; END;
END $$;
ROLLBACK;

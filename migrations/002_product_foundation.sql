-- Maintenance window ONLY: all old API/worker writers drained and fenced.
-- For populated 001 supply pg_temp.wp2_domain_map(tenant_id uuid PRIMARY KEY,
-- domain_id uuid NOT NULL, domain_name text NOT NULL) in the same DBA session.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL search_path = pg_catalog, dbaas;
LOCK TABLE dbaas.tenants,dbaas.projects,dbaas.instances,dbaas.operations,dbaas.offerings,dbaas.audit IN ACCESS EXCLUSIVE MODE;
CREATE TEMP TABLE IF NOT EXISTS wp2_domain_map(tenant_id uuid PRIMARY KEY,domain_id uuid NOT NULL,domain_name text NOT NULL) ON COMMIT DROP;
DO $$ BEGIN
  IF EXISTS(SELECT FROM dbaas.operations WHERE lease_until > now()) THEN RAISE EXCEPTION 'drain active workers before migrating'; END IF;
  IF EXISTS(SELECT FROM dbaas.tenants t FULL JOIN pg_temp.wp2_domain_map m ON m.tenant_id=t.id WHERE m.tenant_id IS NULL OR t.id IS NULL) THEN RAISE EXCEPTION 'explicit domain mapping required for each and only each legacy tenant'; END IF;
  IF EXISTS(SELECT FROM dbaas.projects p WHERE reserved<>(SELECT count(*) FROM dbaas.instances i WHERE i.project_id=p.id)) OR EXISTS(SELECT FROM dbaas.tenants t WHERE reserved<>(SELECT count(*) FROM dbaas.instances i WHERE i.tenant_id=t.id)) THEN RAISE EXCEPTION 'legacy quota mismatch: reconcile before retry'; END IF;
  IF EXISTS(SELECT FROM dbaas.instances i LEFT JOIN dbaas.operations o ON o.instance_id=i.id WHERE o.id IS NULL OR (o.state='succeeded' AND (o.remote_uid IS NULL OR o.observed_at IS NULL))) THEN RAISE EXCEPTION 'incomplete legacy operation or UID: reconcile before retry'; END IF;
END $$;
CREATE TABLE dbaas.domains(id uuid PRIMARY KEY,name text NOT NULL UNIQUE CHECK(btrim(name)<>''));
INSERT INTO dbaas.domains SELECT DISTINCT domain_id,domain_name FROM pg_temp.wp2_domain_map;
ALTER TABLE dbaas.tenants ADD COLUMN domain_id uuid REFERENCES dbaas.domains;
UPDATE dbaas.tenants t SET domain_id=m.domain_id FROM pg_temp.wp2_domain_map m WHERE m.tenant_id=t.id;
ALTER TABLE dbaas.tenants ALTER COLUMN domain_id SET NOT NULL;
CREATE FUNCTION dbaas.immutable() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'immutable record'; END $$;
CREATE FUNCTION dbaas.revision_key(text,text,text,jsonb) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$ SELECT encode(sha256(convert_to(jsonb_build_array($1,$2,$3,$4)::text,'UTF8')),'hex') $$;
CREATE TABLE dbaas.offering_revisions(digest text PRIMARY KEY CHECK(length(digest)=64),code text NOT NULL REFERENCES dbaas.offerings(code),engine text NOT NULL,engine_version text NOT NULL,spec jsonb NOT NULL, CHECK(digest=dbaas.revision_key(code,engine,engine_version,spec)));
INSERT INTO dbaas.offering_revisions SELECT dbaas.revision_key(code,engine,engine_version,spec),code,engine,engine_version,spec FROM dbaas.offerings UNION SELECT dbaas.revision_key(offering_code,engine,engine_version,spec),offering_code,engine,engine_version,spec FROM dbaas.instances;
CREATE TRIGGER immutable_revision BEFORE UPDATE OR DELETE ON dbaas.offering_revisions FOR EACH ROW EXECUTE FUNCTION dbaas.immutable();
CREATE TRIGGER immutable_offering BEFORE UPDATE OF code,engine,engine_version,spec OR DELETE ON dbaas.offerings FOR EACH ROW EXECUTE FUNCTION dbaas.immutable();
CREATE FUNCTION dbaas.publish_revision() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,dbaas AS $$ BEGIN
  INSERT INTO dbaas.offering_revisions VALUES(dbaas.revision_key(NEW.code,NEW.engine,NEW.engine_version,NEW.spec),NEW.code,NEW.engine,NEW.engine_version,NEW.spec); RETURN NEW;
END $$;
CREATE TRIGGER capture_revision AFTER INSERT ON dbaas.offerings FOR EACH ROW EXECUTE FUNCTION dbaas.publish_revision();
ALTER TABLE dbaas.instances ADD COLUMN revision text GENERATED ALWAYS AS (dbaas.revision_key(offering_code,engine,engine_version,spec)) STORED REFERENCES dbaas.offering_revisions, ADD UNIQUE(id,project_id,tenant_id);
CREATE TRIGGER immutable_instance BEFORE UPDATE OR DELETE ON dbaas.instances FOR EACH ROW EXECUTE FUNCTION dbaas.immutable();
CREATE TABLE dbaas.placements(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),instance_id uuid NOT NULL,project_id uuid NOT NULL,tenant_id uuid NOT NULL,
 cluster_id uuid NOT NULL REFERENCES dbaas.clusters,namespace text NOT NULL CHECK(length(namespace)<=63 AND namespace~'^[a-z0-9]([a-z0-9-]*[a-z0-9])?$'),resource_name text NOT NULL CHECK(length(resource_name)<=63 AND resource_name~'^[a-z0-9]([a-z0-9-]*[a-z0-9])?$'),
 phase text NOT NULL CHECK(phase IN ('assigned','serving','retired')),remote_uid text,started_at timestamptz NOT NULL DEFAULT now(),retired_at timestamptz,
 FOREIGN KEY(instance_id,project_id,tenant_id) REFERENCES dbaas.instances(id,project_id,tenant_id),
 UNIQUE(id,instance_id,project_id,tenant_id,cluster_id), CHECK((phase='retired')=(retired_at IS NOT NULL)), CHECK(phase<>'serving' OR remote_uid IS NOT NULL));
CREATE UNIQUE INDEX one_current_placement ON dbaas.placements(instance_id) WHERE phase<>'retired';
CREATE UNIQUE INDEX one_runtime_identity ON dbaas.placements(cluster_id,namespace,resource_name) WHERE phase<>'retired';
-- Running at a prior observation is NOT physical cutover/fencing evidence.
INSERT INTO dbaas.placements(instance_id,project_id,tenant_id,cluster_id,namespace,resource_name,phase,remote_uid)
 SELECT i.id,i.project_id,i.tenant_id,i.cluster_id,i.namespace,i.resource_name,'assigned',o.remote_uid FROM dbaas.instances i JOIN dbaas.operations o ON o.instance_id=i.id;
ALTER TABLE dbaas.operations DROP CONSTRAINT operations_instance_id_key, DROP CONSTRAINT operations_project_id_issuer_subject_idem_key_key, DROP CONSTRAINT operations_instance_id_project_id_tenant_id_cluster_id_fkey,
 ADD COLUMN no_write boolean NOT NULL DEFAULT false, ADD COLUMN op_type text NOT NULL DEFAULT 'CREATE' CHECK(op_type IN ('CREATE','RECONCILE')), ADD COLUMN placement_id uuid, ADD COLUMN observed_generation bigint, ADD COLUMN generation bigint,
 ADD UNIQUE(project_id,issuer,subject,op_type,idem_key);
UPDATE dbaas.operations o SET placement_id=p.id FROM dbaas.placements p WHERE p.instance_id=o.instance_id;
ALTER TABLE dbaas.operations ALTER COLUMN placement_id SET NOT NULL, ADD FOREIGN KEY(placement_id,instance_id,project_id,tenant_id,cluster_id) REFERENCES dbaas.placements(id,instance_id,project_id,tenant_id,cluster_id);
CREATE UNIQUE INDEX one_active_operation ON dbaas.operations(instance_id) WHERE state IN ('pending','provisioning');
CREATE TABLE dbaas.reservations(instance_id uuid PRIMARY KEY REFERENCES dbaas.instances,phase text NOT NULL CHECK(phase IN ('held','used','released')));
INSERT INTO dbaas.reservations SELECT instance_id,CASE state WHEN 'succeeded' THEN 'used' ELSE 'held' END FROM dbaas.operations;
CREATE FUNCTION dbaas.new_instance() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,dbaas AS $$ BEGIN
 INSERT INTO dbaas.placements(instance_id,project_id,tenant_id,cluster_id,namespace,resource_name,phase) VALUES(NEW.id,NEW.project_id,NEW.tenant_id,NEW.cluster_id,NEW.namespace,NEW.resource_name,'assigned');
 INSERT INTO dbaas.reservations VALUES(NEW.id,'held'); RETURN NEW;
END $$;
CREATE TRIGGER allocate_placement AFTER INSERT ON dbaas.instances FOR EACH ROW EXECUTE FUNCTION dbaas.new_instance();
CREATE FUNCTION dbaas.placement_guard() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,dbaas AS $$ BEGIN
 IF TG_OP='DELETE' OR OLD.phase='retired' OR ROW(OLD.id,OLD.instance_id,OLD.project_id,OLD.tenant_id,OLD.cluster_id,OLD.namespace,OLD.resource_name,OLD.started_at) IS DISTINCT FROM ROW(NEW.id,NEW.instance_id,NEW.project_id,NEW.tenant_id,NEW.cluster_id,NEW.namespace,NEW.resource_name,NEW.started_at) OR (OLD.remote_uid IS NOT NULL AND NEW.remote_uid IS DISTINCT FROM OLD.remote_uid) OR (OLD.phase='serving' AND NEW.phase='assigned') THEN RAISE EXCEPTION 'invalid placement transition'; END IF;
 IF NEW.phase='retired' AND EXISTS(SELECT FROM dbaas.operations WHERE placement_id=OLD.id AND state IN ('pending','provisioning')) THEN RAISE EXCEPTION 'placement still has active operation'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER validate_placement BEFORE UPDATE OR DELETE ON dbaas.placements FOR EACH ROW EXECUTE FUNCTION dbaas.placement_guard();
CREATE FUNCTION dbaas.operation_guard() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,dbaas AS $$ BEGIN
 -- Version handshake: 001 workers cannot claim new jobs even if accidentally restarted.
 IF current_setting('dbaas.contract',true) IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'v2 writer required'; END IF;
 IF TG_OP='INSERT' THEN
  IF NEW.state<>'pending' OR NEW.fence<>0 OR NEW.lease_until IS NOT NULL THEN RAISE EXCEPTION 'invalid initial operation'; END IF;
  SELECT id,remote_uid INTO STRICT NEW.placement_id,NEW.remote_uid FROM dbaas.placements WHERE instance_id=NEW.instance_id AND cluster_id=NEW.cluster_id AND phase<>'retired' FOR SHARE;
  IF NEW.op_type='RECONCILE' AND NEW.remote_uid IS NULL THEN RAISE EXCEPTION 'no known UID to reconcile'; END IF;
 ELSIF OLD.state IN ('succeeded','blocked') OR ((OLD.state IN ('pending','provisioning') AND NEW.state='provisioning' AND NEW.fence=OLD.fence+1 AND coalesce(OLD.lease_until<=clock_timestamp(),true) AND NEW.lease_until>clock_timestamp()) OR (OLD.state='provisioning' AND NEW.state IN ('provisioning','blocked','succeeded') AND NEW.fence=OLD.fence AND OLD.lease_until>clock_timestamp() AND NEW.lease_until IS NULL)) IS NOT TRUE THEN RAISE EXCEPTION 'invalid operation transition'; END IF;
 RETURN NEW;
END $$;
-- New API's RECONCILE inherits the UID inside the trigger, never from a caller.
ALTER POLICY api_operation_create ON dbaas.operations WITH CHECK (project_id IN (SELECT project_id FROM dbaas.project_principals WHERE can_provision) AND issuer=current_setting('dbaas.issuer',true) AND subject=current_setting('dbaas.subject',true) AND state='pending' AND fence=0 AND lease_until IS NULL AND (op_type='RECONCILE' OR remote_uid IS NULL));
-- Trigger takes a row lock as schema owner (API has no placement write privilege).
ALTER FUNCTION dbaas.operation_guard() SECURITY DEFINER;
CREATE TRIGGER validate_operation BEFORE INSERT OR UPDATE ON dbaas.operations FOR EACH ROW EXECUTE FUNCTION dbaas.operation_guard();
ALTER TABLE dbaas.placements ENABLE ROW LEVEL SECURITY;
CREATE POLICY member_placement ON dbaas.placements FOR SELECT TO dbaas_api USING(project_id IN (SELECT project_id FROM dbaas.project_principals));
CREATE POLICY worker_placement ON dbaas.placements FOR SELECT TO dbaas_worker USING(cluster_id IN (SELECT cluster_id FROM dbaas.worker_bindings));
ALTER TABLE dbaas.reservations ENABLE ROW LEVEL SECURITY;
CREATE POLICY member_reservation ON dbaas.reservations FOR SELECT TO dbaas_api USING(instance_id IN (SELECT id FROM dbaas.instances));
GRANT SELECT ON dbaas.placements TO dbaas_worker,dbaas_api;
GRANT SELECT ON dbaas.reservations TO dbaas_api;
ALTER POLICY worker_instance_read ON dbaas.instances USING (id IN (SELECT instance_id FROM dbaas.placements WHERE phase<>'retired'));
ALTER TABLE dbaas.operations ADD CHECK(NOT no_write OR (state='blocked' AND op_type='CREATE' AND remote_uid IS NULL AND fence=1));
CREATE FUNCTION dbaas.after_observation() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,dbaas,pg_temp AS $$ BEGIN
 IF NEW.lease_until IS NOT NULL THEN RETURN NEW; END IF;
 IF NEW.remote_uid IS NOT NULL THEN
   UPDATE dbaas.placements SET remote_uid=NEW.remote_uid WHERE id=NEW.placement_id AND phase<>'retired' AND (remote_uid IS NULL OR remote_uid=NEW.remote_uid);
   IF NOT FOUND THEN RAISE EXCEPTION 'placement identity changed'; END IF;
 END IF;
 IF NEW.state='succeeded' THEN
   IF NEW.remote_uid IS NULL OR NEW.generation IS NULL OR NEW.generation<1 OR NEW.generation IS DISTINCT FROM NEW.observed_generation THEN RAISE EXCEPTION 'convergence not observed'; END IF;
   UPDATE dbaas.reservations SET phase='used' WHERE instance_id=NEW.instance_id AND phase='held';
 ELSIF NEW.no_write THEN
   UPDATE dbaas.reservations SET phase='released' WHERE instance_id=NEW.instance_id AND phase='held';
   IF NOT FOUND THEN RAISE EXCEPTION 'no releasable reservation'; END IF;
   UPDATE dbaas.tenants SET reserved=reserved-1 WHERE id=NEW.tenant_id;
   UPDATE dbaas.projects SET reserved=reserved-1 WHERE id=NEW.project_id;
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION dbaas.after_observation() FROM PUBLIC;
CREATE TRIGGER record_observation AFTER UPDATE ON dbaas.operations FOR EACH ROW EXECUTE FUNCTION dbaas.after_observation();
GRANT UPDATE(no_write,generation,observed_generation) ON dbaas.operations TO dbaas_worker;
REVOKE ALL ON FUNCTION dbaas.new_instance(),dbaas.operation_guard(),dbaas.publish_revision(),dbaas.placement_guard() FROM PUBLIC;
COMMIT;

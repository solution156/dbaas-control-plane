-- Apply after 002. Only the DBA enrolls publishers, readers and verified connection descriptors.
BEGIN;
SET LOCAL lock_timeout='5s';
CREATE TABLE dbaas.catalog_admins(project_id uuid REFERENCES dbaas.projects NOT NULL,issuer text NOT NULL,subject text NOT NULL,client_id text NOT NULL,PRIMARY KEY(project_id,issuer,subject,client_id));
CREATE TABLE dbaas.connection_readers(project_id uuid,issuer text,subject text,PRIMARY KEY(project_id,issuer,subject),FOREIGN KEY(project_id,issuer,subject) REFERENCES dbaas.project_principals);
CREATE TABLE dbaas.connection_descriptors(placement_id uuid PRIMARY KEY REFERENCES dbaas.placements,remote_uid text NOT NULL CHECK(remote_uid<>''),host text NOT NULL CHECK(length(host)<=253 AND host ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$'),port integer NOT NULL CHECK(port BETWEEN 1 AND 65535),broker_ref uuid NOT NULL, ca_ref uuid NOT NULL);
CREATE TABLE dbaas.access_audit(id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, at timestamptz NOT NULL DEFAULT now(),project_id uuid NOT NULL,issuer text NOT NULL,subject text NOT NULL,action text NOT NULL,resource text NOT NULL);
CREATE FUNCTION dbaas.enable_revision(p uuid,c text) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,dbaas AS $$
DECLARE n integer; i text:=current_setting('dbaas.issuer',true); s text:=current_setting('dbaas.subject',true); BEGIN
 IF NOT EXISTS(SELECT FROM dbaas.catalog_admins WHERE project_id=p AND issuer=i AND subject=s AND client_id=current_setting('dbaas.client',true)) THEN RETURN false; END IF;
 IF NOT EXISTS(SELECT FROM dbaas.offerings WHERE code=c AND enabled) THEN RETURN false; END IF;
 INSERT INTO dbaas.project_offerings(project_id,offering_code) VALUES(p,c) ON CONFLICT DO NOTHING;
 GET DIAGNOSTICS n=ROW_COUNT;
 IF n=1 THEN INSERT INTO dbaas.access_audit(project_id,issuer,subject,action,resource) VALUES(p,i,s,'enable_offering',c); END IF;
 RETURN true; END $$;
REVOKE ALL ON FUNCTION dbaas.enable_revision(uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION dbaas.enable_revision(uuid,text) TO dbaas_api;
CREATE FUNCTION dbaas.connection_access(p uuid,inst uuid) RETURNS TABLE(decision text,host text,port integer,broker_ref uuid,ca_ref uuid) LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,dbaas AS $$
DECLARE i text:=current_setting('dbaas.issuer',true); s text:=current_setting('dbaas.subject',true); d dbaas.connection_descriptors; BEGIN
 IF NOT EXISTS(SELECT FROM dbaas.connection_readers WHERE project_id=p AND issuer=i AND subject=s) OR NOT EXISTS(SELECT FROM dbaas.instances WHERE project_id=p AND id=inst) THEN RETURN; END IF;
 SELECT cd.* INTO d FROM dbaas.placements pl JOIN dbaas.connection_descriptors cd ON cd.placement_id=pl.id AND cd.remote_uid=pl.remote_uid WHERE pl.project_id=p AND pl.instance_id=inst AND pl.phase='serving' AND (SELECT o.state='succeeded' AND o.remote_uid=pl.remote_uid FROM dbaas.operations o WHERE o.placement_id=pl.id ORDER BY o.created_at DESC,o.id DESC LIMIT 1);
 IF NOT FOUND THEN RETURN QUERY SELECT 'pending'::text,NULL::text,NULL::integer,NULL::uuid,NULL::uuid; RETURN; END IF;
 INSERT INTO dbaas.access_audit(project_id,issuer,subject,action,resource) VALUES(p,i,s,'read_connection',inst::text);
 RETURN QUERY SELECT 'available'::text,d.host,d.port,d.broker_ref,d.ca_ref; END $$;
REVOKE ALL ON FUNCTION dbaas.connection_access(uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION dbaas.connection_access(uuid,uuid) TO dbaas_api;
COMMIT;

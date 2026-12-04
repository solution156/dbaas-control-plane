-- Supervised logical restore only. Group roles are provisioned separately, NOLOGIN and never shared.
BEGIN;
SET LOCAL lock_timeout='5s';
CREATE TABLE dbaas.protection_grants(project_id uuid REFERENCES dbaas.projects, principal name NOT NULL, ability text NOT NULL CHECK(ability IN ('backup','restore')),PRIMARY KEY(project_id,principal));
CREATE TABLE dbaas.backup_points(id uuid PRIMARY KEY, source_id uuid NOT NULL REFERENCES dbaas.instances, project_id uuid NOT NULL REFERENCES dbaas.projects, manifest_sha256 text NOT NULL CHECK(manifest_sha256 ~ '^[a-f0-9]{64}$'), recorded_at timestamptz NOT NULL DEFAULT now(), retain_until timestamptz NOT NULL CHECK(retain_until>recorded_at));
CREATE TABLE dbaas.restore_tickets(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),point_id uuid NOT NULL REFERENCES dbaas.backup_points,target_id uuid UNIQUE NOT NULL REFERENCES dbaas.instances,principal name NOT NULL,requested_at timestamptz NOT NULL DEFAULT now());
CREATE FUNCTION dbaas.register_backup(point uuid,src uuid,digest text,keep_until timestamptz) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,dbaas,pg_temp AS $$ DECLARE p uuid; BEGIN
 SELECT i.project_id INTO p FROM dbaas.instances i JOIN dbaas.protection_grants g ON g.project_id=i.project_id AND g.principal=session_user AND g.ability='backup' WHERE i.id=src;
 IF p IS NULL THEN RAISE insufficient_privilege; END IF;
 INSERT INTO dbaas.backup_points VALUES(point,src,p,digest,now(),keep_until);
 INSERT INTO dbaas.access_audit(project_id,issuer,subject,action,resource) VALUES(p,'database-role',session_user,'register_backup',point::text);
 END $$;
CREATE FUNCTION dbaas.authorize_restore(point uuid,target uuid) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,dbaas,pg_temp AS $$ DECLARE p uuid; ticket uuid; BEGIN
 SELECT b.project_id INTO p FROM dbaas.backup_points b JOIN dbaas.protection_grants g ON g.project_id=b.project_id AND g.principal=session_user AND g.ability='restore' JOIN dbaas.instances t ON t.project_id=b.project_id AND t.id=target JOIN dbaas.instances s ON s.id=b.source_id AND s.engine=t.engine AND s.revision=t.revision WHERE b.id=point AND b.source_id<>target AND b.retain_until>statement_timestamp() AND EXISTS(SELECT FROM dbaas.operations o WHERE o.instance_id=t.id AND o.op_type='CREATE' AND o.state='succeeded' AND o.created_at>=b.recorded_at) AND NOT EXISTS(SELECT FROM dbaas.connection_descriptors cd JOIN dbaas.placements pl ON pl.id=cd.placement_id WHERE pl.instance_id=t.id);
 IF p IS NULL THEN RAISE insufficient_privilege; END IF;
 INSERT INTO dbaas.restore_tickets(point_id,target_id,principal) VALUES(point,target,session_user) RETURNING id INTO ticket;
 INSERT INTO dbaas.access_audit(project_id,issuer,subject,action,resource) VALUES(p,'database-role',session_user,'restore_authorized',ticket::text);
 RETURN ticket; END $$;
CREATE FUNCTION dbaas.restore_plan(ticket uuid) RETURNS TABLE(project uuid,source uuid,backup uuid,target uuid,digest text) LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,dbaas,pg_temp AS $$
 SELECT b.project_id,b.source_id,b.id,t.target_id,b.manifest_sha256 FROM dbaas.restore_tickets t JOIN dbaas.backup_points b ON b.id=t.point_id JOIN dbaas.protection_grants g ON g.project_id=b.project_id AND g.principal=session_user AND g.ability='restore' WHERE t.id=ticket AND t.principal=session_user AND b.retain_until>statement_timestamp() AND NOT EXISTS(SELECT FROM dbaas.placements p JOIN dbaas.connection_descriptors c ON c.placement_id=p.id WHERE p.instance_id=t.target_id)
$$;
REVOKE ALL ON FUNCTION dbaas.restore_plan(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION dbaas.restore_plan(uuid) TO dbaas_restore_operator;
REVOKE ALL ON FUNCTION dbaas.register_backup(uuid,uuid,text,timestamptz),dbaas.authorize_restore(uuid,uuid) FROM PUBLIC;
GRANT USAGE ON SCHEMA dbaas TO dbaas_backup_writer,dbaas_restore_operator;
GRANT EXECUTE ON FUNCTION dbaas.register_backup(uuid,uuid,text,timestamptz) TO dbaas_backup_writer;
GRANT EXECUTE ON FUNCTION dbaas.authorize_restore(uuid,uuid) TO dbaas_restore_operator;
COMMIT;

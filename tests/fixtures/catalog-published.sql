DO $$ BEGIN
 IF (SELECT count(*) FROM dbaas.catalog_admins WHERE project_id='10000000-0000-4000-8000-000000000004')<>1 OR EXISTS(SELECT FROM dbaas.project_offerings WHERE project_id='10000000-0000-4000-8000-000000000004') THEN RAISE EXCEPTION 'publisher did not keep project entitlement separate'; END IF;
END $$;

-- Add read projections and their indexes. Existing data and RLS policies remain in place.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE INDEX project_principals_discovery ON dbaas.project_principals (issuer, subject, project_id);
CREATE INDEX registration_reviewers_discovery ON dbaas.registration_reviewers (issuer, subject, client_id, project_id);
CREATE INDEX package_versions_page ON dbaas.package_versions (code COLLATE "C");
CREATE INDEX registrations_page ON dbaas.registrations (project_id, package_version_code COLLATE "C");
CREATE INDEX instances_page ON dbaas.instances (project_id, id);
CREATE INDEX operations_latest_placement ON dbaas.operations (placement_id, created_at DESC, id DESC);

CREATE FUNCTION dbaas.read_page_size(page_size integer) RETURNS integer
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF page_size IS NULL OR page_size NOT BETWEEN 1 AND 25 THEN
        RAISE EXCEPTION 'invalid page size' USING ERRCODE = 'DB400';
    END IF;
    RETURN page_size + 1;
END
$$;

CREATE FUNCTION dbaas.require_read_client(purpose text) RETURNS void
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NOT dbaas.is_sales_client(purpose) OR nullif(current_setting('dbaas.subject', true), '') IS NULL THEN
        RAISE EXCEPTION 'client not found' USING ERRCODE = 'DB404';
    END IF;
END
$$;

CREATE FUNCTION dbaas.require_read_project(p uuid, reviewer boolean) RETURNS void
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF reviewer THEN
        PERFORM dbaas.require_read_client('admin');
        IF EXISTS (
            SELECT FROM dbaas.registration_reviewers r
            WHERE r.project_id = p AND r.issuer = current_setting('dbaas.issuer', true)
              AND r.subject = current_setting('dbaas.subject', true)
              AND r.client_id = current_setting('dbaas.client', true)
        ) THEN RETURN; END IF;
    ELSE
        PERFORM dbaas.require_read_client('portal');
        IF EXISTS (
            SELECT FROM dbaas.project_principals m
            WHERE m.project_id = p AND m.issuer = current_setting('dbaas.issuer', true)
              AND m.subject = current_setting('dbaas.subject', true)
        ) THEN RETURN; END IF;
    END IF;
    RAISE EXCEPTION 'project not found' USING ERRCODE = 'DB404';
END
$$;

CREATE FUNCTION dbaas.read_projects(reviewer boolean, after_id uuid, page_size integer)
RETURNS SETOF jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    fetch_size integer := dbaas.read_page_size(page_size);
BEGIN
    IF reviewer IS NULL THEN RAISE EXCEPTION 'invalid project mode' USING ERRCODE = 'DB400'; END IF;
    IF reviewer THEN
        PERFORM dbaas.require_read_client('admin');
        RETURN QUERY
            SELECT jsonb_build_object('id', r.project_id)
            FROM dbaas.registration_reviewers r
            WHERE r.issuer = current_setting('dbaas.issuer', true)
              AND r.subject = current_setting('dbaas.subject', true)
              AND r.client_id = current_setting('dbaas.client', true)
              AND (after_id IS NULL OR r.project_id > after_id)
            ORDER BY r.project_id LIMIT fetch_size;
    ELSE
        PERFORM dbaas.require_read_client('portal');
        RETURN QUERY
            SELECT jsonb_build_object('id', m.project_id, 'canProvision', m.can_provision)
            FROM dbaas.project_principals m
            WHERE m.issuer = current_setting('dbaas.issuer', true)
              AND m.subject = current_setting('dbaas.subject', true)
              AND (after_id IS NULL OR m.project_id > after_id)
            ORDER BY m.project_id LIMIT fetch_size;
    END IF;
END
$$;

-- A project selects the Portal catalog. Without a project the exact DB-02
-- publisher grant governs visibility, including versions published by peers.
CREATE FUNCTION dbaas.read_packages(p uuid, exact_code text, requested_status text, after_code text, page_size integer)
RETURNS SETOF jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    fetch_size integer := dbaas.read_page_size(page_size);
BEGIN
    IF requested_status IS NULL OR requested_status NOT IN ('all', 'published', 'retired')
       OR (p IS NOT NULL AND (requested_status <> 'published' OR exact_code IS NOT NULL))
       OR (exact_code IS NOT NULL AND (after_code IS NOT NULL OR requested_status <> 'all')) THEN
        RAISE EXCEPTION 'invalid package query' USING ERRCODE = 'DB400';
    END IF;
    IF p IS NULL THEN
        PERFORM dbaas.require_package_publisher();
    ELSE
        PERFORM dbaas.require_read_project(p, false);
    END IF;
    RETURN QUERY
        SELECT dbaas.package_version_response(v, o.profile_code, o.catalog_digest)
        FROM dbaas.package_versions v JOIN dbaas.offerings o ON o.code = v.code
        WHERE (exact_code IS NULL OR v.code = exact_code)
          AND (after_code IS NULL OR v.code COLLATE "C" > after_code)
          AND (requested_status = 'all' OR (requested_status = 'published') = (v.retired_at IS NULL))
        ORDER BY v.code COLLATE "C" LIMIT fetch_size;
END
$$;

CREATE FUNCTION dbaas.read_registrations(p uuid, reviewer boolean, exact_id uuid, exact_code text,
    requested_status text, after_code text, page_size integer)
RETURNS SETOF jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    fetch_size integer := dbaas.read_page_size(page_size);
BEGIN
    IF p IS NULL OR reviewer IS NULL
       OR requested_status IS NULL OR requested_status NOT IN ('all', 'pending', 'approved', 'rejected')
       OR (reviewer AND exact_code IS NOT NULL) OR (NOT reviewer AND exact_id IS NOT NULL)
       OR ((exact_id IS NOT NULL OR exact_code IS NOT NULL) AND (after_code IS NOT NULL OR requested_status <> 'all')) THEN
        RAISE EXCEPTION 'invalid registration query' USING ERRCODE = 'DB400';
    END IF;
    PERFORM dbaas.require_read_project(p, reviewer);
    RETURN QUERY
        SELECT dbaas.registration_response(r)
        FROM dbaas.registrations r
        WHERE r.project_id = p AND (exact_id IS NULL OR r.id = exact_id)
          AND (exact_code IS NULL OR r.package_version_code = exact_code)
          AND (after_code IS NULL OR r.package_version_code COLLATE "C" > after_code)
          AND (requested_status = 'all' OR r.status = requested_status)
        ORDER BY r.package_version_code COLLATE "C" LIMIT fetch_size;
END
$$;

-- The instance query calls this in LIMIT, in the same statement as its
-- existing RLS-protected status projection. Authorization also runs for empty pages.
CREATE FUNCTION dbaas.portal_instance_page_size(p uuid, page_size integer) RETURNS integer
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM dbaas.require_read_project(p, false);
    RETURN dbaas.read_page_size(page_size);
END
$$;

REVOKE ALL ON FUNCTION dbaas.read_page_size(integer), dbaas.require_read_client(text),
    dbaas.require_read_project(uuid, boolean), dbaas.read_projects(boolean, uuid, integer),
    dbaas.read_packages(uuid, text, text, text, integer),
    dbaas.read_registrations(uuid, boolean, uuid, text, text, text, integer),
    dbaas.portal_instance_page_size(uuid, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION dbaas.read_projects(boolean, uuid, integer),
    dbaas.read_packages(uuid, text, text, text, integer),
    dbaas.read_registrations(uuid, boolean, uuid, text, text, text, integer),
    dbaas.portal_instance_page_size(uuid, integer) TO dbaas_api;
COMMIT;

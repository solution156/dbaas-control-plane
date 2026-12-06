-- Apply after 005 as the schema owner, with DB-01 API writers drained.
-- Keep migrated data and use a 006-compatible API for write recovery.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- Capture the legacy set at migration time. Later offering inserts default to
-- technical and cannot use the legacy grant path.
ALTER TABLE dbaas.offerings ADD COLUMN kind text NOT NULL DEFAULT 'legacy';
ALTER TABLE dbaas.offerings ALTER COLUMN kind SET DEFAULT 'technical';
ALTER TABLE dbaas.offerings
    ADD COLUMN profile_code text,
    ADD COLUMN catalog_code text GENERATED ALWAYS AS (coalesce(profile_code, code)) STORED,
    ADD CHECK (kind IN ('legacy', 'technical', 'commercial')),
    ADD CHECK ((kind = 'commercial') = (profile_code IS NOT NULL)),
    ADD CHECK (kind <> 'commercial' OR (catalog_digest IS NOT NULL AND NOT enabled)),
    ADD UNIQUE (code, kind),
    DROP CONSTRAINT offerings_code_catalog_digest_fkey,
    ADD FOREIGN KEY (catalog_code, catalog_digest) REFERENCES dbaas.catalog_revisions (code, digest);

CREATE TABLE dbaas.sales_clients (
    issuer text NOT NULL CHECK (issuer <> ''),
    client_id text NOT NULL CHECK (client_id <> ''),
    purpose text NOT NULL CHECK (purpose IN ('admin', 'portal')),
    PRIMARY KEY (issuer, client_id)
);
CREATE TABLE dbaas.package_publishers (
    issuer text NOT NULL,
    subject text NOT NULL CHECK (subject <> ''),
    client_id text NOT NULL,
    PRIMARY KEY (issuer, subject, client_id),
    FOREIGN KEY (issuer, client_id) REFERENCES dbaas.sales_clients
);
CREATE TABLE dbaas.registration_reviewers (
    project_id uuid NOT NULL REFERENCES dbaas.projects,
    issuer text NOT NULL,
    subject text NOT NULL CHECK (subject <> ''),
    client_id text NOT NULL,
    PRIMARY KEY (project_id, issuer, subject, client_id),
    FOREIGN KEY (issuer, client_id) REFERENCES dbaas.sales_clients
);

-- Match Go strings.TrimSpace's Unicode White_Space property independently of
-- the database locale; PostgreSQL's POSIX space class differs under C/UTF-8.
CREATE FUNCTION dbaas.nonblank(value text) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp AS $$
    SELECT length(translate(value,
        U&'\0009\000A\000B\000C\000D\0020\0085\00A0\1680\2000\2001\2002\2003\2004\2005\2006\2007\2008\2009\200A\2028\2029\202F\205F\3000', '')) > 0
$$;

CREATE FUNCTION dbaas.valid_price(value jsonb) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE WHEN jsonb_typeof(value) = 'object' THEN
        value ?& ARRAY['amount', 'currency', 'unit'] AND
        value - ARRAY['amount', 'currency', 'unit'] = '{}'::jsonb AND
        jsonb_typeof(value->'amount') = 'string' AND
        (value->>'amount') COLLATE "C" ~ '^[0-9]{1,12}([.][0-9]{1,6})?$' AND
        jsonb_typeof(value->'currency') = 'string' AND
        (value->>'currency') COLLATE "C" ~ '^[A-Z]{3}$' AND
        jsonb_typeof(value->'unit') = 'string' AND
        octet_length(value->>'unit') BETWEEN 1 AND 64 AND dbaas.nonblank(value->>'unit')
    ELSE false END
$$;

CREATE TABLE dbaas.package_versions (
    code text PRIMARY KEY CHECK (code COLLATE "C" ~ '^[a-z][a-z0-9-]{0,62}@[1-9][0-9]{0,8}$'),
    kind text GENERATED ALWAYS AS ('commercial'::text) STORED,
    terms text NOT NULL CHECK (octet_length(terms) BETWEEN 1 AND 4096 AND dbaas.nonblank(terms)),
    instance_limit integer NOT NULL CHECK (instance_limit > 0),
    price jsonb CHECK (dbaas.valid_price(price)),
    published_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    retired_at timestamptz CHECK (retired_at >= published_at),
    FOREIGN KEY (code, kind) REFERENCES dbaas.offerings (code, kind)
);
CREATE TABLE dbaas.registrations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    project_id uuid NOT NULL REFERENCES dbaas.projects,
    package_version_code text NOT NULL REFERENCES dbaas.package_versions,
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    decided_at timestamptz CHECK (decided_at >= requested_at),
    approved_entitlement_id uuid GENERATED ALWAYS AS (CASE WHEN status = 'approved' THEN id END) STORED,
    CHECK ((status = 'pending') = (decided_at IS NULL)),
    UNIQUE (project_id, package_version_code),
    UNIQUE (id, project_id, package_version_code, status, decided_at)
);
CREATE TABLE dbaas.entitlements (
    id uuid PRIMARY KEY,
    project_id uuid NOT NULL,
    package_version_code text NOT NULL,
    registration_status text GENERATED ALWAYS AS ('approved'::text) STORED,
    activated_at timestamptz NOT NULL,
    UNIQUE (id, project_id, package_version_code),
    FOREIGN KEY (id, project_id, package_version_code, registration_status, activated_at)
        REFERENCES dbaas.registrations (id, project_id, package_version_code, status, decided_at)
);
ALTER TABLE dbaas.registrations ADD FOREIGN KEY (approved_entitlement_id)
    REFERENCES dbaas.entitlements (id) DEFERRABLE INITIALLY DEFERRED;

CREATE TABLE dbaas.sales_audit (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    at timestamptz NOT NULL,
    project_id uuid REFERENCES dbaas.projects,
    issuer text NOT NULL,
    subject text NOT NULL,
    client_id text NOT NULL,
    action text NOT NULL CHECK (action IN ('publish', 'retire', 'register', 'decide')),
    resource text NOT NULL,
    result text NOT NULL,
    UNIQUE NULLS NOT DISTINCT (action, project_id, resource)
);

ALTER TABLE dbaas.sales_clients ENABLE ROW LEVEL SECURITY;
ALTER TABLE dbaas.package_publishers ENABLE ROW LEVEL SECURITY;
ALTER TABLE dbaas.registration_reviewers ENABLE ROW LEVEL SECURITY;
ALTER TABLE dbaas.package_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE dbaas.registrations ENABLE ROW LEVEL SECURITY;
ALTER TABLE dbaas.entitlements ENABLE ROW LEVEL SECURITY;
ALTER TABLE dbaas.sales_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON dbaas.sales_clients, dbaas.package_publishers, dbaas.registration_reviewers,
    dbaas.package_versions, dbaas.registrations, dbaas.entitlements, dbaas.sales_audit
    FROM PUBLIC, dbaas_api, dbaas_worker, dbaas_catalog_importer;

ALTER TABLE dbaas.instances
    ADD COLUMN profile_code text,
    ADD COLUMN catalog_code text GENERATED ALWAYS AS (coalesce(profile_code, offering_code)) STORED,
    ADD COLUMN entitlement_id uuid,
    ADD CHECK ((profile_code IS NULL) = (entitlement_id IS NULL)),
    ADD CHECK (profile_code IS NULL OR catalog_digest IS NOT NULL),
    DROP CONSTRAINT instances_offering_code_catalog_digest_fkey,
    ADD FOREIGN KEY (catalog_code, catalog_digest) REFERENCES dbaas.catalog_revisions (code, digest),
    ADD FOREIGN KEY (entitlement_id, project_id, offering_code)
        REFERENCES dbaas.entitlements (id, project_id, package_version_code);
CREATE INDEX instances_entitlement ON dbaas.instances (entitlement_id) WHERE entitlement_id IS NOT NULL;

CREATE FUNCTION dbaas.guard_offering_kind() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.kind = 'legacy' THEN RAISE EXCEPTION 'legacy offering set is fixed'; END IF;
    ELSIF NEW.kind IS DISTINCT FROM OLD.kind OR NEW.profile_code IS DISTINCT FROM OLD.profile_code THEN
        RAISE EXCEPTION 'immutable offering identity';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER guard_offering_kind BEFORE INSERT OR UPDATE OF kind, profile_code ON dbaas.offerings
    FOR EACH ROW EXECUTE FUNCTION dbaas.guard_offering_kind();

CREATE OR REPLACE FUNCTION dbaas.bind_catalog_offering() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NEW.kind = 'commercial' AND EXISTS (
        SELECT FROM dbaas.offerings
        WHERE kind = 'legacy' AND code = NEW.profile_code AND catalog_digest = NEW.catalog_digest
    ) THEN
        RAISE EXCEPTION 'catalog revision already bound to a legacy offering' USING ERRCODE = 'DB422';
    END IF;
    SELECT engine, engine_version, spec INTO NEW.engine, NEW.engine_version, NEW.spec
    FROM dbaas.catalog_revisions WHERE code = coalesce(NEW.profile_code, NEW.code) AND digest = NEW.catalog_digest;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'catalog revision unavailable for offering' USING ERRCODE = '23503';
    END IF;
    RETURN NEW;
END
$$;

CREATE OR REPLACE FUNCTION dbaas.pin_instance_catalog_revision() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    published dbaas.offerings%ROWTYPE;
BEGIN
    SELECT * INTO published FROM dbaas.offerings WHERE code = NEW.offering_code;
    IF (NEW.entitlement_id IS NOT NULL) IS DISTINCT FROM (published.kind = 'commercial') OR
       (NEW.profile_code IS NOT NULL AND NEW.profile_code IS DISTINCT FROM published.profile_code) OR
       (NEW.catalog_digest IS NOT NULL AND NEW.catalog_digest IS DISTINCT FROM published.catalog_digest) OR
       (published.catalog_digest IS NOT NULL AND
        (NEW.engine, NEW.engine_version, NEW.spec) IS DISTINCT FROM
        (published.engine, published.engine_version, published.spec)) THEN
        RAISE EXCEPTION 'instance does not match offering or entitlement' USING ERRCODE = '23514';
    END IF;
    NEW.profile_code := published.profile_code;
    NEW.catalog_digest := published.catalog_digest;
    RETURN NEW;
END
$$;

CREATE FUNCTION dbaas.guard_package_version() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'DELETE' OR OLD.retired_at IS NOT NULL OR NEW.retired_at IS NULL OR
       (NEW.code, NEW.terms, NEW.instance_limit, NEW.price, NEW.published_at) IS DISTINCT FROM
       (OLD.code, OLD.terms, OLD.instance_limit, OLD.price, OLD.published_at) THEN
        RAISE EXCEPTION 'immutable package version';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER guard_package_version BEFORE UPDATE OR DELETE ON dbaas.package_versions
    FOR EACH ROW EXECUTE FUNCTION dbaas.guard_package_version();

CREATE FUNCTION dbaas.guard_registration() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'DELETE' OR OLD.status <> 'pending' OR NEW.status = 'pending' OR
       (NEW.id, NEW.project_id, NEW.package_version_code, NEW.requested_at) IS DISTINCT FROM
       (OLD.id, OLD.project_id, OLD.package_version_code, OLD.requested_at) THEN
        RAISE EXCEPTION 'invalid registration transition';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER guard_registration BEFORE UPDATE OR DELETE ON dbaas.registrations
    FOR EACH ROW EXECUTE FUNCTION dbaas.guard_registration();
CREATE TRIGGER immutable_entitlement BEFORE UPDATE OR DELETE ON dbaas.entitlements
    FOR EACH ROW EXECUTE FUNCTION dbaas.immutable();
CREATE TRIGGER immutable_sales_audit BEFORE UPDATE OR DELETE ON dbaas.sales_audit
    FOR EACH ROW EXECUTE FUNCTION dbaas.immutable();

CREATE FUNCTION dbaas.guard_legacy_grant() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM dbaas.offerings WHERE code = NEW.offering_code AND kind = 'legacy') THEN
        RAISE EXCEPTION 'offering is outside the legacy grant set' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER guard_legacy_grant BEFORE INSERT OR UPDATE ON dbaas.project_offerings
    FOR EACH ROW EXECUTE FUNCTION dbaas.guard_legacy_grant();

ALTER TABLE dbaas.offerings ENABLE ROW LEVEL SECURITY;
CREATE POLICY legacy_offering_read ON dbaas.offerings FOR SELECT TO dbaas_api USING (kind = 'legacy');
ALTER TABLE dbaas.project_offerings ENABLE ROW LEVEL SECURITY;
CREATE POLICY member_offering_grant ON dbaas.project_offerings FOR SELECT TO dbaas_api
    USING (project_id IN (SELECT project_id FROM dbaas.project_principals));

CREATE OR REPLACE FUNCTION dbaas.enable_revision(p uuid, c text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    added integer;
    actor_issuer text := current_setting('dbaas.issuer', true);
    actor_subject text := current_setting('dbaas.subject', true);
BEGIN
    IF NOT EXISTS (
        SELECT FROM dbaas.catalog_admins
        WHERE project_id = p AND issuer = actor_issuer AND subject = actor_subject
          AND client_id = current_setting('dbaas.client', true)
    ) OR NOT EXISTS (SELECT FROM dbaas.offerings WHERE code = c AND enabled AND kind = 'legacy') THEN
        RETURN false;
    END IF;
    INSERT INTO dbaas.project_offerings (project_id, offering_code) VALUES (p, c) ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS added = ROW_COUNT;
    IF added = 1 THEN
        INSERT INTO dbaas.access_audit (project_id, issuer, subject, action, resource)
            VALUES (p, actor_issuer, actor_subject, 'enable_offering', c);
    END IF;
    RETURN true;
END
$$;

CREATE FUNCTION dbaas.is_sales_client(client_purpose text) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT EXISTS (
        SELECT FROM dbaas.sales_clients
        WHERE issuer = current_setting('dbaas.issuer', true)
          AND client_id = current_setting('dbaas.client', true) AND purpose = client_purpose
    )
$$;

CREATE FUNCTION dbaas.require_package_publisher() RETURNS void
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NOT dbaas.is_sales_client('admin') OR NOT EXISTS (
        SELECT FROM dbaas.package_publishers
        WHERE issuer = current_setting('dbaas.issuer', true)
          AND subject = current_setting('dbaas.subject', true)
          AND client_id = current_setting('dbaas.client', true)
    ) THEN
        RAISE EXCEPTION 'package publisher not found' USING ERRCODE = 'DB404';
    END IF;
END
$$;

CREATE FUNCTION dbaas.can_provision_project(p uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT EXISTS (
        SELECT FROM dbaas.project_principals
        WHERE project_id = p AND can_provision
          AND issuer = current_setting('dbaas.issuer', true)
          AND subject = current_setting('dbaas.subject', true)
    )
$$;

CREATE FUNCTION dbaas.record_sales_event(event text, p uuid, resource_id text, outcome text, event_at timestamptz)
RETURNS void LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    INSERT INTO dbaas.sales_audit (at, project_id, issuer, subject, client_id, action, resource, result)
    VALUES (event_at, p, current_setting('dbaas.issuer', true), current_setting('dbaas.subject', true),
            current_setting('dbaas.client', true), event, resource_id, outcome)
$$;

CREATE FUNCTION dbaas.package_version_response(v dbaas.package_versions, profile text, digest text) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT jsonb_build_object('code', v.code, 'profile', jsonb_build_object('code', profile, 'digest', digest),
        'terms', v.terms, 'instanceLimit', v.instance_limit, 'price', v.price,
        'status', CASE WHEN v.retired_at IS NULL THEN 'published' ELSE 'retired' END,
        'publishedAt', v.published_at, 'retiredAt', v.retired_at)
$$;

CREATE FUNCTION dbaas.registration_response(r dbaas.registrations) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT jsonb_build_object('id', r.id, 'projectId', r.project_id, 'packageVersionCode', r.package_version_code,
        'profile', jsonb_build_object('code', o.profile_code, 'digest', o.catalog_digest),
        'terms', v.terms, 'instanceLimit', v.instance_limit, 'price', v.price,
        'status', r.status, 'requestedAt', r.requested_at, 'decidedAt', r.decided_at,
        'entitlement', CASE WHEN r.status = 'approved' THEN jsonb_build_object('id', e.id, 'activatedAt', e.activated_at) END)
    FROM dbaas.package_versions v JOIN dbaas.offerings o ON o.code = v.code
    LEFT JOIN dbaas.entitlements e ON e.id = r.id
    WHERE v.code = r.package_version_code
$$;

CREATE FUNCTION dbaas.publish_package(c text, profile text, digest text, conditions text, lim integer, amount jsonb)
RETURNS TABLE(response jsonb, created boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    o dbaas.offerings%ROWTYPE;
    v dbaas.package_versions%ROWTYPE;
BEGIN
    PERFORM dbaas.require_package_publisher();
    IF c IS NULL OR c COLLATE "C" !~ '^[a-z][a-z0-9-]{0,62}@[1-9][0-9]{0,8}$' OR
       profile IS NULL OR profile COLLATE "C" !~ '^[a-z][a-z0-9-]{0,62}@[1-9][0-9]{0,8}$' OR
       digest IS NULL OR digest COLLATE "C" !~ '^[0-9a-f]{64}$' OR
       conditions IS NULL OR octet_length(conditions) NOT BETWEEN 1 AND 4096 OR NOT dbaas.nonblank(conditions) OR
       lim IS NULL OR lim <= 0 OR (amount IS NOT NULL AND NOT dbaas.valid_price(amount)) THEN
        RAISE EXCEPTION 'invalid package version' USING ERRCODE = 'DB400';
    END IF;

    -- There may be no row to lock yet. Serialize publishers and retirement
    -- on the selector, and let the offering primary key arbitrate collisions.
    PERFORM pg_advisory_xact_lock(hashtextextended(c, 257006));
    SELECT * INTO o FROM dbaas.offerings WHERE code = c;
    IF FOUND THEN
        SELECT * INTO v FROM dbaas.package_versions WHERE code = c;
        IF NOT FOUND OR (o.profile_code, o.catalog_digest, v.terms, v.instance_limit, v.price) IS DISTINCT FROM
            (profile, digest, conditions, lim, amount) THEN
            RAISE EXCEPTION 'package version selector already in use' USING ERRCODE = 'DB409';
        END IF;
        RETURN QUERY SELECT dbaas.package_version_response(v, profile, digest), false;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT FROM dbaas.catalog_revisions cr WHERE cr.code = profile AND cr.digest = publish_package.digest) THEN
        RAISE EXCEPTION 'catalog revision unavailable' USING ERRCODE = 'DB422';
    END IF;
    INSERT INTO dbaas.offerings (code, kind, profile_code, catalog_digest)
        VALUES (c, 'commercial', profile, digest) ON CONFLICT (code) DO NOTHING;
    IF NOT FOUND THEN RAISE EXCEPTION 'package version selector already in use' USING ERRCODE = 'DB409'; END IF;
    INSERT INTO dbaas.package_versions (code, terms, instance_limit, price)
        VALUES (c, conditions, lim, amount) RETURNING * INTO v;
    PERFORM dbaas.record_sales_event('publish', NULL, c, 'published', v.published_at);
    RETURN QUERY SELECT dbaas.package_version_response(v, profile, digest), true;
END
$$;

CREATE FUNCTION dbaas.retire_package(c text) RETURNS TABLE(response jsonb, created boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    o dbaas.offerings%ROWTYPE;
    v dbaas.package_versions%ROWTYPE;
BEGIN
    PERFORM dbaas.require_package_publisher();
    PERFORM pg_advisory_xact_lock(hashtextextended(c, 257006));
    SELECT * INTO v FROM dbaas.package_versions WHERE code = c FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'package unavailable' USING ERRCODE = 'DB422'; END IF;
    IF v.retired_at IS NULL THEN
        UPDATE dbaas.package_versions SET retired_at = greatest(clock_timestamp(), published_at)
            WHERE code = c RETURNING * INTO v;
        PERFORM dbaas.record_sales_event('retire', NULL, c, 'retired', v.retired_at);
    END IF;
    SELECT * INTO STRICT o FROM dbaas.offerings WHERE code = c;
    RETURN QUERY SELECT dbaas.package_version_response(v, o.profile_code, o.catalog_digest), false;
END
$$;

CREATE FUNCTION dbaas.register_package(p uuid, c text) RETURNS TABLE(response jsonb, created boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v dbaas.package_versions%ROWTYPE;
    r dbaas.registrations%ROWTYPE;
BEGIN
    IF NOT dbaas.is_sales_client('portal') OR NOT dbaas.can_provision_project(p) THEN
        RAISE EXCEPTION 'project not found' USING ERRCODE = 'DB404';
    END IF;
    SELECT * INTO v FROM dbaas.package_versions WHERE code = c FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'package unavailable' USING ERRCODE = 'DB422'; END IF;
    SELECT * INTO r FROM dbaas.registrations WHERE project_id = p AND package_version_code = c;
    IF FOUND THEN
        RETURN QUERY SELECT dbaas.registration_response(r), false;
        RETURN;
    END IF;
    IF v.retired_at IS NOT NULL THEN RAISE EXCEPTION 'package retired' USING ERRCODE = 'DB422'; END IF;

    INSERT INTO dbaas.registrations (project_id, package_version_code) VALUES (p, c)
        ON CONFLICT (project_id, package_version_code) DO NOTHING RETURNING * INTO r;
    IF FOUND THEN
        PERFORM dbaas.record_sales_event('register', p, r.id::text, 'pending', r.requested_at);
        RETURN QUERY SELECT dbaas.registration_response(r), true;
    ELSE
        -- READ COMMITTED sees the winning insert in this next statement.
        SELECT * INTO STRICT r FROM dbaas.registrations WHERE project_id = p AND package_version_code = c;
        RETURN QUERY SELECT dbaas.registration_response(r), false;
    END IF;
END
$$;

CREATE FUNCTION dbaas.decide_registration(p uuid, registration_id uuid, decision text)
RETURNS TABLE(response jsonb, created boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    r dbaas.registrations%ROWTYPE;
    outcome text;
BEGIN
    IF NOT dbaas.is_sales_client('admin') OR NOT EXISTS (
        SELECT FROM dbaas.registration_reviewers
        WHERE project_id = p AND issuer = current_setting('dbaas.issuer', true)
          AND subject = current_setting('dbaas.subject', true) AND client_id = current_setting('dbaas.client', true)
    ) THEN
        RAISE EXCEPTION 'registration not found' USING ERRCODE = 'DB404';
    END IF;
    outcome := CASE decision WHEN 'approve' THEN 'approved' WHEN 'reject' THEN 'rejected' END;
    IF outcome IS NULL THEN RAISE EXCEPTION 'invalid decision' USING ERRCODE = 'DB400'; END IF;
    SELECT * INTO r FROM dbaas.registrations WHERE id = registration_id AND project_id = p FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'registration not found' USING ERRCODE = 'DB404'; END IF;
    IF r.status <> 'pending' AND r.status <> outcome THEN
        RAISE EXCEPTION 'registration already decided' USING ERRCODE = 'DB409';
    END IF;
    IF r.status = 'pending' THEN
        UPDATE dbaas.registrations SET status = outcome, decided_at = greatest(clock_timestamp(), requested_at)
            WHERE id = r.id RETURNING * INTO r;
        IF outcome = 'approved' THEN
            INSERT INTO dbaas.entitlements (id, project_id, package_version_code, activated_at)
                VALUES (r.id, p, r.package_version_code, r.decided_at);
        END IF;
        PERFORM dbaas.record_sales_event('decide', p, r.id::text, outcome, r.decided_at);
    END IF;
    RETURN QUERY SELECT dbaas.registration_response(r), false;
END
$$;

CREATE FUNCTION dbaas.lock_provision_project(p uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    locked_project uuid;
BEGIN
    IF dbaas.can_provision_project(p) THEN
        SELECT id INTO locked_project FROM dbaas.projects WHERE id = p FOR UPDATE;
    END IF;
    RETURN locked_project;
END
$$;

CREATE FUNCTION dbaas.create_instance(p uuid, request_key text, instance_name text, offering text)
RETURNS SETOF dbaas.operations
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    actor_issuer text := current_setting('dbaas.issuer', true);
    actor_subject text := current_setting('dbaas.subject', true);
    t dbaas.tenants%ROWTYPE;
    project dbaas.projects%ROWTYPE;
    o dbaas.offerings%ROWTYPE;
    op dbaas.operations%ROWTYPE;
    intent bytea;
    tenant uuid;
    instance uuid;
    entitlement uuid;
    package_limit integer;
BEGIN
    IF NOT dbaas.can_provision_project(p) THEN
        RAISE EXCEPTION 'project not found' USING ERRCODE = 'DB404';
    END IF;
    IF request_key IS NULL OR request_key COLLATE "C" !~ '^[A-Za-z0-9._:-]{1,128}$' OR
       instance_name IS NULL OR instance_name COLLATE "C" !~ '^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$' OR
       offering IS NULL OR offering COLLATE "C" !~ '^[a-z][a-z0-9-]{0,62}@[1-9][0-9]{0,8}$' THEN
        RAISE EXCEPTION 'invalid Create request' USING ERRCODE = 'DB400';
    END IF;
    -- Preserve the pre-006 Go JSON field order and compact encoding. These
    -- validated strings are ASCII and never require JSON escaping.
    intent := sha256(convert_to(format('{"name":%s,"offering":%s}', to_json(instance_name), to_json(offering)), 'UTF8'));

    SELECT tenant_id INTO tenant FROM dbaas.projects WHERE id = p;
    SELECT * INTO t FROM dbaas.tenants WHERE id = tenant FOR UPDATE;
    SELECT * INTO project FROM dbaas.projects WHERE id = p AND tenant_id = tenant FOR UPDATE;
    IF NOT FOUND OR NOT dbaas.can_provision_project(p) THEN
        RAISE EXCEPTION 'project not found' USING ERRCODE = 'DB404';
    END IF;
    SELECT * INTO o FROM dbaas.offerings WHERE code = offering;
    IF o.kind = 'commercial' AND NOT dbaas.is_sales_client('portal') THEN
        RAISE EXCEPTION 'project not found' USING ERRCODE = 'DB404';
    END IF;
    SELECT * INTO op FROM dbaas.operations
        WHERE project_id = p AND issuer = actor_issuer AND subject = actor_subject
          AND op_type = 'CREATE' AND idem_key = request_key;
    IF FOUND THEN
        IF NOT dbaas.is_sales_client('portal') AND EXISTS (
            SELECT FROM dbaas.instances i WHERE i.id = op.instance_id AND i.entitlement_id IS NOT NULL
        ) THEN
            RAISE EXCEPTION 'project not found' USING ERRCODE = 'DB404';
        END IF;
        IF op.fingerprint <> intent THEN RAISE EXCEPTION 'Create intent differs' USING ERRCODE = 'DB409'; END IF;
        RETURN NEXT op;
        RETURN;
    END IF;

    IF o.kind = 'commercial' THEN
        SELECT e.id, v.instance_limit INTO entitlement, package_limit
        FROM dbaas.entitlements e JOIN dbaas.package_versions v ON v.code = e.package_version_code
        WHERE e.project_id = p AND e.package_version_code = offering;
        IF NOT FOUND THEN RAISE EXCEPTION 'entitlement unavailable' USING ERRCODE = 'DB422'; END IF;
    ELSIF o.kind IS DISTINCT FROM 'legacy' OR NOT o.enabled OR NOT EXISTS (
        SELECT FROM dbaas.project_offerings WHERE project_id = p AND offering_code = offering
    ) THEN
        RAISE EXCEPTION 'offering unavailable' USING ERRCODE = 'DB422';
    END IF;
    IF t.reserved >= t.instance_limit OR project.reserved >= project.instance_limit OR
       (entitlement IS NOT NULL AND (
           SELECT count(*) FROM dbaas.instances i JOIN dbaas.reservations r ON r.instance_id = i.id
           WHERE i.entitlement_id = entitlement AND r.phase IN ('held', 'used')
       ) >= package_limit) THEN
        RAISE EXCEPTION 'instance quota exceeded' USING ERRCODE = 'DB429';
    END IF;

    instance := gen_random_uuid();
    INSERT INTO dbaas.instances (id, project_id, tenant_id, cluster_id, namespace, resource_name, name,
                                offering_code, engine, engine_version, spec, entitlement_id)
        VALUES (instance, p, tenant, project.cluster_id, project.namespace, 'db-' || instance, instance_name,
                offering, o.engine, o.engine_version, o.spec, entitlement);
    INSERT INTO dbaas.operations (id, instance_id, project_id, tenant_id, cluster_id, issuer, subject, idem_key, fingerprint)
        VALUES (gen_random_uuid(), instance, p, tenant, project.cluster_id, actor_issuer, actor_subject, request_key, intent)
        RETURNING * INTO op;
    UPDATE dbaas.tenants SET reserved = reserved + 1 WHERE id = tenant;
    UPDATE dbaas.projects SET reserved = reserved + 1 WHERE id = p;
    INSERT INTO dbaas.audit (id, operation_id, action, principal)
        VALUES (gen_random_uuid(), op.id, 'create_requested', actor_subject);
    RETURN NEXT op;
END
$$;

REVOKE INSERT ON dbaas.instances, dbaas.operations FROM dbaas_api;
REVOKE UPDATE (reserved) ON dbaas.tenants, dbaas.projects FROM dbaas_api;
DROP POLICY api_instance_create ON dbaas.instances;
DROP POLICY tenant_write ON dbaas.tenants;
DROP POLICY project_write ON dbaas.projects;
ALTER POLICY api_operation_create ON dbaas.operations WITH CHECK (
    op_type = 'RECONCILE' AND project_id IN (SELECT project_id FROM dbaas.project_principals WHERE can_provision)
    AND issuer = current_setting('dbaas.issuer', true) AND subject = current_setting('dbaas.subject', true)
    AND state = 'pending' AND fence = 0 AND lease_until IS NULL
);
GRANT INSERT (id, instance_id, project_id, tenant_id, cluster_id, issuer, subject, idem_key, fingerprint, op_type)
    ON dbaas.operations TO dbaas_api;
ALTER POLICY audit_append ON dbaas.audit TO dbaas_worker;
CREATE POLICY api_reconcile_audit ON dbaas.audit FOR INSERT TO dbaas_api WITH CHECK (
    action = 'reconcile_requested' AND principal = current_setting('dbaas.subject', true)
    AND operation_id IN (SELECT id FROM dbaas.operations WHERE op_type = 'RECONCILE'
                         AND issuer = current_setting('dbaas.issuer', true)
                         AND subject = current_setting('dbaas.subject', true))
);

REVOKE ALL ON FUNCTION dbaas.nonblank(text), dbaas.valid_price(jsonb), dbaas.guard_offering_kind(), dbaas.guard_package_version(),
    dbaas.guard_registration(), dbaas.guard_legacy_grant(), dbaas.is_sales_client(text),
    dbaas.require_package_publisher(), dbaas.can_provision_project(uuid),
    dbaas.record_sales_event(text, uuid, text, text, timestamptz),
    dbaas.package_version_response(dbaas.package_versions, text, text),
    dbaas.registration_response(dbaas.registrations) FROM PUBLIC;
REVOKE ALL ON FUNCTION dbaas.publish_package(text, text, text, text, integer, jsonb), dbaas.retire_package(text),
    dbaas.register_package(uuid, text), dbaas.decide_registration(uuid, uuid, text),
    dbaas.lock_provision_project(uuid), dbaas.create_instance(uuid, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION dbaas.publish_package(text, text, text, text, integer, jsonb), dbaas.retire_package(text),
    dbaas.register_package(uuid, text), dbaas.decide_registration(uuid, uuid, text),
    dbaas.lock_provision_project(uuid), dbaas.create_instance(uuid, text, text, text) TO dbaas_api;
COMMIT;

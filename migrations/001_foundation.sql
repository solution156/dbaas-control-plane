-- Run against a dedicated metadata database as the schema owner. Runtime roles
-- dbaas_api and dbaas_worker must already exist and must not own this schema.
BEGIN;
CREATE SCHEMA dbaas;
REVOKE ALL ON SCHEMA dbaas FROM PUBLIC;
GRANT USAGE ON SCHEMA dbaas TO dbaas_api, dbaas_worker;

CREATE TABLE dbaas.tenants (
    id uuid PRIMARY KEY, name text NOT NULL UNIQUE,
    instance_limit integer NOT NULL CHECK (instance_limit >= 0),
    reserved integer NOT NULL DEFAULT 0 CHECK (reserved >= 0 AND reserved <= instance_limit)
);
CREATE TABLE dbaas.clusters (id uuid PRIMARY KEY, region text NOT NULL);
CREATE TABLE dbaas.projects (
    id uuid PRIMARY KEY, tenant_id uuid NOT NULL REFERENCES dbaas.tenants,
    cluster_id uuid NOT NULL REFERENCES dbaas.clusters,
    namespace text NOT NULL CHECK (length(namespace) <= 63 AND namespace ~ '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$'),
    instance_limit integer NOT NULL CHECK (instance_limit >= 0),
    reserved integer NOT NULL DEFAULT 0 CHECK (reserved >= 0 AND reserved <= instance_limit),
    UNIQUE (id, tenant_id), UNIQUE (id, tenant_id, cluster_id, namespace), UNIQUE (cluster_id, namespace)
);
CREATE TABLE dbaas.project_principals (
    project_id uuid NOT NULL REFERENCES dbaas.projects, issuer text NOT NULL, subject text NOT NULL,
    can_provision boolean NOT NULL DEFAULT false, PRIMARY KEY (project_id, issuer, subject)
);
CREATE TABLE dbaas.worker_bindings (
    principal name NOT NULL, cluster_id uuid NOT NULL REFERENCES dbaas.clusters,
    PRIMARY KEY (principal, cluster_id)
);
CREATE TABLE dbaas.offerings (
    code text PRIMARY KEY, engine text NOT NULL, engine_version text NOT NULL,
    spec jsonb NOT NULL CHECK (jsonb_typeof(spec) = 'object'), enabled boolean NOT NULL DEFAULT false
);
CREATE TABLE dbaas.project_offerings (
    project_id uuid NOT NULL REFERENCES dbaas.projects, offering_code text NOT NULL REFERENCES dbaas.offerings,
    PRIMARY KEY (project_id, offering_code)
);
CREATE TABLE dbaas.instances (
    id uuid PRIMARY KEY, project_id uuid NOT NULL, tenant_id uuid NOT NULL,
    cluster_id uuid NOT NULL, namespace text NOT NULL, resource_name text NOT NULL,
    name text NOT NULL, offering_code text NOT NULL REFERENCES dbaas.offerings,
    engine text NOT NULL, engine_version text NOT NULL, spec jsonb NOT NULL,
    UNIQUE (project_id, name), UNIQUE (cluster_id, namespace, resource_name),
    UNIQUE (id, project_id, tenant_id, cluster_id),
    FOREIGN KEY (project_id, tenant_id, cluster_id, namespace)
      REFERENCES dbaas.projects (id, tenant_id, cluster_id, namespace)
);
CREATE TABLE dbaas.operations (
    id uuid PRIMARY KEY, instance_id uuid NOT NULL, project_id uuid NOT NULL,
    tenant_id uuid NOT NULL, cluster_id uuid NOT NULL,
    issuer text NOT NULL, subject text NOT NULL, idem_key text NOT NULL, fingerprint bytea NOT NULL,
    state text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','provisioning','succeeded','blocked')),
    run_after timestamptz NOT NULL DEFAULT now(), lease_until timestamptz,
    fence bigint NOT NULL DEFAULT 0, remote_uid text, observed_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (project_id, issuer, subject, idem_key), UNIQUE (instance_id),
    FOREIGN KEY (instance_id, project_id, tenant_id, cluster_id)
      REFERENCES dbaas.instances (id, project_id, tenant_id, cluster_id)
);
CREATE INDEX worker_queue ON dbaas.operations (cluster_id, run_after, created_at) WHERE state IN ('pending','provisioning');
CREATE TABLE dbaas.audit (
    id uuid PRIMARY KEY, operation_id uuid NOT NULL REFERENCES dbaas.operations,
    action text NOT NULL, principal text NOT NULL, at timestamptz NOT NULL DEFAULT now()
);

-- The trusted API sets these only within its request transaction. The runtime
-- credentials are not tenant credentials; RLS complements API authorization.
ALTER TABLE dbaas.project_principals ENABLE ROW LEVEL SECURITY;
CREATE POLICY principal_scope ON dbaas.project_principals FOR SELECT TO dbaas_api
    USING (issuer = current_setting('dbaas.issuer',true) AND subject = current_setting('dbaas.subject',true));
ALTER TABLE dbaas.tenants ENABLE ROW LEVEL SECURITY;
ALTER TABLE dbaas.projects ENABLE ROW LEVEL SECURITY;
CREATE POLICY project_read ON dbaas.projects FOR SELECT TO dbaas_api
    USING (id IN (SELECT project_id FROM dbaas.project_principals));
CREATE POLICY project_write ON dbaas.projects FOR UPDATE TO dbaas_api
    USING (id IN (SELECT project_id FROM dbaas.project_principals WHERE can_provision));
CREATE POLICY tenant_read ON dbaas.tenants FOR SELECT TO dbaas_api
    USING (id IN (SELECT tenant_id FROM dbaas.projects));
CREATE POLICY tenant_write ON dbaas.tenants FOR UPDATE TO dbaas_api
    USING (id IN (SELECT tenant_id FROM dbaas.projects WHERE id IN (SELECT project_id FROM dbaas.project_principals WHERE can_provision)));
ALTER TABLE dbaas.worker_bindings ENABLE ROW LEVEL SECURITY;
CREATE POLICY own_worker ON dbaas.worker_bindings FOR SELECT TO dbaas_worker USING (principal = session_user);
ALTER TABLE dbaas.instances ENABLE ROW LEVEL SECURITY;
ALTER TABLE dbaas.operations ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_instance_read ON dbaas.instances FOR SELECT TO dbaas_api
    USING (project_id IN (SELECT project_id FROM dbaas.project_principals));
CREATE POLICY api_instance_create ON dbaas.instances FOR INSERT TO dbaas_api
    WITH CHECK (project_id IN (SELECT project_id FROM dbaas.project_principals WHERE can_provision));
CREATE POLICY api_operation_read ON dbaas.operations FOR SELECT TO dbaas_api
    USING (project_id IN (SELECT project_id FROM dbaas.project_principals));
CREATE POLICY api_operation_create ON dbaas.operations FOR INSERT TO dbaas_api WITH CHECK (
    project_id IN (SELECT project_id FROM dbaas.project_principals WHERE can_provision)
    AND issuer = current_setting('dbaas.issuer',true) AND subject = current_setting('dbaas.subject',true)
    AND state = 'pending' AND fence = 0 AND lease_until IS NULL AND remote_uid IS NULL
);
CREATE POLICY worker_instance_read ON dbaas.instances FOR SELECT TO dbaas_worker
    USING (cluster_id IN (SELECT cluster_id FROM dbaas.worker_bindings));
CREATE POLICY worker_operation ON dbaas.operations TO dbaas_worker
    USING (cluster_id IN (SELECT cluster_id FROM dbaas.worker_bindings));
ALTER TABLE dbaas.audit ENABLE ROW LEVEL SECURITY;
CREATE POLICY audit_append ON dbaas.audit FOR INSERT TO dbaas_api, dbaas_worker
    WITH CHECK (operation_id IN (SELECT id FROM dbaas.operations));

GRANT SELECT ON dbaas.project_principals, dbaas.tenants, dbaas.projects, dbaas.offerings,
    dbaas.project_offerings, dbaas.instances, dbaas.operations TO dbaas_api;
GRANT UPDATE (reserved) ON dbaas.tenants, dbaas.projects TO dbaas_api;
GRANT INSERT ON dbaas.instances, dbaas.operations TO dbaas_api;
GRANT SELECT ON dbaas.worker_bindings, dbaas.instances, dbaas.operations TO dbaas_worker;
GRANT UPDATE (state, run_after, lease_until, fence, remote_uid, observed_at) ON dbaas.operations TO dbaas_worker;
GRANT INSERT ON dbaas.audit TO dbaas_api, dbaas_worker;
COMMIT;

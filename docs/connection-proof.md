# Supervised PostgreSQL connection proof

Migration [009](../migrations/009_connection_proofs.sql) is a local candidate for the imported PostgreSQL regression profile. An authorized connection reader receives `409` until there is a current proof. A non-reader receives `404`. A successful response still carries `host`, `port`, `sslmode`, `brokerRef` and `caRef` with `Cache-Control: no-store`. The instance status still reports operator observation separately. An expired or invalidated descriptor stays stored so both recovery checks continue to fence previously published targets.

## Prepare a disposable fixture

Apply migrations 001–009 in order as the metadata schema owner. Provision a dedicated login for the command and grant only these permissions in the fixture database. Use peer authentication on a trusted, access-controlled local metadata socket, mapping an exclusive OS identity to that login. The authenticated login is checked by `session_user` inside the definer functions. Never share this login with the API, Worker or a tenant. The runner is trusted to execute the probe and honestly report the certificate bound within its assigned placements. Anyone who controls its login can manufacture a successful report within that scope.

```sql
CREATE ROLE fixture_prober LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT CONNECT ON DATABASE fixture_metadata TO fixture_prober;
GRANT USAGE ON SCHEMA dbaas TO fixture_prober;
GRANT EXECUTE ON FUNCTION dbaas.begin_connection_probe(uuid, uuid, uuid),
    dbaas.finish_connection_probe(uuid, uuid, uuid, uuid, timestamptz) TO fixture_prober;
```

The login should own no database or schema objects and have no role memberships or direct product table privileges. Grant it no owner functions. Grant database and socket access only to the expected fixture users. A different login needs its own explicit grants and owner enrollment.

Prepare a separate disposable tenant PostgreSQL database. Configure a TLS-only HBA rule scoped to the target database and app login with `scram-sha-256` and configure a trusted server leaf with the exact fixture DNS SAN. Use a single DNS address. The restricted app login must have its own credential, no role memberships, no elevated attributes, no schema creation or ownership, and no ownership or writes on the fixture identity table. Revoke fixture database and schema privileges inherited via PUBLIC. The schema owner prepares the following relations and inserts exactly one independently assigned identity row using the checked target, project, instance, placement and UID. The independent `target_id` identifies the fixture database. Use an otherwise empty fixture marker table with no triggers or rules.

```sql
CREATE SCHEMA dbaas_probe;
CREATE TABLE dbaas_probe.identity (
    target_id uuid PRIMARY KEY, project_id uuid NOT NULL, instance_id uuid NOT NULL,
    placement_id uuid NOT NULL, remote_uid text NOT NULL
);
CREATE TABLE dbaas_probe.marker (id uuid PRIMARY KEY);
GRANT USAGE ON SCHEMA dbaas_probe TO fixture_app;
GRANT SELECT ON dbaas_probe.identity TO fixture_app;
GRANT SELECT, INSERT ON dbaas_probe.marker TO fixture_app;
```

As metadata schema owner call `dbaas.enroll_connection_binding` with the actual project, instance, placement, imported catalog digest and UID. Supply the dedicated prober role, canonical DNS hostname and port, the independently approved single IP address (`approved_ip`), expected database, app role and target UUID. The fixture must reject a name that resolves to any other address before opening a connection. An address change requires invalidation and a new enrollment; the owner must fence DNS changes outside this flow. Supply two new opaque UUIDs for the CA and credential versions. Bind the CA bundle's SHA-256, the server leaf's DER SHA-256, and the owner's finite credential-validity deadline. The digests are of public certificates. Validate the endpoint, fixture identity, TLS material, app grants and broker ACL independently before enrollment. The schema owner is the authority for these synthetic bindings and keeps each version immutable. Each enrollment uses new references, even on a return to previous material.

Make the CA bundle available as `<ca-version-uuid>.ca.pem` and the exact version's password as `<credential-version-uuid>.password` in a private directory accessible only to the runner. Use regular files with mode `0600`, preserve the exact password bytes without a trailing newline, and keep passwords out of argv, environment, SQL, logs and metadata. Provision the restricted credential and version files through the fixture owner's private process. The runner verifies the public CA bundle digest and leaf pin. Correspondence between the opaque credential version and the file comes from the owner-controlled mapping.

## Probe and publish

Build `go build -mod=readonly -o /path/to/connection-probe ./cmd/connection-probe` in the Control Plane checkout. Run the standalone binary under the mapped OS identity.

```bash
/path/to/connection-probe -metadata-socket /path/to/fixture/socket \
  -metadata-database fixture_metadata -metadata-user fixture_prober \
  -material-dir /path/to/private/fixture/material \
  -project "$project_uuid" -instance "$instance_uuid" -placement "$placement_uuid"
```

Begin records the exact latest trusted ready observation and database start time. It supersedes any preceding attempt, so a failed replacement leaves the descriptor pending. The command opens one tenant session, checks the CA chain, hostname, exact DNS SAN and enrolled leaf, requires channel-bound SCRAM, checks database, app login and fixture identity, then writes and reads a synthetic marker in a transaction and rolls back. It keeps no metadata transaction open during the tenant probe. Only a successful check and rollback call finish with the existing attempt and earliest certificate expiry in the verified chain. The metadata attempt must finish within 30 seconds. Proof expires at the earliest of five minutes from database start, the credential deadline, and the certificate deadline. A later same-UID and generation observation may refresh readiness. A superseded or expired proof cannot be renewed by an observation or a repeated finish.

On transport failure during finish, the operator can inspect the exact attempt and corresponding attestation audit as metadata owner. Beginning another attempt intentionally makes any existing proof pending. The historical `scripts/attest-connection.sql` applies through migration 008.

## Rotation and cutover

Before an endpoint, UID, CA, certificate, credential, identity, prober assignment or its access can change, the metadata owner calls `dbaas.invalidate_connection_binding(project, instance, placement, current_epoch)` and commits. Require a true result before making the change. An uncertain change stays pending. After confirming the new external state, the owner enrolls a new epoch and new opaque version UUIDs, then runs a new probe. Identify and fence every path able to make a change before enabling this workflow outside the local fixture. Maintain the existing external restore fence through restore and app verification, and enroll only after the restore supervisor releases it.

A site cutover requires the owner to choose an authoritative enrollment and rotation source, broker redemption and revocation policy, clock and metadata-restore fencing, and a transition plan for existing descriptors. Turning on 009 without existing proof intentionally takes those descriptors out of service. Keep the route fenced during any rollback that restores legacy read behavior. The local fixture establishes controlled invalidation. Changes outside the owner authority can remain undetected until proof expires.

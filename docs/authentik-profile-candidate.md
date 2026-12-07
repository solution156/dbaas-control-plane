# Authentik OIDC profile — candidate, not deployment approval

The `authentik-introspect` API profile supports two explicitly configured,
distinct OIDC issuers and clients (Portal and Admin). It verifies the JWT
signature, issuer, initiating client, timestamps, scope and audience, then
requires active introspection and matching claims. The accepted audience is
either the resource server alone or exactly the resource server and the
initiating client. Duplicate, extra or unrelated audience values are rejected;
the introspection audience must describe the same set as the signed token.
An ID token must never be accepted as an API access token.

## Site inputs (provided separately, never commit credentials)

- Set `DBAAS_TOKEN_PROFILE=authentik-introspect`, `DBAAS_OIDC_ISSUER`,
  `DBAAS_OIDC_AUDIENCE`, `DBAAS_OIDC_CA_FILE`, `DBAAS_AK_CONFIG` and
  `DBAAS_INTROSPECTION_SECRET_FILE` to values for the actual site. The API
  requires HTTPS and verifies the identity server against its configured CA.
- Configure two distinct issuer/client pairs, the introspection endpoint, a
  confidential introspection client, and the required resource scope in
  `DBAAS_AK_CONFIG`. Configure the identity provider to permit that confidential
  client to introspect the two front-end providers' access tokens.
- When an identity-provider scope mapping emits the two-audience form, its
  audience must contain exactly the API resource identifier and the issuing
  frontend's client identifier; `azp` must identify that same frontend. The
  ID token must remain valid for the frontend. Validate this behavior and token
  revocation against the pinned identity-provider version before use.
- The API cursor signing key is a shared, unpadded base64url encoding of
  **exactly 32 random bytes**. Supply it through `DBAAS_CURSOR_KEY_FILE` from a
  managed Secret, never source control. A missing or invalid key leaves the new
  read routes unavailable even if readiness succeeds. Coordinate rotations
  between replicas; outstanding cursors will no longer validate.
- Register the exact issuer/client pairs and purposes in the metadata database
  through an authorized, reviewed provisioning procedure. Registration of a
  client alone does not grant any user access to any project.

## Acceptance is separate from source publication

The Authentik profile has been tested with synthetic unit cases and a local
cluster using temporary accounts. That does not prove a new cluster's TLS,
identity mappings, network, runtime image, account provisioning or tenant
isolation. Before exposing a site, test authorized and unauthorized project
access, ID-token rejection, client separation, revocation, expiry, wrong CA/SAN,
and identity-provider outages on the exact packaged image. Test the UI against
that same deployment. Never disable TLS verification to pass these checks.

The current project is still a **candidate**, not an approved product release:
the reviewed package path, application account provisioning, verified SQL/TLS,
backup/restore, the pilot gate and the DB-08/DB-09 requirements are not complete.
A Git `main` commit is not a release image, a proven installation, or approval
to host customer data. Consult the GitOps owner runbook and review the exact
artifacts and site-specific manifests before any deployment.

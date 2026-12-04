-- Exhaustive for legacy-instances.sql's two rows; unrelated to site data.
DO $$
BEGIN
  IF (SELECT count(*) FROM dbaas.instances) <> 2 OR (SELECT count(*) FROM dbaas.operations) <> 2 OR (SELECT count(*) FROM dbaas.audit WHERE action='create_requested') <> 2 THEN
    RAISE EXCEPTION 'baseline instance, operation or request audit lost';
  END IF;
  IF (SELECT count(*) FROM dbaas.instances i JOIN dbaas.operations o ON i.id=o.instance_id AND o.project_id=i.project_id AND o.tenant_id=i.tenant_id
      JOIN dbaas.audit a ON a.operation_id=o.id AND a.principal=o.subject AND a.action='create_requested'
      WHERE i.id::text='40000000-0000-4000-8000-' || right(i.project_id::text,12)
      AND o.id::text='50000000-0000-4000-8000-' || right(i.project_id::text,12)
      AND a.id::text='60000000-0000-4000-8000-' || right(i.project_id::text,12)
      AND o.remote_uid='fixture-uid-' || o.subject AND o.fence=2 AND o.observed_at IS NOT NULL
      AND o.state=CASE WHEN o.subject='alice' THEN 'succeeded' ELSE 'blocked' END
      AND o.issuer='https://idp.example.invalid' AND o.idem_key='legacy-first'
      AND o.fingerprint=sha256(convert_to('{"name":"legacy-db","offering":"postgres@1"}','UTF8'))) <> 2 THEN
    RAISE EXCEPTION 'baseline ownership, identity, outcome, replay or audit changed';
  END IF;
  IF (SELECT sum(reserved) FROM dbaas.projects) <> 2 OR (SELECT sum(reserved) FROM dbaas.tenants) <> 2 THEN
    RAISE EXCEPTION 'occupied legacy slots were lost or duplicated';
  END IF;
  IF EXISTS (SELECT FROM pg_constraint c WHERE c.conrelid='dbaas.operations'::regclass AND c.contype='u'
     AND pg_get_constraintdef(c.oid)='UNIQUE (instance_id)') THEN
    RAISE EXCEPTION 'baseline permanent one-operation limit still in force';
  END IF;
END $$;

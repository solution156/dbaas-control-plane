-- Run with the exact same TLS service file, DB and restore login as pg_restore, under an exclusive site write fence.
-- Fail unless explicitly created for this restore and still empty. Not a substitute for matching target service to the ticket.
SELECT (current_database()=:'target_db' AND current_user=:'restore_role' AND NOT EXISTS(SELECT FROM pg_roles WHERE rolname=current_user AND (rolsuper OR rolbypassrls)) AND NOT EXISTS(SELECT FROM pg_namespace WHERE nspname NOT IN ('pg_catalog','public','information_schema') AND nspname !~ '^pg_(toast|temp)' ) AND NOT EXISTS(SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public') AND NOT EXISTS(SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public') AND NOT EXISTS(SELECT FROM pg_type t JOIN pg_namespace n ON n.oid=t.typnamespace WHERE n.nspname='public') AND NOT EXISTS(SELECT FROM pg_extension WHERE extname<>'plpgsql') AND NOT EXISTS(SELECT FROM pg_largeobject_metadata)) AS empty_target \gset
\if :empty_target
\echo Empty target and expected restricted login confirmed
\else
DO $$ BEGIN RAISE EXCEPTION 'wrong target/login or database is not empty'; END $$;
\endif

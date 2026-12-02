package core

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"regexp"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

var (
	ErrInvalid      = errors.New("invalid request")
	ErrNotFound     = errors.New("not found")
	ErrConflict     = errors.New("request conflict")
	ErrQuota        = errors.New("instance quota exceeded")
	ErrOffering     = errors.New("offering unavailable")
	ErrLeaseLost    = errors.New("operation lease lost")
	UUID            = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	namePattern     = regexp.MustCompile(`^[a-z][a-z0-9-]{0,61}[a-z0-9]$|^[a-z]$`)
	offeringPattern = regexp.MustCompile(`^[a-z][a-z0-9-]{0,62}@[1-9][0-9]{0,8}$`)
	keyPattern      = regexp.MustCompile(`^[a-zA-Z0-9._:-]{1,128}$`)
)

type Store struct{ DB *pgxpool.Pool }
type Actor struct{ Issuer, Subject string }
type CreateRequest struct {
	Name     string `json:"name"`
	Offering string `json:"offering"`
}
type Operation struct {
	ID         string     `json:"id"`
	InstanceID string     `json:"instanceId"`
	State      string     `json:"state"`
	CreatedAt  time.Time  `json:"createdAt"`
	ObservedAt *time.Time `json:"observedAt,omitempty"`
}
type Job struct {
	ID, InstanceID, Namespace, ResourceName, RemoteUID string
	Fence                                              int64
	Spec                                               json.RawMessage
}
type Observation struct {
	UID            string
	Ready, Blocked bool
}

func (s Store) actorTx(ctx context.Context, a Actor) (pgx.Tx, error) {
	if a.Issuer == "" || a.Subject == "" || len(a.Issuer) > 1000 || len(a.Subject) > 255 {
		return nil, ErrInvalid
	}
	tx, err := s.DB.Begin(ctx)
	if err != nil {
		return nil, err
	}
	if _, err = tx.Exec(ctx, `SELECT set_config('dbaas.issuer',$1,true),set_config('dbaas.subject',$2,true)`, a.Issuer, a.Subject); err != nil {
		_ = tx.Rollback(ctx)
		return nil, err
	}
	return tx, nil
}

const columns = `id::text, instance_id::text, state, created_at, observed_at`

func opResult(row pgx.Row) (op Operation, err error) {
	err = row.Scan(&op.ID, &op.InstanceID, &op.State, &op.CreatedAt, &op.ObservedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		err = ErrNotFound
	}
	return
}

// Create serializes reservations in tenant-then-project order. Replay is checked
// inside that lock, before quota, within the same DB transaction as the audit.
func (s Store) Create(ctx context.Context, a Actor, project, key string, r CreateRequest) (Operation, error) {
	if !UUID.MatchString(project) || !keyPattern.MatchString(key) || !namePattern.MatchString(r.Name) || !offeringPattern.MatchString(r.Offering) {
		return Operation{}, ErrInvalid
	}
	payload, _ := json.Marshal(r)
	intent := sha256.Sum256(payload)
	tx, err := s.actorTx(ctx, a)
	if err != nil {
		return Operation{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var tenant, cluster, ns string
	if err = tx.QueryRow(ctx, `SELECT tenant_id::text FROM dbaas.projects p WHERE id=$1 AND EXISTS (SELECT 1 FROM dbaas.project_principals WHERE project_id=p.id AND can_provision)`, project).Scan(&tenant); err != nil {
		return Operation{}, notFound(err)
	}
	var tenantLimit, tenantUsed, projectLimit, projectUsed int
	if err = tx.QueryRow(ctx, `SELECT instance_limit,reserved FROM dbaas.tenants WHERE id=$1 FOR UPDATE`, tenant).Scan(&tenantLimit, &tenantUsed); err != nil {
		return Operation{}, notFound(err)
	}
	if err = tx.QueryRow(ctx, `SELECT cluster_id::text,namespace,instance_limit,reserved FROM dbaas.projects WHERE id=$1 AND tenant_id=$2 FOR UPDATE`, project, tenant).Scan(&cluster, &ns, &projectLimit, &projectUsed); err != nil {
		return Operation{}, notFound(err)
	}
	var same bool
	var previous Operation
	err = tx.QueryRow(ctx, `SELECT `+columns+`, fingerprint=$5 FROM dbaas.operations WHERE project_id=$1 AND issuer=$2 AND subject=$3 AND idem_key=$4`, project, a.Issuer, a.Subject, key, intent[:]).Scan(&previous.ID, &previous.InstanceID, &previous.State, &previous.CreatedAt, &previous.ObservedAt, &same)
	if err == nil {
		if !same {
			return Operation{}, ErrConflict
		}
		return previous, tx.Commit(ctx)
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return Operation{}, err
	}
	var engine, version string
	var spec json.RawMessage
	if err = tx.QueryRow(ctx, `SELECT o.engine,o.engine_version,o.spec FROM dbaas.offerings o JOIN dbaas.project_offerings p ON p.offering_code=o.code WHERE o.code=$1 AND p.project_id=$2 AND o.enabled`, r.Offering, project).Scan(&engine, &version, &spec); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			err = ErrOffering
		}
		return Operation{}, err
	}
	if tenantUsed >= tenantLimit || projectUsed >= projectLimit {
		return Operation{}, ErrQuota
	}
	var instance string
	if err = tx.QueryRow(ctx, `SELECT gen_random_uuid()::text`).Scan(&instance); err != nil {
		return Operation{}, err
	}
	if _, err = tx.Exec(ctx, `INSERT INTO dbaas.instances(id,project_id,tenant_id,cluster_id,namespace,resource_name,name,offering_code,engine,engine_version,spec) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)`, instance, project, tenant, cluster, ns, "db-"+instance, r.Name, r.Offering, engine, version, spec); err != nil {
		var pg *pgconn.PgError
		if errors.As(err, &pg) && pg.Code == "23505" && pg.ConstraintName == "instances_project_id_name_key" {
			err = ErrConflict
		}
		return Operation{}, err
	}
	op, err := opResult(tx.QueryRow(ctx, `INSERT INTO dbaas.operations (id,instance_id,project_id,tenant_id,cluster_id,issuer,subject,idem_key,fingerprint) VALUES(gen_random_uuid(),$1,$2,$3,$4,$5,$6,$7,$8) RETURNING `+columns, instance, project, tenant, cluster, a.Issuer, a.Subject, key, intent[:]))
	if err != nil {
		return Operation{}, err
	}
	for _, q := range []struct{ query, id string }{
		{`UPDATE dbaas.tenants SET reserved=reserved+1 WHERE id=$1`, tenant},
		{`UPDATE dbaas.projects SET reserved=reserved+1 WHERE id=$1`, project},
	} {
		tag, e := tx.Exec(ctx, q.query, q.id)
		if e != nil {
			return Operation{}, e
		}
		if tag.RowsAffected() != 1 {
			return Operation{}, ErrNotFound
		}
	}
	if _, err = tx.Exec(ctx, `INSERT INTO dbaas.audit (id,operation_id,action,principal) VALUES(gen_random_uuid(),$1,'create_requested',$2)`, op.ID, a.Subject); err != nil {
		return Operation{}, err
	}
	return op, tx.Commit(ctx)
}

func notFound(err error) error {
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrNotFound
	}
	return err
}

func (s Store) GetOperation(ctx context.Context, a Actor, project, id string) (Operation, error) {
	if !UUID.MatchString(project) || !UUID.MatchString(id) {
		return Operation{}, ErrInvalid
	}
	tx, err := s.actorTx(ctx, a)
	if err != nil {
		return Operation{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	op, err := opResult(tx.QueryRow(ctx, `SELECT `+columns+` FROM dbaas.operations WHERE project_id=$1 AND id=$2`, project, id))
	if err != nil {
		return Operation{}, err
	}
	return op, tx.Commit(ctx)
}

func (s Store) Claim(ctx context.Context, cluster string, ttl time.Duration) (job Job, err error) {
	if !UUID.MatchString(cluster) || ttl < time.Second || ttl > 10*time.Minute {
		return Job{}, ErrInvalid
	}
	err = s.DB.QueryRow(ctx, `WITH next AS (
   SELECT id FROM dbaas.operations WHERE cluster_id=$1 AND state IN ('pending','provisioning')
    AND run_after<=now() AND (lease_until IS NULL OR lease_until<=now())
   ORDER BY run_after,created_at,id LIMIT 1 FOR UPDATE SKIP LOCKED
 ), claim AS (
   UPDATE dbaas.operations o SET fence=o.fence+1,lease_until=now()+($2::bigint * interval '1 millisecond'), state='provisioning'
   FROM next WHERE o.id=next.id RETURNING o.id,o.fence,o.instance_id,o.remote_uid
 ) SELECT c.id::text,c.fence,c.instance_id::text,coalesce(c.remote_uid,''),i.namespace,i.resource_name,i.spec
   FROM claim c JOIN dbaas.instances i ON i.id=c.instance_id`, cluster, ttl.Milliseconds()).Scan(&job.ID, &job.Fence, &job.InstanceID, &job.RemoteUID, &job.Namespace, &job.ResourceName, &job.Spec)
	return job, notFound(err)
}

// Record refuses observations from expired leases. A retry/blocked operation
// never frees the reservation automatically: the external resource may exist.
func (s Store) Record(ctx context.Context, j Job, o Observation) error {
	if o.Ready && (o.UID == "" || o.Blocked) {
		return ErrInvalid
	}
	state := "provisioning"
	if o.Blocked {
		state = "blocked"
	} else if o.Ready {
		state = "succeeded"
	}
	tx, err := s.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	tag, err := tx.Exec(ctx, `UPDATE dbaas.operations SET state=$3,remote_uid=coalesce(nullif($4,''),remote_uid),
    observed_at=CASE WHEN $4<>'' AND $3<>'blocked' THEN now() ELSE observed_at END,
    run_after=now()+interval '5 seconds',lease_until=NULL WHERE id=$1 AND fence=$2 AND lease_until>now()
    AND (remote_uid IS NULL OR $4='' OR remote_uid=$4)`, j.ID, j.Fence, state, o.UID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return ErrLeaseLost
	}
	if o.Ready || o.Blocked {
		if _, err = tx.Exec(ctx, `INSERT INTO dbaas.audit (id,operation_id,action,principal) VALUES(gen_random_uuid(),$1,$2,session_user)`, j.ID, "create_"+state); err != nil {
			return err
		}
	}
	return tx.Commit(ctx)
}

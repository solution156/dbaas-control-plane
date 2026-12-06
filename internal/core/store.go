package core

import (
	"context"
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
type Actor struct{ Issuer, Subject, ClientID string }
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
	Kind, PlacementID, Revision                        string
	ID, InstanceID, Namespace, ResourceName, RemoteUID string
	Fence                                              int64
	Spec                                               json.RawMessage
}
type Observation struct {
	UID                            string
	Ready, Blocked, NoWrite        bool
	Generation, ObservedGeneration int64
}

func (s Store) actorTx(ctx context.Context, a Actor) (pgx.Tx, error) {
	return s.beginActorTx(ctx, a, "")
}

func (s Store) beginActorTx(ctx context.Context, a Actor, access pgx.TxAccessMode) (pgx.Tx, error) {
	if a.Issuer == "" || a.Subject == "" || len(a.Issuer) > 1000 || len(a.Subject) > 255 {
		return nil, ErrInvalid
	}
	tx, err := s.DB.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.ReadCommitted, AccessMode: access})
	if err != nil {
		return nil, err
	}
	if _, err = tx.Exec(ctx, `SELECT set_config('dbaas.contract','2',true),set_config('dbaas.issuer',$1,true),set_config('dbaas.subject',$2,true),set_config('dbaas.client',$3,true)`, a.Issuer, a.Subject, a.ClientID); err != nil {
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
	tx, err := s.actorTx(ctx, a)
	if err != nil {
		return Operation{}, err
	}
	defer tx.Rollback(ctx)
	op, err := opResult(tx.QueryRow(ctx, `SELECT `+columns+` FROM dbaas.create_instance($1,$2,$3,$4)`, project, key, r.Name, r.Offering))
	if err != nil {
		var pg *pgconn.PgError
		if errors.As(err, &pg) && pg.Code == "23505" && pg.ConstraintName == "instances_project_id_name_key" {
			return Operation{}, ErrConflict
		}
		return Operation{}, salesError(err)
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
	tx, err := workerTx(ctx, s)
	if err != nil {
		return Job{}, err
	}
	defer tx.Rollback(ctx)
	err = tx.QueryRow(ctx, `WITH next AS (
   SELECT id FROM dbaas.operations WHERE cluster_id=$1 AND op_type IN ('CREATE','RECONCILE') AND state IN ('pending','provisioning')
    AND run_after<=now() AND (lease_until IS NULL OR lease_until<=now())
   ORDER BY run_after,created_at,id LIMIT 1 FOR UPDATE SKIP LOCKED
 ), claim AS (
   UPDATE dbaas.operations o SET fence=o.fence+1,lease_until=now()+($2::bigint * interval '1 millisecond'), state='provisioning'
   FROM next WHERE o.id=next.id RETURNING o.id,o.fence,o.instance_id,o.remote_uid,o.placement_id,o.op_type
 ) SELECT c.id::text,c.fence,c.instance_id::text,coalesce(c.remote_uid,''),p.namespace,p.resource_name,i.spec,c.op_type,p.id::text,coalesce(i.catalog_digest,i.revision)
   FROM claim c JOIN dbaas.placements p ON p.id=c.placement_id AND p.phase<>'retired' JOIN dbaas.instances i ON i.id=c.instance_id`, cluster, ttl.Milliseconds()).Scan(&job.ID, &job.Fence, &job.InstanceID, &job.RemoteUID, &job.Namespace, &job.ResourceName, &job.Spec, &job.Kind, &job.PlacementID, &job.Revision)
	if err != nil {
		return Job{}, notFound(err)
	}
	return job, tx.Commit(ctx)
}

const maxAttempts = 120

func workerTx(ctx context.Context, s Store) (pgx.Tx, error) {
	tx, err := s.DB.Begin(ctx)
	if err != nil {
		return nil, err
	}
	if _, err = tx.Exec(ctx, `SET LOCAL dbaas.contract='2'`); err != nil {
		tx.Rollback(ctx)
		return nil, err
	}
	return tx, nil
}

// Record refuses observations from expired leases. A retry/blocked operation
// never frees the reservation automatically: the external resource may exist.
func (s Store) Record(ctx context.Context, j Job, o Observation) error {
	if o.NoWrite && (!o.Blocked || o.UID != "" || j.RemoteUID != "" || j.Fence != 1 || j.Kind != "CREATE") || o.Ready && (o.UID == "" || o.Blocked || o.Generation <= 0 || o.Generation != o.ObservedGeneration) {
		return ErrInvalid
	}
	state := "provisioning"
	if o.Blocked || (!o.Ready && j.Fence >= maxAttempts) {
		state = "blocked"
	} else if o.Ready {
		state = "succeeded"
	}
	tx, err := workerTx(ctx, s)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	tag, err := tx.Exec(ctx, `UPDATE dbaas.operations SET state=$3,remote_uid=coalesce(nullif($4,''),remote_uid),
    observed_at=CASE WHEN $4<>'' AND $3<>'blocked' THEN now() ELSE observed_at END,
    generation=nullif($5,0),observed_generation=nullif($6,0),no_write=$7,
    run_after=now()+least(60,5*fence)*interval '1 second',lease_until=NULL WHERE id=$1 AND fence=$2 AND lease_until>clock_timestamp()
    AND (remote_uid IS NULL OR $4='' OR remote_uid=$4)`, j.ID, j.Fence, state, o.UID, o.Generation, o.ObservedGeneration, o.NoWrite)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return ErrLeaseLost
	}
	if state == "succeeded" || state == "blocked" {
		if _, err = tx.Exec(ctx, `INSERT INTO dbaas.audit (id,operation_id,action,principal) VALUES(gen_random_uuid(),$1,$2,session_user)`, j.ID, j.Kind+"_"+state); err != nil {
			return err
		}
	}
	return tx.Commit(ctx)
}

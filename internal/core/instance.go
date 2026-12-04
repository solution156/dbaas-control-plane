package core

import (
	"context"
	"crypto/sha256"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

// Instance is a product view. An operation can have finished long before this read.
type Instance struct {
	ID          string     `json:"id"`
	Name        string     `json:"name"`
	Offering    string     `json:"offering"`
	Revision    string     `json:"revision"`
	Reservation string     `json:"reservation"`
	Placement   string     `json:"placement"`
	Runtime     string     `json:"runtime"`
	ObservedAt  *time.Time `json:"observedAt,omitempty"`
	SQL         string     `json:"sql"`
}

func (s Store) GetInstance(ctx context.Context, a Actor, project, id string) (v Instance, err error) {
	if !UUID.MatchString(project) || !UUID.MatchString(id) {
		return v, ErrInvalid
	}
	tx, err := s.actorTx(ctx, a)
	if err != nil {
		return v, err
	}
	defer tx.Rollback(ctx)
	err = tx.QueryRow(ctx, `SELECT i.id,i.name,i.offering_code,i.revision,r.phase,coalesce(p.phase,'unassigned'),CASE WHEN o.state='blocked' OR o.observed_at IS NULL THEN 'unknown' WHEN o.observed_at < statement_timestamp()-interval '5 minutes' THEN 'stale' WHEN o.state='succeeded' AND o.generation>0 AND o.generation=o.observed_generation THEN 'operator_ready' WHEN o.generation IS NOT NULL THEN 'converging' ELSE 'unknown' END,o.observed_at FROM dbaas.instances i JOIN dbaas.reservations r ON r.instance_id=i.id LEFT JOIN dbaas.placements p ON p.instance_id=i.id AND p.phase<>'retired' LEFT JOIN LATERAL(SELECT state,observed_at,generation,observed_generation FROM dbaas.operations WHERE placement_id=p.id ORDER BY created_at DESC,id DESC LIMIT 1)o ON true WHERE i.project_id=$1 AND i.id=$2`, project, id).Scan(&v.ID, &v.Name, &v.Offering, &v.Revision, &v.Reservation, &v.Placement, &v.Runtime, &v.ObservedAt)
	if err != nil {
		return Instance{}, notFound(err)
	}
	v.SQL = "not_tested"
	return v, tx.Commit(ctx)
}

// Reconcile only observes a known UID. It never reserves capacity or asks a worker to create.
func (s Store) Reconcile(ctx context.Context, a Actor, project, id, key string) (op Operation, err error) {
	if !UUID.MatchString(project) || !UUID.MatchString(id) || !keyPattern.MatchString(key) {
		return op, ErrInvalid
	}
	tx, err := s.actorTx(ctx, a)
	if err != nil {
		return op, err
	}
	defer tx.Rollback(ctx)
	// Serialize replay and parallel reconciles per project; same namespace as the create lock.
	var projectID string
	err = tx.QueryRow(ctx, `SELECT id FROM dbaas.projects p WHERE id=$1 AND EXISTS(SELECT FROM dbaas.project_principals WHERE project_id=p.id AND can_provision) FOR UPDATE`, project).Scan(&projectID)
	if err != nil {
		return op, notFound(err)
	}
	op, err = opResult(tx.QueryRow(ctx, `SELECT `+columns+` FROM dbaas.operations WHERE project_id=$1 AND issuer=$2 AND subject=$3 AND op_type='RECONCILE' AND idem_key=$4`, project, a.Issuer, a.Subject, key))
	if err == nil {
		if op.InstanceID != id {
			return Operation{}, ErrConflict
		}
		return op, tx.Commit(ctx)
	}
	if !errors.Is(err, ErrNotFound) {
		return Operation{}, err
	}
	var tenant string
	var cluster, uid *string
	var active bool
	err = tx.QueryRow(ctx, `SELECT i.tenant_id,p.cluster_id,p.remote_uid,EXISTS(SELECT FROM dbaas.operations o WHERE o.instance_id=i.id AND state IN ('pending','provisioning')) FROM dbaas.instances i LEFT JOIN dbaas.placements p ON p.instance_id=i.id AND p.phase<>'retired' WHERE i.id=$1 AND i.project_id=$2`, id, project).Scan(&tenant, &cluster, &uid, &active)
	if errors.Is(err, pgx.ErrNoRows) {
		return Operation{}, ErrNotFound
	}
	if err != nil {
		return Operation{}, err
	}
	if active || cluster == nil || uid == nil || *uid == "" {
		return Operation{}, ErrConflict
	}
	hash := sha256.Sum256([]byte(id))
	op, err = opResult(tx.QueryRow(ctx, `INSERT INTO dbaas.operations(id,instance_id,project_id,tenant_id,cluster_id,issuer,subject,idem_key,fingerprint,op_type) VALUES(gen_random_uuid(),$1,$2,$3,$4,$5,$6,$7,$8,'RECONCILE') RETURNING `+columns, id, project, tenant, *cluster, a.Issuer, a.Subject, key, hash[:]))
	if err != nil {
		var pe *pgconn.PgError
		if errors.As(err, &pe) && pe.Code == "23505" {
			return Operation{}, ErrConflict
		}
		return Operation{}, err
	}
	_, err = tx.Exec(ctx, `INSERT INTO dbaas.audit(id,operation_id,action,principal) VALUES(gen_random_uuid(),$1,'reconcile_requested',$2)`, op.ID, a.Subject)
	if err != nil {
		return Operation{}, err
	}
	return op, tx.Commit(ctx)
}

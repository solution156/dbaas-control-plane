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

const instanceReadSQL = `SELECT i.id, i.name, i.offering_code, coalesce(i.catalog_digest, i.revision),
	r.phase, coalesce(p.phase, 'unassigned'), coalesce(o.runtime, 'unknown'), o.observed_at
	FROM dbaas.instances i
	JOIN dbaas.reservations r ON r.instance_id = i.id
	LEFT JOIN dbaas.placements p ON p.instance_id = i.id AND p.phase <> 'retired'
	LEFT JOIN LATERAL dbaas.placement_observation(p.id, p.remote_uid) o ON true`

func scanInstance(row pgx.Row) (v Instance, err error) {
	err = row.Scan(&v.ID, &v.Name, &v.Offering, &v.Revision, &v.Reservation,
		&v.Placement, &v.Runtime, &v.ObservedAt)
	v.SQL = "not_tested"
	return v, err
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
	v, err = scanInstance(tx.QueryRow(ctx, instanceReadSQL+` WHERE i.project_id=$1 AND i.id=$2`, project, id))
	if err != nil {
		return Instance{}, notFound(err)
	}
	return v, tx.Commit(ctx)
}

// Reconcile never reserves capacity or asks a worker to create. An unknown UID
// is eligible only for a blocked uncertain CREATE with its reservation held.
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
	err = tx.QueryRow(ctx, `SELECT id::text FROM dbaas.lock_provision_project($1) AS locked(id) WHERE id IS NOT NULL`, project).Scan(&projectID)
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
	var active, uncertain bool
	err = tx.QueryRow(ctx, `SELECT i.tenant_id,p.cluster_id,p.remote_uid,
		EXISTS(SELECT FROM dbaas.operations o WHERE o.instance_id=i.id AND state IN ('pending','provisioning')),
		EXISTS(SELECT FROM dbaas.operations o JOIN dbaas.reservations r ON r.instance_id=o.instance_id
		       WHERE o.instance_id=i.id AND o.placement_id=p.id AND o.op_type='CREATE' AND o.state='blocked'
		         AND o.remote_uid IS NULL AND NOT o.no_write AND r.phase='held' AND p.phase='assigned')
		FROM dbaas.instances i LEFT JOIN dbaas.placements p ON p.instance_id=i.id AND p.phase<>'retired'
		WHERE i.id=$1 AND i.project_id=$2`, id, project).Scan(&tenant, &cluster, &uid, &active, &uncertain)
	if errors.Is(err, pgx.ErrNoRows) {
		return Operation{}, ErrNotFound
	}
	if err != nil {
		return Operation{}, err
	}
	if active || cluster == nil || ((uid == nil || *uid == "") && !uncertain) {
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

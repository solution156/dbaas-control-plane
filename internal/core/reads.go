package core

import (
	"context"

	"github.com/jackc/pgx/v5"
)

type Project struct {
	ID           string `json:"id"`
	CanProvision bool   `json:"canProvision"`
}

type ReviewProject struct {
	ID string `json:"id"`
}

type PageQuery struct {
	Limit         int
	After, Status string
}

func ValidPackageCode(code string) bool { return offeringPattern.MatchString(code) }

const projectsRead = `SELECT * FROM dbaas.read_projects($1, nullif($2::text, '')::uuid, $3)`

func (s Store) ListProjects(ctx context.Context, a Actor, page PageQuery) ([]Project, error) {
	return readRows(ctx, s, a, scanReadJSON[Project], projectsRead, false, page.After, page.Limit)
}

func (s Store) ListReviewProjects(ctx context.Context, a Actor, page PageQuery) ([]ReviewProject, error) {
	return readRows(ctx, s, a, scanReadJSON[ReviewProject], projectsRead, true, page.After, page.Limit)
}

const packagesRead = `SELECT * FROM dbaas.read_packages(nullif($1::text, '')::uuid, nullif($2, ''), $3, nullif($4, ''), $5)`

func (s Store) ListPackageVersions(ctx context.Context, a Actor, project string, page PageQuery) ([]PackageVersion, error) {
	if project != "" && !UUID.MatchString(project) {
		return nil, ErrInvalid
	}
	return readRows(ctx, s, a, scanReadJSON[PackageVersion], packagesRead, project, "", page.Status, page.After, page.Limit)
}

func (s Store) GetPackageVersion(ctx context.Context, a Actor, code string) (PackageVersion, error) {
	if !ValidPackageCode(code) {
		return PackageVersion{}, ErrInvalid
	}
	return exactRead(readRows(ctx, s, a, scanReadJSON[PackageVersion], packagesRead, "", code, "all", "", 1))
}

const registrationsRead = `SELECT * FROM dbaas.read_registrations($1, $2, nullif($3::text, '')::uuid, nullif($4, ''), $5, nullif($6, ''), $7)`

func (s Store) ListRegistrations(ctx context.Context, a Actor, project string, reviewer bool, page PageQuery) ([]Registration, error) {
	if !UUID.MatchString(project) {
		return nil, ErrInvalid
	}
	return readRows(ctx, s, a, scanReadJSON[Registration], registrationsRead, project, reviewer, "", "", page.Status, page.After, page.Limit)
}

func (s Store) GetPortalRegistration(ctx context.Context, a Actor, project, code string) (Registration, error) {
	if !UUID.MatchString(project) || !ValidPackageCode(code) {
		return Registration{}, ErrInvalid
	}
	return exactRead(readRows(ctx, s, a, scanReadJSON[Registration], registrationsRead, project, false, "", code, "all", "", 1))
}

func (s Store) GetReviewRegistration(ctx context.Context, a Actor, project, id string) (Registration, error) {
	if !UUID.MatchString(project) || !UUID.MatchString(id) {
		return Registration{}, ErrInvalid
	}
	return exactRead(readRows(ctx, s, a, scanReadJSON[Registration], registrationsRead, project, true, id, "", "all", "", 1))
}

func (s Store) ListInstances(ctx context.Context, a Actor, project string, page PageQuery) ([]Instance, error) {
	if !UUID.MatchString(project) {
		return nil, ErrInvalid
	}
	return readRows(ctx, s, a, func(row pgx.CollectableRow) (Instance, error) { return scanInstance(row) },
		instanceReadSQL+`
		WHERE i.project_id=$1 AND (nullif($2::text, '') IS NULL OR i.id > nullif($2::text, '')::uuid)
		ORDER BY i.id LIMIT dbaas.portal_instance_page_size($1, $3)`, project, page.After, page.Limit)
}

func scanReadJSON[T any](row pgx.CollectableRow) (value T, err error) {
	err = row.Scan(&value)
	return value, err
}

func exactRead[T any](items []T, err error) (value T, resultErr error) {
	if err != nil {
		return value, err
	}
	if len(items) == 0 {
		return value, ErrNotFound
	}
	return items[0], nil
}

func readRows[T any](ctx context.Context, s Store, a Actor, scan pgx.RowToFunc[T], query string, args ...any) ([]T, error) {
	tx, err := s.beginActorTx(ctx, a, pgx.ReadOnly)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)
	rows, err := tx.Query(ctx, query, args...)
	if err != nil {
		return nil, salesError(err)
	}
	items, err := pgx.CollectRows(rows, scan)
	if err != nil {
		return nil, salesError(err)
	}
	return items, tx.Commit(ctx)
}

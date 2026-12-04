// Package workercontract exposes only the existing worker role operations.
package workercontract

import (
	"context"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/solution156/dbaas-control-plane/internal/core"
	"github.com/solution156/dbaas-control-plane/internal/platform"
	"net/http"
	"time"
)

type Job = core.Job
type Observation = core.Observation

var ErrNotFound = core.ErrNotFound
var ErrLeaseLost = core.ErrLeaseLost

func ValidID(s string) bool { return core.UUID.MatchString(s) }

type Session struct{ store core.Store }

func Bind(pool *pgxpool.Pool) Session { return Session{core.Store{DB: pool}} }
func Open(ctx context.Context) (Session, func(), error) {
	db, err := platform.OpenDB(ctx)
	if err != nil {
		return Session{}, nil, err
	}
	return Bind(db), db.Close, nil
}
func (s Session) Claim(ctx context.Context, cluster string, ttl time.Duration) (Job, error) {
	return s.store.Claim(ctx, cluster, ttl)
}
func (s Session) Record(ctx context.Context, j Job, o Observation) error {
	return s.store.Record(ctx, j, o)
}
func TLSClient(path string) (*http.Client, error) { return platform.TLSClient(path) }
func ReadValue(path string) (string, error)       { return platform.ReadValue(path) }

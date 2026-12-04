//go:build recovery

package integration_test

import (
	"encoding/json"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/solution156/dbaas-control-plane/internal/core"
	"github.com/solution156/dbaas-control-plane/internal/runtime/kubeblocks"
	"net/http"
	"net/http/httptest"
	"os"
	"sync/atomic"
	"testing"
	"time"
)

func TestReadoption(t *testing.T) {
	ctx := t.Context()
	pool := func(role string) *pgxpool.Pool {
		s := os.Getenv("WP4_SOCKET")
		if s == "" {
			t.Fatal("isolated socket required")
		}
		db, err := pgxpool.New(ctx, "postgres:///restored_meta?host="+s+"&user="+role)
		if err != nil {
			t.Fatal("pool")
		}
		t.Cleanup(db.Close)
		return db
	}
	api := core.Store{DB: pool("dbaas_api")}
	worker := core.Store{DB: pool("dbaas_worker")}
	const p = "10000000-0000-4000-8000-000000000001"
	const id = "40000000-0000-4000-8000-000000000001"
	op, err := api.Reconcile(ctx, core.Actor{Issuer: "https://idp.example.invalid", Subject: "alice"}, p, id, "wp4-observe")
	if err != nil {
		t.Fatal(err)
	}
	job, err := worker.Claim(ctx, "20000000-0000-4000-8000-000000000001", time.Minute)
	if err != nil || job.ID != op.ID || job.Kind != "RECONCILE" || job.RemoteUID != "fixture-uid-alice" {
		t.Fatal("claim identity", err)
	}
	var reads, writes atomic.Int32
	obj, err := os.ReadFile(os.Getenv("WP4_SURVIVING_RESOURCE"))
	if err != nil || !json.Valid(obj) {
		t.Fatal("missing independent observed fixture")
	}
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" {
			writes.Add(1)
			http.Error(w, "no writes", 405)
			return
		}
		if r.URL.Path != "/apis/apps.kubeblocks.io/v1/namespaces/fixture-db-a/clusters/db-"+id {
			http.NotFound(w, r)
			return
		}
		reads.Add(1)
		w.Header().Set("Content-Type", "application/json")
		w.Write(obj)
	}))
	defer srv.Close()
	adapter := kubeblocks.Client{BaseURL: srv.URL, HTTP: srv.Client(), Token: func() (string, error) { return "fixture", nil }}
	obs, err := adapter.Ensure(ctx, job)
	if err != nil || !obs.Ready || obs.UID != job.RemoteUID || reads.Load() != 1 || writes.Load() != 0 {
		t.Fatal("did not adopt", obs, err)
	}
	if err = worker.Record(ctx, job, obs); err != nil {
		t.Fatal(err)
	}
	t.Log("one GET, zero writes; same instance/UID")
}

package integration_test

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/solution156/dbaas-control-plane/internal/core"
	"github.com/solution156/dbaas-control-plane/internal/httpapi"
	"github.com/solution156/dbaas-control-plane/internal/runtime/kubeblocks"
)

type fixtureAuth struct{}

func (fixtureAuth) Authenticate(ctx context.Context, token string) (core.Actor, error) {
	if token != "member" && token != "outsider" && token != "admin" && token != "admin-via-portal" {
		return core.Actor{}, errors.New("invalid")
	}
	client := "portal"
	if token == "admin" {
		client = "admin-ui"
	}
	if token == "admin-via-portal" {
		token = "admin"
	}
	return core.Actor{Issuer: "https://fixture.invalid", Subject: token, ClientID: client}, nil
}

// Real HTTP handler, database transactions, role-scoped worker and TLS adapter. Only IdP and the Kubernetes server are doubles.
func TestLostCreateResponseAndReconcile(t *testing.T) {
	variant := os.Getenv("DBAAS_TEST_VARIANT")
	if variant == "" {
		t.Skip("requires disposable matrix")
	}
	if variant != "wp2_fresh" && variant != "wp2_upgrade" {
		t.Fatal("unknown variant")
	}
	ctx := t.Context()
	open := func(key, want string) *pgxpool.Pool {
		pool, err := pgxpool.New(ctx, os.Getenv(key))
		if err != nil {
			t.Fatal("open test connection")
		}
		t.Cleanup(pool.Close)
		var db, role string
		if err = pool.QueryRow(ctx, "SELECT current_database(),current_user").Scan(&db, &role); err != nil || db != variant || role != want {
			t.Fatal("test scope/role mismatch")
		}
		return pool
	}
	api := core.Store{DB: open("DBAAS_TEST_API_DSN", "dbaas_api")}
	worker := core.Store{DB: open("DBAAS_TEST_WORKER_DSN", "dbaas_worker")}
	h := httpapi.New(api, fixtureAuth{}, api.DB.Ping)
	path := "/v1/projects/10000000-0000-4000-8000-000000000003/instances"
	call := func(method, uri, body, key, actor string, want int, out any) {
		req := httptest.NewRequest(method, uri, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+actor)
		req.Header.Set("Content-Type", "application/json")
		if key != "" {
			req.Header.Set("Idempotency-Key", key)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != want {
			t.Fatalf("%s %s: %d want %d", method, uri, w.Code, want)
		}
		if out != nil {
			if err := json.Unmarshal(w.Body.Bytes(), out); err != nil {
				t.Fatal(err)
			}
		}
	}
	project := strings.TrimSuffix(path, "/instances")
	grant := project + "/offerings/http-pg@1"
	var visible []map[string]string
	call("GET", project+"/offerings", "", "", "member", 200, &visible)
	for _, o := range visible {
		if o["code"] == "http-pg@1" {
			t.Fatal("unpublished entitlement visible")
		}
	}
	call("PUT", grant, "", "", "member", 404, nil)
	call("PUT", grant, "", "", "admin-via-portal", 404, nil)
	call("PUT", strings.Replace(grant, "000000000003/offerings", "000000000002/offerings", 1), "", "", "admin", 404, nil)
	call("PUT", grant, "", "", "admin", 204, nil)
	call("PUT", grant, "", "", "admin", 204, nil)
	call("GET", project+"/offerings", "", "", "outsider", 404, nil)
	call("GET", project+"/offerings", "", "", "member", 200, &visible)
	if len(visible) != 2 {
		t.Fatalf("offerings=%d", len(visible))
	}
	var op, replay core.Operation
	const body = `{"name":"fixture-http","offering":"http-pg@1"}`
	call("POST", path, body, "key", "member", 202, &op)
	call("POST", path, body, "key", "member", 202, &replay)
	if op.ID != replay.ID {
		t.Fatal("replay changed op")
	}
	item := path + "/" + op.InstanceID
	call("GET", item, "", "", "outsider", 404, nil)
	call("POST", item+"/reconcile", "", "key", "outsider", 404, nil)
	var mu sync.Mutex
	var saved map[string]any
	posts := 0
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch r.Method {
		case "POST":
			posts++
			if saved != nil {
				w.WriteHeader(409)
				return
			}
			if err := json.NewDecoder(r.Body).Decode(&saved); err != nil {
				t.Error(err)
				w.WriteHeader(400)
				return
			}
			m := saved["metadata"].(map[string]any)
			m["uid"] = "fixture-known"
			m["generation"] = 1
			saved["status"] = map[string]any{"phase": "Running", "observedGeneration": 1}
			w.WriteHeader(503) // persisted, response ambiguous
		case "GET":
			if saved == nil {
				w.WriteHeader(404)
				return
			}
			_ = json.NewEncoder(w).Encode(saved)
		default:
			t.Errorf("unexpected verb %s", r.Method)
			w.WriteHeader(405)
		}
	}))
	defer srv.Close()
	adapter := kubeblocks.Client{BaseURL: srv.URL, HTTP: srv.Client(), Token: func() (string, error) { return "fixture", nil }}
	claim := func(ttl time.Duration) core.Job {
		j, err := worker.Claim(ctx, "20000000-0000-4000-8000-000000000003", ttl)
		if err != nil {
			t.Fatal(err)
		}
		return j
	}
	j := claim(time.Second)
	if _, err := adapter.Ensure(ctx, j); err == nil {
		t.Fatal("lost response treated as success")
	}
	time.Sleep(1100 * time.Millisecond)
	retry := claim(5 * time.Second)
	if j.ID != retry.ID || j.Fence >= retry.Fence {
		t.Fatal("wrong reclaimed job")
	}
	obs, err := adapter.Ensure(ctx, retry)
	if err != nil || !obs.Ready {
		t.Fatal("recovery failed", err)
	}
	if err = worker.Record(ctx, j, obs); !errors.Is(err, core.ErrLeaseLost) {
		t.Fatal("stale worker wrote", err)
	}
	if err = worker.Record(ctx, retry, obs); err != nil {
		t.Fatal(err)
	}
	var v core.Instance
	call("GET", item, "", "", "member", 200, &v)
	if v.Runtime != "operator_ready" || v.SQL != "not_tested" || v.Reservation != "used" {
		t.Fatal(v)
	}
	call("GET", item+"/connection", "", "", "outsider", 404, nil)
	call("GET", item+"/connection", "", "", "member", 409, nil) // no endpoint attested by its owner
	call("POST", item+"/reconcile", "", "key", "member", 202, &replay)
	if replay.ID == op.ID || replay.InstanceID != op.InstanceID {
		t.Fatal("bad reconcile identity")
	}
	j = claim(5 * time.Second)
	mu.Lock()
	saved = nil
	mu.Unlock()
	obs, err = adapter.Ensure(ctx, j)
	if err != nil || !obs.Blocked {
		t.Fatal("missing UID target should block")
	}
	if err = worker.Record(ctx, j, obs); err != nil {
		t.Fatal(err)
	}
	call("GET", item, "", "", "member", 200, &v)
	if v.Runtime != "unknown" || v.Reservation != "used" {
		t.Fatal(v)
	}
	mu.Lock()
	defer mu.Unlock()
	if posts != 1 {
		t.Fatalf("expected exactly one create; got %d", posts)
	}
}

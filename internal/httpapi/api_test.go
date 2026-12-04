package httpapi

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/solution156/dbaas-control-plane/internal/core"
)

const route = "/v1/projects/10000000-0000-4000-8000-000000000001/instances"
const opID = "20000000-0000-4000-8000-000000000001"

type fakeAuth struct{}

func (fakeAuth) Authenticate(_ context.Context, token string) (core.Actor, error) {
	if token != "fixture" {
		return core.Actor{}, errors.New("authorization failed")
	}
	return core.Actor{Issuer: "https://auth.example.invalid", Subject: "alice"}, nil
}

type fakeStore struct {
	core.Store // Only original route methods overridden in this unit fixture; catalog is exercised with PostgreSQL.
	n          int
	err        error
}

func (s *fakeStore) Create(_ context.Context, a core.Actor, project, key string, r core.CreateRequest) (core.Operation, error) {
	s.n++
	if a.Subject != "alice" || key != "same" || r.Offering != "redis@1" {
		return core.Operation{}, core.ErrInvalid
	}
	return core.Operation{ID: opID}, s.err
}
func (s *fakeStore) GetOperation(context.Context, core.Actor, string, string) (core.Operation, error) {
	return core.Operation{}, core.ErrNotFound
}
func (s *fakeStore) GetInstance(context.Context, core.Actor, string, string) (core.Instance, error) {
	return core.Instance{}, core.ErrNotFound
}
func (s *fakeStore) Reconcile(context.Context, core.Actor, string, string, string) (core.Operation, error) {
	return core.Operation{}, core.ErrNotFound
}
func TestHTTPContract(t *testing.T) {
	const body = `{"name":"cache","offering":"redis@1"}`
	for _, tc := range []struct {
		name, token, body string
		err               error
		status, calls     int
	}{
		{"anonymous", "", body, nil, 401, 0}, {"unknown field", "fixture", `{"offering":"redis@1","cluster":"other"}`, nil, 400, 0},
		{"duplicate offering", "fixture", `{"name":"cache","offering":"redis@1","offering":"redis@1"}`, nil, 400, 0},
		{"trailing payload", "fixture", body + `{}`, nil, 400, 0}, {"accepted", "fixture", body, nil, 202, 1},
		{"collision", "fixture", body, core.ErrConflict, 409, 1}, {"unknown project", "fixture", body, core.ErrNotFound, 404, 1},
		{"internal details hidden", "fixture", body, errors.New("secret-dsn"), 503, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := &fakeStore{err: tc.err}
			h := New(s, fakeAuth{}, func(context.Context) error { return nil })
			w := httptest.NewRecorder()
			r := httptest.NewRequest(http.MethodPost, route, strings.NewReader(tc.body))
			r.Header.Set("Authorization", "Bearer "+tc.token)
			r.Header.Set("Content-Type", "application/json")
			r.Header.Set("Idempotency-Key", "same")
			h.ServeHTTP(w, r)
			if w.Code != tc.status || s.n != tc.calls || strings.Contains(w.Body.String(), "secret-dsn") {
				t.Fatalf("status %d calls %d body %s", w.Code, s.n, w.Body)
			}
			if w.Code == 202 && !strings.HasSuffix(w.Header().Get("Location"), "/operations/"+opID) {
				t.Fatal("missing operation location")
			}
		})
	}
}

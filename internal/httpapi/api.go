package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"strings"
	"time"

	"github.com/solution156/dbaas-control-plane/internal/core"
)

type Repository interface {
	PublishPackage(context.Context, core.Actor, string, core.PublishPackageRequest) (core.PackageVersion, bool, error)
	RetirePackage(context.Context, core.Actor, string) (core.PackageVersion, error)
	RegisterPackage(context.Context, core.Actor, string, string) (core.Registration, bool, error)
	DecideRegistration(context.Context, core.Actor, string, string, string) (core.Registration, error)
	Offerings(context.Context, core.Actor, string) ([]core.Offering, error)
	Enable(context.Context, core.Actor, string, string) error
	Connection(context.Context, core.Actor, string, string) (core.Connection, error)
	GetInstance(context.Context, core.Actor, string, string) (core.Instance, error)
	Reconcile(context.Context, core.Actor, string, string, string) (core.Operation, error)
	Create(context.Context, core.Actor, string, string, core.CreateRequest) (core.Operation, error)
	GetOperation(context.Context, core.Actor, string, string) (core.Operation, error)
}
type Authenticator interface {
	Authenticate(context.Context, string) (core.Actor, error)
}

func New(db Repository, auth Authenticator, ping func(context.Context) error) http.Handler {
	return newHandler(db, auth, ping, core.Store{}, nil)
}

// NewWithCursorKey enables the scoped read endpoints when encodedKey is a
// valid unpadded base64url encoding of a shared 32-byte secret.
func NewWithCursorKey(db core.Store, auth Authenticator, ping func(context.Context) error, encodedKey string) http.Handler {
	return newHandler(db, auth, ping, db, newCursorKey(encodedKey))
}

func newHandler(db Repository, auth Authenticator, ping func(context.Context) error, readStore core.Store, key cursorKey) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /livez", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(204) })
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		if err := ping(ctx); err != nil {
			failure(w, 503, "not_ready")
			return
		}
		w.WriteHeader(204)
	})
	handle := func(fn actorHandler) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "no-store")
			header := r.Header.Values("Authorization")
			if len(header) != 1 {
				unauthorized(w)
				return
			}
			scheme, value, ok := strings.Cut(header[0], " ")
			if !ok || !strings.EqualFold(scheme, "Bearer") || len(value) == 0 || len(value) > 12000 || strings.ContainsAny(value, " \t,") {
				unauthorized(w)
				return
			}
			ctx, cancel := context.WithTimeout(r.Context(), 12*time.Second)
			defer cancel()
			actor, err := auth.Authenticate(ctx, value)
			if err != nil {
				if errors.Is(err, errAuthUnavailable) {
					failure(w, http.StatusServiceUnavailable, "unavailable")
				} else {
					unauthorized(w)
				}
				return
			}
			fn(w, r.WithContext(ctx), actor)
		}
	}
	mux.HandleFunc("POST /v1/projects/{project}/instances", handle(func(w http.ResponseWriter, r *http.Request, a core.Actor) {
		media, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if err != nil || media != "application/json" {
			failure(w, 415, "unsupported_media_type")
			return
		}
		keys := r.Header.Values("Idempotency-Key")
		if len(keys) != 1 {
			failure(w, 400, "invalid_request")
			return
		}
		req, err := decodeCreate(http.MaxBytesReader(w, r.Body, 4096))
		if err != nil {
			failure(w, 400, "invalid_request")
			return
		}
		project := r.PathValue("project")
		op, err := db.Create(r.Context(), a, project, keys[0], req)
		if err != nil {
			storeError(w, err)
			return
		}
		w.Header().Set("Location", "/v1/projects/"+project+"/operations/"+op.ID)
		reply(w, 202, op)
	}))
	mux.HandleFunc("GET /v1/projects/{project}/operations/{id}", handle(func(w http.ResponseWriter, r *http.Request, a core.Actor) {
		op, err := db.GetOperation(r.Context(), a, r.PathValue("project"), r.PathValue("id"))
		if err != nil {
			storeError(w, err)
			return
		}
		reply(w, 200, op)
	}))
	mux.HandleFunc("GET /v1/projects/{project}/instances/{id}", handle(func(w http.ResponseWriter, r *http.Request, a core.Actor) {
		v, err := db.GetInstance(r.Context(), a, r.PathValue("project"), r.PathValue("id"))
		if err != nil {
			storeError(w, err)
			return
		}
		reply(w, 200, v)
	}))
	mux.HandleFunc("POST /v1/projects/{project}/instances/{id}/reconcile", handle(func(w http.ResponseWriter, r *http.Request, a core.Actor) {
		k := r.Header.Values("Idempotency-Key")
		body, err := io.ReadAll(io.LimitReader(r.Body, 1))
		if len(k) != 1 || len(body) != 0 || err != nil {
			failure(w, 400, "invalid_request")
			return
		}
		p := r.PathValue("project")
		op, err := db.Reconcile(r.Context(), a, p, r.PathValue("id"), k[0])
		if err != nil {
			storeError(w, err)
			return
		}
		w.Header().Set("Location", "/v1/projects/"+p+"/operations/"+op.ID)
		reply(w, 202, op)
	}))
	mux.HandleFunc("GET /v1/projects/{project}/offerings", handle(func(w http.ResponseWriter, r *http.Request, a core.Actor) {
		v, err := db.Offerings(r.Context(), a, r.PathValue("project"))
		if err != nil {
			storeError(w, err)
			return
		}
		reply(w, 200, v)
	}))
	mux.HandleFunc("PUT /v1/projects/{project}/offerings/{code}", handle(func(w http.ResponseWriter, r *http.Request, a core.Actor) {
		body, err := io.ReadAll(io.LimitReader(r.Body, 1))
		if err != nil || len(body) != 0 {
			failure(w, 400, "invalid_request")
			return
		}
		if err := db.Enable(r.Context(), a, r.PathValue("project"), r.PathValue("code")); err != nil {
			storeError(w, err)
			return
		}
		w.WriteHeader(204)
	}))
	mux.HandleFunc("GET /v1/projects/{project}/instances/{id}/connection", handle(func(w http.ResponseWriter, r *http.Request, a core.Actor) {
		v, err := db.Connection(r.Context(), a, r.PathValue("project"), r.PathValue("id"))
		if err != nil {
			storeError(w, err)
			return
		}
		reply(w, 200, v)
	}))
	mux.HandleFunc("PUT /v1/admin/package-versions/{code}", handle(publishPackage(db)))
	mux.HandleFunc("PUT /v1/admin/package-versions/{code}/retirement", handle(retirePackage(db)))
	mux.HandleFunc("PUT /v1/projects/{project}/package-versions/{code}/registration", handle(registerPackage(db)))
	mux.HandleFunc("PUT /v1/admin/projects/{project}/registrations/{id}/decision", handle(decideRegistration(db)))
	mountReads(func(pattern string, fn actorHandler) {
		mux.HandleFunc(pattern, handle(func(w http.ResponseWriter, r *http.Request, a core.Actor) {
			if len(key) == 0 {
				failure(w, 503, "unavailable")
				return
			}
			fn(w, r, a)
		}))
	}, readStore, key)
	return mux
}

func decodeCreate(body io.Reader) (r core.CreateRequest, err error) {
	dec := json.NewDecoder(body)
	if tok, e := dec.Token(); e != nil || tok != json.Delim('{') {
		return r, core.ErrInvalid
	}
	seen := map[string]bool{}
	for dec.More() {
		token, e := dec.Token()
		key, ok := token.(string)
		if e != nil || !ok || seen[key] {
			return r, core.ErrInvalid
		}
		seen[key] = true
		var value string
		if e = dec.Decode(&value); e != nil || value == "" {
			return r, core.ErrInvalid
		}
		switch key {
		case "name":
			r.Name = value
		case "offering":
			r.Offering = value
		default:
			return r, core.ErrInvalid
		}
	}
	if tok, e := dec.Token(); e != nil || tok != json.Delim('}') || len(seen) != 2 {
		return r, core.ErrInvalid
	}
	if _, e := dec.Token(); !errors.Is(e, io.EOF) {
		return r, core.ErrInvalid
	}
	return r, nil
}

func unauthorized(w http.ResponseWriter) {
	w.Header().Set("WWW-Authenticate", `Bearer realm="dbaas"`)
	failure(w, 401, "unauthorized")
}
func storeError(w http.ResponseWriter, e error) {
	switch {
	case errors.Is(e, core.ErrInvalid):
		failure(w, 400, "invalid_request")
	case errors.Is(e, core.ErrNotFound):
		failure(w, 404, "not_found")
	case errors.Is(e, core.ErrConflict):
		failure(w, 409, "conflict")
	case errors.Is(e, core.ErrQuota):
		failure(w, 409, "quota_exceeded")
	case errors.Is(e, core.ErrOffering):
		failure(w, 422, "offering_unavailable")
	default:
		failure(w, 503, "unavailable")
	}
}
func failure(w http.ResponseWriter, status int, code string) {
	reply(w, status, map[string]string{"code": code})
}
func reply(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

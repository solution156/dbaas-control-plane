package httpapi

import (
	"crypto/rand"
	"crypto/rsa"
	"encoding/json"
	"github.com/go-jose/go-jose/v4"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestAuthentikExactAccess(t *testing.T) {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	var base, raw string
	var info map[string]any
	var count atomic.Int32
	var fault string
	mux := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/portal/.well-known/openid-configuration", "/admin/.well-known/openid-configuration":
			iss := base + "/portal/"
			if r.URL.Path[1] == 'a' {
				iss = base + "/admin/"
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"issuer": iss, "jwks_uri": base + "/keys", "introspection_endpoint": base + "/introspect"})
		case "/keys":
			_ = json.NewEncoder(w).Encode(jose.JSONWebKeySet{Keys: []jose.JSONWebKey{{Key: &key.PublicKey, KeyID: "k", Algorithm: "RS256", Use: "sig"}}})
		case "/introspect":
			count.Add(1)
			u, p, ok := r.BasicAuth()
			if !ok || u != "reader" || p != "fixture-only" || r.Method != "POST" || r.PostFormValue("token") != raw {
				t.Error("wrong introspection binding")
				w.WriteHeader(400)
				return
			}
			if fault == "outage" {
				w.WriteHeader(503)
				return
			}
			if fault == "redirect" {
				http.Redirect(w, r, base+"/forbidden", 307)
				return
			}
			_ = json.NewEncoder(w).Encode(info)
		default:
			t.Error("unexpected outbound endpoint")
			w.WriteHeader(404)
		}
	})
	srv := httptest.NewTLSServer(mux)
	defer srv.Close()
	base = srv.URL
	cfg := AKConfig{Clients: map[string]string{base + "/portal/": "portal", base + "/admin/": "admin"}, Endpoint: base + "/introspect", ResourceClient: "reader", Scope: "dbaas"}
	a, err := NewAuthentik(t.Context(), srv.Client(), cfg, "db-api", "fixture-only")
	if err != nil {
		t.Fatal(err)
	}
	signer, _ := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: key}, (&jose.SignerOptions{}).WithType("JWT").WithHeader("kid", "k"))
	for _, name := range []string{"portal", "admin", "inactive-id", "wrong-client", "wrong-aud", "wrong-iss", "scope", "expired", "jti", "sub", "redirect", "outage", "refresh"} {
		t.Run(name, func(t *testing.T) {
			client := "portal"
			if name == "admin" {
				client = name
			}
			now := time.Now().Unix()
			c := map[string]any{"iss": base + "/" + client + "/", "sub": "member", "aud": "db-api", "azp": client, "exp": now + 60, "iat": now, "jti": "j", "uid": "access", "scope": "openid dbaas"}
			info = map[string]any{"active": true, "client_id": client, "sub": "member", "iss": c["iss"], "aud": "db-api", "exp": c["exp"], "jti": "j", "scope": "openid dbaas"}
			fault = name
			switch name {
			case "inactive-id":
				info["active"] = false
			case "wrong-client":
				c["azp"] = "admin"
			case "wrong-aud":
				c["aud"] = "portal"
			case "wrong-iss":
				c["iss"] = base + "/foreign/"
			case "expired":
				c["exp"] = now - 5
			case "scope":
				info["scope"] = "openid"
			case "jti":
				info["jti"] = "other"
			case "sub":
				info["sub"] = "other"
			}
			data, _ := json.Marshal(c)
			signed, _ := signer.Sign(data)
			raw, _ = signed.CompactSerialize()
			if name == "refresh" {
				raw = "opaque"
			}
			before := count.Load()
			ac, err := a.Authenticate(t.Context(), raw)
			pass := name == "admin" || name == "portal"
			if (err == nil) != pass || pass && (ac.Subject != "member" || ac.ClientID != client || count.Load() != before+1) {
				t.Fatal("unexpected auth decision", err)
			}
		})
	}
}

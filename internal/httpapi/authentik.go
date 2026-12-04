package httpapi

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/solution156/dbaas-control-plane/internal/core"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"
)

// The map is site configuration, never discovery from the token's issuer. Each UI has its own issuer.
type AKConfig struct {
	Clients        map[string]string `json:"clients"`
	Endpoint       string            `json:"endpoint"`
	ResourceClient string            `json:"resourceClient"`
	Scope          string            `json:"scope"`
}
type akIssuer struct {
	client   string
	verifier *oidc.IDTokenVerifier
}
type authentik struct {
	issuers                              map[string]akIssuer
	endpoint, reader, secret, aud, scope string
	client                               *http.Client
}

func httpsOrigin(s string) string {
	u, e := url.Parse(s)
	if e != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.Fragment != "" || u.RawQuery != "" {
		return ""
	}
	return u.Host
}
func NewAuthentik(ctx context.Context, client *http.Client, c AKConfig, aud, secret string) (Authenticator, error) {
	bad := errors.New("invalid Authentik trust configuration")
	origin := httpsOrigin(c.Endpoint)
	if client == nil || origin == "" || len(c.Clients) != 2 || aud == "" || secret == "" || c.ResourceClient == "" || c.Scope == "" || strings.ContainsAny(c.Scope, " \r\n\t") {
		return nil, bad
	}
	h := *client
	h.Timeout = 8 * time.Second
	h.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	a := &authentik{map[string]akIssuer{}, c.Endpoint, c.ResourceClient, secret, aud, c.Scope, &h}
	seen := map[string]bool{}
	for issuer, id := range c.Clients {
		if httpsOrigin(issuer) != origin || id == "" || id == aud || id == c.ResourceClient || seen[id] {
			return nil, bad
		}
		seen[id] = true
		provider, e := oidc.NewProvider(oidc.ClientContext(ctx, &h), issuer)
		if e != nil {
			return nil, errors.New("Authentik discovery failed")
		}
		var doc struct {
			Keys  string `json:"jwks_uri"`
			Intro string `json:"introspection_endpoint"`
		}
		if provider.Claims(&doc) != nil || httpsOrigin(doc.Keys) != origin || doc.Intro != c.Endpoint {
			return nil, bad
		}
		a.issuers[issuer] = akIssuer{id, provider.VerifierContext(oidc.ClientContext(context.Background(), &h), &oidc.Config{ClientID: aud, SupportedSigningAlgs: []string{oidc.RS256}})}
	}
	return a, nil
}
func (a *authentik) Authenticate(ctx context.Context, raw string) (core.Actor, error) {
	deny := core.Actor{}
	p := strings.Split(raw, ".")
	if len(raw) > 12000 || len(p) != 3 {
		return deny, errToken
	}
	decode := func(part string, v any) bool {
		b, e := base64.RawURLEncoding.DecodeString(part)
		return e == nil && json.Unmarshal(b, v) == nil
	}
	var hdr struct{ Typ, Alg string }
	var c struct{ Iss, Azp, Jti, Scope string }
	if !decode(p[0], &hdr) || hdr.Typ != "JWT" || hdr.Alg != "RS256" || !decode(p[1], &c) {
		return deny, errToken
	}
	i, ok := a.issuers[c.Iss]
	if !ok || c.Azp != i.client || c.Jti == "" || !slices.Contains(strings.Fields(c.Scope), a.scope) {
		return deny, errToken
	}
	t, e := i.verifier.Verify(ctx, raw)
	if e != nil || t.Subject == "" || len(t.Subject) > 255 || len(t.Audience) != 1 || t.Audience[0] != a.aud || t.IssuedAt.IsZero() || t.IssuedAt.After(time.Now().Add(time.Minute)) || !t.Expiry.After(t.IssuedAt) {
		return deny, errToken
	}
	req, e := http.NewRequestWithContext(ctx, "POST", a.endpoint, strings.NewReader(url.Values{"token": {raw}, "token_type_hint": {"access_token"}}.Encode()))
	if e != nil {
		return deny, errToken
	}
	req.SetBasicAuth(a.reader, a.secret)
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	resp, e := a.client.Do(req)
	if e != nil {
		return deny, errToken
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return deny, errToken
	}
	body, e := io.ReadAll(io.LimitReader(resp.Body, 65537))
	if e != nil || len(body) > 65536 {
		return deny, errToken
	}
	var result struct {
		Active               bool
		Client               string `json:"client_id"`
		Scope, Iss, Sub, Jti string
		Exp                  int64
		Aud                  json.RawMessage
	}
	if json.Unmarshal(body, &result) != nil || !result.Active || result.Client != i.client || result.Iss != t.Issuer || result.Sub != t.Subject || result.Exp != t.Expiry.Unix() || time.Now().Unix() >= result.Exp || result.Jti != c.Jti || !slices.Contains(strings.Fields(result.Scope), a.scope) {
		return deny, errToken
	}
	var single string
	var list []string
	if (json.Unmarshal(result.Aud, &single) != nil || single != a.aud) && (json.Unmarshal(result.Aud, &list) != nil || len(list) != 1 || list[0] != a.aud) {
		return deny, errToken
	}
	return core.Actor{Issuer: t.Issuer, Subject: t.Subject, ClientID: i.client}, nil
}

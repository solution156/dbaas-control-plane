package httpapi

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/solution156/dbaas-control-plane/internal/core"
)

var errAuthUnavailable = errors.New("authentication service unavailable")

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

type jwksOutcomeKey struct{}

// jwksTransport validates only the required envelope. Signature verification
// and JWK parsing remain the responsibility of the pinned OIDC library.
type jwksTransport struct{ base http.RoundTripper }

func (t jwksTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	resp, err := t.base.RoundTrip(req)
	if err != nil {
		return resp, err
	}
	if resp == nil {
		return nil, errAuthUnavailable
	}
	if resp.StatusCode != http.StatusOK {
		return resp, nil
	}
	if resp.Body == nil {
		return nil, errAuthUnavailable
	}
	const maxJWKS = 1 << 20
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxJWKS+1))
	_ = resp.Body.Close()
	var document struct {
		Keys json.RawMessage `json:"keys"`
	}
	var keys []json.RawMessage
	if err != nil || len(body) > maxJWKS || json.Unmarshal(body, &document) != nil ||
		json.Unmarshal(document.Keys, &keys) != nil || keys == nil {
		return nil, errAuthUnavailable
	}
	resp.Body = io.NopCloser(bytes.NewReader(body))
	resp.ContentLength = int64(len(body))
	return resp, nil
}

type authentikKeySet struct {
	remote *oidc.RemoteKeySet
}

func (k authentikKeySet) VerifySignature(ctx context.Context, raw string) ([]byte, error) {
	payload, err := k.remote.VerifySignature(ctx, raw)
	// In pinned go-oidc v3.21.0, RemoteKeySet wraps all fetch failures with
	// %w and returns an unwrapped error for a signature mismatch. Capture
	// the distinction here, before IDTokenVerifier formats the error with %v.
	// Only the synchronous verification call writes this request's outcome.
	if unavailable, ok := ctx.Value(jwksOutcomeKey{}).(*bool); ok && errors.Unwrap(err) != nil {
		*unavailable = true
	}
	return payload, err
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
	keyClient := h
	baseTransport := h.Transport
	if baseTransport == nil {
		baseTransport = http.DefaultTransport
	}
	keyClient.Transport = jwksTransport{base: baseTransport}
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
		keys := authentikKeySet{remote: oidc.NewRemoteKeySet(oidc.ClientContext(context.Background(), &keyClient), doc.Keys)}
		verifier := oidc.NewVerifier(issuer, keys, &oidc.Config{ClientID: aud, SupportedSigningAlgs: []string{oidc.RS256}})
		a.issuers[issuer] = akIssuer{id, verifier}
	}
	return a, nil
}

// Accept the resource alone or exactly the resource and the initiating OIDC
// client. Extra, repeated or unrelated audiences fail.
func authentikAudienceOK(values []string, resource, client string) bool {
	if len(values) == 1 {
		return values[0] == resource
	}
	return len(values) == 2 && resource != client &&
		slices.Contains(values, resource) && slices.Contains(values, client)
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
	var jwksUnavailable bool
	t, e := i.verifier.Verify(context.WithValue(ctx, jwksOutcomeKey{}, &jwksUnavailable), raw)
	if e != nil {
		if jwksUnavailable {
			return deny, errAuthUnavailable
		}
		return deny, errToken
	}
	if t.Subject == "" || len(t.Subject) > 255 || !authentikAudienceOK(t.Audience, a.aud, i.client) || t.IssuedAt.IsZero() || t.IssuedAt.After(time.Now().Add(time.Minute)) || !t.Expiry.After(t.IssuedAt) {
		return deny, errToken
	}
	req, e := http.NewRequestWithContext(ctx, "POST", a.endpoint, strings.NewReader(url.Values{"token": {raw}, "token_type_hint": {"access_token"}}.Encode()))
	if e != nil {
		return deny, errAuthUnavailable
	}
	req.SetBasicAuth(a.reader, a.secret)
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	resp, e := a.client.Do(req)
	if e != nil {
		return deny, errAuthUnavailable
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusTooManyRequests ||
		resp.StatusCode >= 500 && resp.StatusCode <= 599 {
		return deny, errAuthUnavailable
	}
	if resp.StatusCode != http.StatusOK {
		return deny, errToken
	}
	body, e := io.ReadAll(io.LimitReader(resp.Body, 65537))
	if e != nil || len(body) > 65536 {
		return deny, errAuthUnavailable
	}
	var result struct {
		Active               *bool
		Client               string `json:"client_id"`
		Scope, Iss, Sub, Jti string
		Exp                  int64
		Aud                  json.RawMessage
	}
	if e := json.Unmarshal(body, &result); e != nil || result.Active == nil {
		return deny, errAuthUnavailable
	}
	if !*result.Active || result.Client != i.client || result.Iss != t.Issuer || result.Sub != t.Subject || result.Exp != t.Expiry.Unix() || time.Now().Unix() >= result.Exp || result.Jti != c.Jti || !slices.Contains(strings.Fields(result.Scope), a.scope) {
		return deny, errToken
	}
	var single string
	var list []string
	if json.Unmarshal(result.Aud, &single) == nil {
		list = []string{single}
	} else if json.Unmarshal(result.Aud, &list) != nil {
		return deny, errToken
	}
	if !authentikAudienceOK(list, a.aud, i.client) || len(list) != len(t.Audience) {
		return deny, errToken
	}
	return core.Actor{Issuer: t.Issuer, Subject: t.Subject, ClientID: i.client}, nil
}

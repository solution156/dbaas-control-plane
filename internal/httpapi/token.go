package httpapi

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/solution156/dbaas-control-plane/internal/core"
)

type AccessTokens struct{ Verifier *oidc.IDTokenVerifier }

var errToken = errors.New("invalid access token")

// Authenticate only accepts signed JWT access tokens for this resource server,
// never an ID token. The verified issuer and subject index local memberships.
func (a AccessTokens) Authenticate(ctx context.Context, raw string) (core.Actor, error) {
	parts := strings.Split(raw, ".")
	if a.Verifier == nil || len(parts) != 3 || len(parts[0]) > 2048 || len(raw) > 12000 {
		return core.Actor{}, errToken
	}
	header, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return core.Actor{}, errToken
	}
	var h struct {
		Type string `json:"typ"`
	}
	if err = json.Unmarshal(header, &h); err != nil || (!strings.EqualFold(h.Type, "at+jwt") && !strings.EqualFold(h.Type, "application/at+jwt")) {
		return core.Actor{}, errToken
	}
	t, err := a.Verifier.Verify(ctx, raw)
	if err != nil || len(t.Subject) == 0 || len(t.Subject) > 255 || t.IssuedAt.IsZero() || t.IssuedAt.After(time.Now().Add(time.Minute)) || !t.Expiry.After(t.IssuedAt) {
		return core.Actor{}, errToken
	}
	var claims struct {
		ClientID string `json:"client_id"`
		JWTID    string `json:"jti"`
	}
	if t.Claims(&claims) != nil || claims.ClientID == "" || claims.JWTID == "" {
		return core.Actor{}, errToken
	}
	return core.Actor{Issuer: t.Issuer, Subject: t.Subject, ClientID: claims.ClientID}, nil
}

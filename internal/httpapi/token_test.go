package httpapi

import (
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"fmt"
	"testing"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/go-jose/go-jose/v4"
)

func TestAccessTokenVerification(t *testing.T) {
	const issuer = "https://idp.example.invalid"
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	other, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	provider := AccessTokens{Verifier: oidc.NewVerifier(issuer, &oidc.StaticKeySet{PublicKeys: []crypto.PublicKey{&key.PublicKey}}, &oidc.Config{ClientID: "dbaas-api", SupportedSigningAlgs: []string{oidc.RS256}})}
	now := time.Now().Truncate(time.Second)
	for _, tc := range []struct {
		name, typ, audience, iss string
		exp                      time.Time
		key                      *rsa.PrivateKey
		ok                       bool
	}{
		{"access", "at+jwt", "dbaas-api", issuer, now.Add(time.Minute), key, true},
		{"id token", "JWT", "dbaas-api", issuer, now.Add(time.Minute), key, false},
		{"authentik-native-access-denied-until-profile-approved", "JWT", "dbaas-api", issuer, now.Add(time.Minute), key, false},
		{"wrong audience", "at+jwt", "other", issuer, now.Add(time.Minute), key, false},
		{"wrong issuer", "at+jwt", "dbaas-api", issuer + "/other", now.Add(time.Minute), key, false},
		{"expired", "at+jwt", "dbaas-api", issuer, now.Add(-time.Minute), key, false},
		{"wrong key", "at+jwt", "dbaas-api", issuer, now.Add(time.Minute), other, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			signer, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: tc.key}, (&jose.SignerOptions{}).WithType(jose.ContentType(tc.typ)))
			if err != nil {
				t.Fatal(err)
			}
			raw := []byte(fmt.Sprintf(`{"iss":%q,"aud":%q,"sub":"alice","iat":%d,"exp":%d,"client_id":"frontend","jti":"fixture"}`, tc.iss, tc.audience, now.Unix(), tc.exp.Unix()))
			if tc.name == "authentik-native-access-denied-until-profile-approved" {
				raw = []byte(fmt.Sprintf(`{"iss":%q,"aud":"dbaas-api","sub":"alice","iat":%d,"exp":%d,"azp":"frontend","uid":"fixture-only","scope":"openid dbaas","jti":"fixture"}`, issuer, now.Unix(), tc.exp.Unix()))
			}
			signed, err := signer.Sign(raw)
			if err != nil {
				t.Fatal(err)
			}
			token, err := signed.CompactSerialize()
			if err != nil {
				t.Fatal(err)
			}
			a, err := provider.Authenticate(t.Context(), token)
			if tc.ok && (err != nil || a.Issuer != issuer || a.Subject != "alice") || !tc.ok && err == nil {
				t.Fatalf("unexpected decision: %#v %v", a, err)
			}
		})
	}
}

package main

import (
	"strings"
	"testing"
	"time"
)

func TestOwnerRequestValidation(t *testing.T) {
	valid := request{Action: "enroll", Project: "10000000-0000-4000-8000-000000000023", Instance: "10000000-0000-4000-8000-000000000024", Placement: "10000000-0000-4000-8000-000000000025", Revision: strings.Repeat("a", 64), UID: "cluster-uid", Prober: "proof_reader", Host: "tenant.example.test", Port: 5432, Database: "tenantdb", AppRole: "tenant_app", TargetID: "10000000-0000-4000-8000-000000000026", CARef: "10000000-0000-4000-8000-000000000027", CredentialRef: "10000000-0000-4000-8000-000000000028", CADigest: strings.Repeat("b", 64), LeafDigest: strings.Repeat("c", 64), CredentialUntil: time.Now().UTC().Add(time.Hour), ApprovedIP: "127.0.0.1"}
	if !valid.valid(time.Now()) {
		t.Fatal("valid owner enrollment rejected")
	}
	cases := map[string]func(*request){"unknown action": func(r *request) { r.Action = "rotate" }, "identifier injection": func(r *request) { r.Prober = "a;DROP" }, "no endpoint": func(r *request) { r.Host = "" }, "expired credential": func(r *request) { r.CredentialUntil = time.Now().Add(-time.Second) }, "CIDR instead of address": func(r *request) { r.ApprovedIP = "127.0.0.1/24" }, "bad digest": func(r *request) { r.LeafDigest = "x" }, "zero port": func(r *request) { r.Port = 0 }}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			r := valid
			mutate(&r)
			if r.valid(time.Now()) {
				t.Fatal("invalid owner request accepted")
			}
		})
	}
	revoke := request{Action: "invalidate", Project: valid.Project, Instance: valid.Instance, Placement: valid.Placement, Epoch: 1}
	if !revoke.valid(time.Now()) {
		t.Fatal("valid owner invalidation rejected")
	}
	revoke.Epoch = 0
	if revoke.valid(time.Now()) {
		t.Fatal("zero epoch accepted")
	}
}

func TestOwnerRequestRejectsCredentialsAndTrailingValues(t *testing.T) {
	base := `{"action":"invalidate","project":"10000000-0000-4000-8000-000000000023","instance":"10000000-0000-4000-8000-000000000024","placement":"10000000-0000-4000-8000-000000000025","epoch":1}`
	if _, err := readRequest(strings.NewReader(base)); err != nil {
		t.Fatal("valid invalidation JSON rejected")
	}
	for _, text := range []string{strings.TrimSuffix(base, "}") + `,"password":"must-not-accept"}`, base + ` {}`, strings.TrimSuffix(base, "}") + `,"host":"ignored.invalid"}`, strings.TrimSuffix(base, "}") + `,"epoch":2}`} {
		if _, err := readRequest(strings.NewReader(text)); err == nil {
			t.Fatal("unsupported, secret, or trailing JSON accepted")
		}
	}
}

package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func makeCertificate(t *testing.T, template, parent *x509.Certificate, signer *ecdsa.PrivateKey) (*x509.Certificate, *ecdsa.PrivateKey) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	if parent == nil {
		parent, signer = template, key
	}
	raw, err := x509.CreateCertificate(rand.Reader, template, parent, &key.PublicKey, signer)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(raw)
	if err != nil {
		t.Fatal(err)
	}
	return cert, key
}

func TestTenantTLS(t *testing.T) {
	now := time.Now().Truncate(time.Second)
	host := "tenant.fixture.invalid"
	root := func(serial int64) (*x509.Certificate, *ecdsa.PrivateKey) {
		return makeCertificate(t, &x509.Certificate{
			SerialNumber: big.NewInt(serial), Subject: pkix.Name{CommonName: "Fixture CA"},
			NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour),
			IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
		}, nil, nil)
	}
	ca, caKey := root(1)
	otherCA, _ := root(2)
	for _, tc := range []struct {
		name              string
		names             []string
		wrongCA, wrongPin bool
		want              bool
	}{
		{name: "exact", names: []string{host}, want: true},
		{name: "mismatched SAN", names: []string{"other.fixture.invalid"}},
		{name: "CN only"},
		{name: "wildcard only", names: []string{"*.fixture.invalid"}},
		{name: "wrong authority", names: []string{host}, wrongCA: true},
		{name: "wrong same-name leaf", names: []string{host}, wrongPin: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			leaf, key := makeCertificate(t, &x509.Certificate{
				SerialNumber: big.NewInt(42), Subject: pkix.Name{CommonName: host},
				DNSNames: tc.names, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(2 * time.Hour),
				ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			}, ca, caKey)
			trust := ca
			if tc.wrongCA {
				trust = otherCA
			}
			caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: trust.Raw})
			pinned := leaf
			if tc.wrongPin {
				pinned = ca
			}
			b := binding{host: host, caDigest: digest(caPEM), leafDigest: digest(pinned.Raw)}
			var deadline time.Time
			config, err := verifiedTLS(b, caPEM, &deadline)
			if err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
			defer cancel()
			clientPipe, serverPipe := net.Pipe()
			defer clientPipe.Close()
			defer serverPipe.Close()
			server := tls.Server(serverPipe, &tls.Config{
				Certificates: []tls.Certificate{{Certificate: [][]byte{leaf.Raw}, PrivateKey: key}},
			})
			result := make(chan error, 1)
			go func() { result <- server.HandshakeContext(ctx) }()
			client := tls.Client(clientPipe, config)
			err = client.HandshakeContext(ctx)
			if err != nil {
				_ = clientPipe.Close()
			}
			serverErr := <-result
			if (err == nil) != tc.want || tc.want && (serverErr != nil || !deadline.Equal(ca.NotAfter)) ||
				!tc.want && !deadline.IsZero() {
				t.Fatalf("unexpected TLS or certificate deadline result: client=%v server=%v deadline=%v", err, serverErr, deadline)
			}
		})
	}
	var deadline time.Time
	if _, err := verifiedTLS(binding{}, []byte("bad CA"), &deadline); err == nil {
		t.Fatal("unexpected acceptance of CA material")
	}
}

func TestTenantBindingAndMaterial(t *testing.T) {
	const id = "00000000-0000-0000-0000-000000000001"
	valid := binding{host: "tenant.fixture.invalid", port: 5432, uid: "fixture", database: "proof_db", appRole: "proof_app",
		targetID: id, attempt: id, caRef: id, credentialRef: id}
	if !valid.valid() {
		t.Fatal("valid binding rejected")
	}
	for _, host := range []string{"127.0.0.1", "0x7f.0.0.1", "0x7f.0x0.0x0.0x1", "::1", "tenant.fixture.invalid.", "TENANT.fixture.invalid",
		"postgres://tenant.fixture.invalid", "tenant.fixture.invalid,other.invalid", "*.fixture.invalid", "tenant.invalid\n"} {
		b := valid
		b.host = host
		if b.valid() {
			t.Errorf("accepted host %q", host)
		}
	}
	path := t.TempDir()
	root, err := os.OpenRoot(path)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	if err := os.WriteFile(filepath.Join(path, "version"), []byte("synthetic-fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := loadMaterial(root, "version"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("version", filepath.Join(path, "alias")); err != nil {
		t.Fatal(err)
	}
	if _, err := loadMaterial(root, "alias"); err == nil {
		t.Fatal("accepted a version symlink")
	}
	if err := os.Chmod(filepath.Join(path, "version"), 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := loadMaterial(root, "version"); err == nil {
		t.Fatal("accepted a public version file")
	}
}

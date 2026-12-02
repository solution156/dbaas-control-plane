package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/solution156/dbaas-control-plane/internal/core"
	"github.com/solution156/dbaas-control-plane/internal/httpapi"
	"github.com/solution156/dbaas-control-plane/internal/platform"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx); err != nil {
		slog.Error("api stopped", "reason", err.Error())
		os.Exit(1)
	}
}
func run(ctx context.Context) error {
	initCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	db, err := platform.OpenDB(initCtx)
	if err != nil {
		return err
	}
	defer db.Close()
	issuer, audience := os.Getenv("DBAAS_OIDC_ISSUER"), os.Getenv("DBAAS_OIDC_AUDIENCE")
	u, err := url.Parse(issuer)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.Fragment != "" || u.RawQuery != "" || audience == "" {
		return errors.New("invalid issuer or audience configuration")
	}
	client, err := platform.TLSClient(os.Getenv("DBAAS_OIDC_CA_FILE"))
	if err != nil {
		return errors.New("OIDC trust configuration unavailable")
	}
	provider, err := oidc.NewProvider(oidc.ClientContext(initCtx, client), issuer)
	if err != nil {
		return errors.New("OIDC discovery failed")
	}
	verifier := provider.VerifierContext(oidc.ClientContext(context.Background(), client), &oidc.Config{ClientID: audience, SupportedSigningAlgs: []string{oidc.RS256}})
	cert, key := os.Getenv("DBAAS_TLS_CERT_FILE"), os.Getenv("DBAAS_TLS_KEY_FILE")
	if cert == "" || key == "" {
		return errors.New("API TLS certificate and key are required")
	}
	srv := &http.Server{Addr: ":8443", Handler: httpapi.New(core.Store{DB: db}, httpapi.AccessTokens{Verifier: verifier}, db.Ping), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 20 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 24 << 10}
	done := make(chan error, 1)
	go func() { done <- srv.ListenAndServeTLS(cert, key) }()
	select {
	case err := <-done:
		if !errors.Is(err, http.ErrServerClosed) {
			return errors.New("HTTPS server unavailable")
		}
		return nil
	case <-ctx.Done():
		grace, finish := context.WithTimeout(context.Background(), 15*time.Second)
		defer finish()
		return srv.Shutdown(grace)
	}
}

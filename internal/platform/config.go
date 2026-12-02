package platform

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

func OpenDB(ctx context.Context) (*pgxpool.Pool, error) {
	dsn, err := ReadValue(os.Getenv("DBAAS_DSN_FILE"))
	if err != nil {
		return nil, errors.New("database configuration unavailable")
	}
	config, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		return nil, errors.New("invalid database configuration")
	}
	// A production process does not accept plaintext or unauthenticated TLS.
	tlsConfig := config.ConnConfig.TLSConfig
	if !strings.HasPrefix(dsn, "postgres://") && !strings.HasPrefix(dsn, "postgresql://") {
		return nil, errors.New("database configuration requires a PostgreSQL URL")
	}
	if tlsConfig == nil || tlsConfig.InsecureSkipVerify || len(config.ConnConfig.Fallbacks) != 0 {
		return nil, errors.New("database configuration requires sslmode=verify-full and a single host")
	}
	config.MaxConns = 8
	config.ConnConfig.ConnectTimeout = 5 * time.Second
	pool, err := pgxpool.NewWithConfig(ctx, config)
	if err != nil {
		return nil, errors.New("database pool unavailable")
	}
	if err = pool.Ping(ctx); err != nil {
		pool.Close()
		return nil, errors.New("database unavailable")
	}
	return pool, nil
}

func ReadValue(path string) (string, error) {
	if path == "" {
		return "", errors.New("missing configuration file path")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	s := strings.TrimSpace(string(data))
	if s == "" || len(s) > 32768 {
		return "", errors.New("invalid configuration file size")
	}
	return s, nil
}

func TLSClient(caFile string) (*http.Client, error) {
	roots, err := x509.SystemCertPool()
	if err != nil {
		return nil, err
	}
	if caFile != "" {
		pem, err := os.ReadFile(caFile)
		if err != nil {
			return nil, err
		}
		if !roots.AppendCertsFromPEM(pem) {
			return nil, errors.New("invalid CA bundle")
		}
	}
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.Proxy = nil
	tr.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: roots}
	return &http.Client{Transport: tr, Timeout: 8 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, nil
}

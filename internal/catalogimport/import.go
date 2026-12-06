// Package catalogimport sends a Catalog artifact and its digest to PostgreSQL.
package catalogimport

import (
	"context"
	"errors"
	"io"
	"os"
	"strings"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

var (
	ErrInvalidArtifact = errors.New("invalid catalog artifact or digest")
	ErrRevisionDrift   = errors.New("catalog revision already has different bytes")
	ErrRetryable       = errors.New("concurrent catalog import: retry in a new transaction")
)

// Import returns true on first import and false when the exact bytes exist.
func Import(ctx context.Context, db *pgxpool.Pool, manifestPath string) (bool, error) {
	manifest, err := readBounded(manifestPath, 65536)
	if err != nil {
		return false, errors.New("cannot read catalog manifest")
	}
	digest, err := readBounded(manifestPath+".sha256", 65)
	if err != nil {
		return false, errors.New("cannot read catalog digest")
	}
	var inserted bool
	err = db.QueryRow(ctx, "SELECT dbaas.import_catalog_revision($1, $2)",
		manifest, strings.TrimSuffix(string(digest), "\n")).Scan(&inserted)
	if err == nil {
		return inserted, nil
	}
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		switch pgErr.Code {
		case "22021", "22023", "22P02":
			return false, ErrInvalidArtifact
		case "23505":
			return false, ErrRevisionDrift
		case "40001":
			return false, ErrRetryable
		}
	}
	return false, errors.New("catalog import failed")
}

func readBounded(path string, limit int64) ([]byte, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if int64(len(data)) > limit {
		return nil, ErrInvalidArtifact
	}
	return data, err
}

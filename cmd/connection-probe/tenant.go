package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"
)

var dnsName = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*\.[a-z]([a-z0-9-]{0,61}[a-z0-9])?$`)

type binding struct {
	attempt, uid, host, database, appRole, targetID string
	caRef, credentialRef, caDigest, leafDigest      string
	approvedAddress                                 string
	port                                            int
}

func (b binding) valid() bool {
	return len(b.host) <= 253 && dnsName.MatchString(b.host) &&
		b.port > 0 && b.port <= 65535 && identifier.MatchString(b.database) && identifier.MatchString(b.appRole) &&
		b.uid != "" && uuid.MatchString(b.attempt) && uuid.MatchString(b.targetID) &&
		uuid.MatchString(b.caRef) && uuid.MatchString(b.credentialRef)
}

func digest(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func loadMaterial(root *os.Root, name string) ([]byte, error) {
	entry, err := root.Lstat(name)
	if err != nil || !entry.Mode().IsRegular() {
		return nil, errors.New("invalid material file")
	}
	f, err := root.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !os.SameFile(entry, info) || info.Mode().Perm()&0077 != 0 {
		return nil, errors.New("invalid material file")
	}
	const maxSize = 64 * 1024
	data, err := io.ReadAll(io.LimitReader(f, maxSize+1))
	if err != nil || len(data) == 0 || len(data) > maxSize {
		return nil, errors.New("invalid material size")
	}
	return data, nil
}

func verifiedTLS(b binding, ca []byte, chainUntil *time.Time) (*tls.Config, error) {
	roots := x509.NewCertPool()
	if digest(ca) != b.caDigest || !roots.AppendCertsFromPEM(ca) {
		return nil, errors.New("CA material does not match")
	}
	return &tls.Config{
		MinVersion: tls.VersionTLS12,
		ServerName: b.host,
		RootCAs:    roots,
		VerifyConnection: func(state tls.ConnectionState) error {
			// Go already checked the chain and hostname against the selected
			// roots. Require an exact DNS SAN and the enrolled public leaf too.
			if len(state.VerifiedChains) == 0 || len(state.PeerCertificates) == 0 {
				return errors.New("unverified chain")
			}
			leaf := state.PeerCertificates[0]
			if digest(leaf.Raw) != b.leafDigest ||
				!slices.ContainsFunc(leaf.DNSNames, func(name string) bool { return strings.EqualFold(name, b.host) }) {
				return errors.New("server certificate does not match")
			}
			for _, chain := range state.VerifiedChains {
				for _, cert := range chain {
					if chainUntil.IsZero() || cert.NotAfter.Before(*chainUntil) {
						*chainUntil = cert.NotAfter
					}
				}
			}
			return nil
		},
	}, nil
}

func singleAddress(ctx context.Context, hostname, approvedAddress string) ([]string, error) {
	// Qualify the name to avoid resolver search suffixes. Pass pgx one numeric
	// destination, so it cannot retry another address or negotiate plaintext.
	addresses, err := net.DefaultResolver.LookupNetIP(ctx, "ip", hostname+".")
	if err != nil || len(addresses) == 0 {
		return nil, errors.New("target lookup failed")
	}
	approved, err := netip.ParseAddr(approvedAddress)
	if err != nil || approved.Zone() != "" {
		return nil, errors.New("invalid approved address")
	}
	approved = approved.Unmap()
	ip := addresses[0].Unmap()
	if ip != approved || ip.Zone() != "" || slices.ContainsFunc(addresses, func(addr netip.Addr) bool { return addr.Zone() != "" || addr.Unmap() != approved }) {
		return nil, errors.New("ambiguous target address")
	}
	return []string{ip.String()}, nil
}

func probeTenant(ctx context.Context, o options, b binding) (time.Time, string) {
	var deadline time.Time
	if !b.valid() {
		return deadline, "invalid enrolled target"
	}
	root, err := os.OpenRoot(o.material)
	if err != nil {
		return deadline, "fixture material unavailable"
	}
	defer root.Close()
	info, err := root.Stat(".")
	if err != nil || info.Mode().Perm()&0077 != 0 {
		return deadline, "fixture material directory is not private"
	}
	ca, err := loadMaterial(root, b.caRef+".ca.pem")
	if err != nil {
		return deadline, "CA version unavailable"
	}
	tlsConfig, err := verifiedTLS(b, ca, &deadline)
	if err != nil {
		return deadline, "CA version mismatch"
	}
	password, err := loadMaterial(root, b.credentialRef+".password")
	if err != nil || bytes.ContainsAny(password, "\x00\r\n") {
		return deadline, "credential version unavailable"
	}
	defer clear(password)
	c, err := baseConfig()
	if err != nil {
		return deadline, "tenant configuration failed"
	}
	c.Host, c.Port, c.User, c.Database = b.host, uint16(b.port), b.appRole, b.database
	c.Password = string(password)
	c.TLSConfig, c.Fallbacks = tlsConfig, nil
	c.LookupFunc = func(ctx context.Context, hostname string) ([]string, error) {
		return singleAddress(ctx, hostname, b.approvedAddress)
	}
	c.RequireAuth, c.ChannelBinding = "scram-sha-256", "require"
	c.RuntimeParams["application_name"] = "dbaas-connection-probe"
	c.RuntimeParams["search_path"] = "pg_catalog"
	c.RuntimeParams["statement_timeout"] = "5s"
	c.DefaultQueryExecMode = pgx.QueryExecModeExec
	tenant, err := pgx.ConnectConfig(ctx, c)
	c.Password = ""
	if err != nil || deadline.IsZero() {
		if tenant != nil {
			closeConnection(tenant)
		}
		return deadline, "tenant TLS or app authentication failed"
	}
	defer closeConnection(tenant)
	failure := checkTenant(ctx, tenant, o, b, &deadline)
	return deadline, failure
}

func checkTenant(ctx context.Context, tenant *pgx.Conn, o options, b binding, deadline *time.Time) string {
	tx, err := tenant.Begin(ctx)
	if err != nil {
		return "tenant transaction failed"
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var restricted bool
	var roleExpiry pgtype.Timestamptz
	err = tx.QueryRow(ctx, `SELECT current_database() = $1 AND session_user = $2 AND current_user = $2
		AND current_setting('server_version_num')::integer BETWEEN 170000 AND 179999
		AND r.rolcanlogin AND NOT (r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls)
		AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members m WHERE m.member = r.oid)
		AND NOT EXISTS (SELECT FROM pg_catalog.pg_database d WHERE d.datname = current_database() AND d.datdba = r.oid)
		AND NOT pg_catalog.has_schema_privilege('dbaas_probe', 'CREATE')
		AND (SELECT count(*) = 2 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
		     WHERE n.nspname = 'dbaas_probe' AND n.nspowner <> r.oid AND c.relowner <> r.oid
		       AND c.relpersistence = 'p' AND c.relkind = 'r' AND c.relname IN ('identity', 'marker'))
		AND NOT pg_catalog.has_table_privilege('dbaas_probe.identity', 'INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER')
		AND NOT pg_catalog.has_any_column_privilege('dbaas_probe.identity', 'INSERT, UPDATE'), r.rolvaliduntil
		FROM pg_catalog.pg_roles r WHERE r.rolname = session_user`, b.database, b.appRole).Scan(&restricted, &roleExpiry)
	if err != nil || !restricted || (roleExpiry.Valid && roleExpiry.InfinityModifier == pgtype.NegativeInfinity) {
		return "tenant login or fixture scope mismatch"
	}
	if roleExpiry.Valid && roleExpiry.InfinityModifier == pgtype.Finite && roleExpiry.Time.Before(*deadline) {
		*deadline = roleExpiry.Time
	}

	var target, project, instance, placement, uid string
	err = tx.QueryRow(ctx, `SELECT target_id::text, project_id::text, instance_id::text,
		placement_id::text, remote_uid FROM dbaas_probe.identity
		WHERE (SELECT count(*) FROM (SELECT 1 FROM dbaas_probe.identity LIMIT 2) copies) = 1`).Scan(&target, &project, &instance, &placement, &uid)
	if err != nil || target != b.targetID || project != o.project || instance != o.instance ||
		placement != o.placement || uid != b.uid {
		return "tenant identity mismatch"
	}
	// Use one synthetic marker and its own transaction. Only a successful
	// rollback counts, so an uncertain result never publishes a descriptor.
	tag, err := tx.Exec(ctx, `INSERT INTO dbaas_probe.marker (id) VALUES ($1)`, b.attempt)
	if err != nil || tag.RowsAffected() != 1 {
		return "tenant marker write failed"
	}
	var read string
	err = tx.QueryRow(ctx, `SELECT id::text FROM dbaas_probe.marker WHERE id = $1`, b.attempt).Scan(&read)
	if err != nil || read != b.attempt {
		return "tenant marker read failed"
	}
	if tx.Rollback(ctx) != nil {
		return "tenant rollback failed"
	}
	return ""
}

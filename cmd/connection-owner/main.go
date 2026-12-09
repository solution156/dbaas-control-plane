// connection-owner records externally verified connection bindings; it does not
// issue credentials or implement a credential broker. Metadata DB authority is
// provided by the site's authenticated local PostgreSQL socket.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

var (
	identifier = regexp.MustCompile(`^[a-z_][a-z0-9_]{0,62}$`)
	uuid       = regexp.MustCompile(`^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$`)
	digest     = regexp.MustCompile(`^[a-f0-9]{64}$`)
	dns        = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*\.[a-z]([a-z0-9-]{0,61}[a-z0-9])?$`)
)

type request struct {
	Action          string    `json:"action"`
	Project         string    `json:"project"`
	Instance        string    `json:"instance"`
	Placement       string    `json:"placement"`
	Revision        string    `json:"revision,omitempty"`
	UID             string    `json:"uid,omitempty"`
	Prober          string    `json:"prober,omitempty"`
	Host            string    `json:"host,omitempty"`
	Port            int       `json:"port,omitempty"`
	Database        string    `json:"database,omitempty"`
	AppRole         string    `json:"appRole,omitempty"`
	TargetID        string    `json:"targetId,omitempty"`
	CARef           string    `json:"caRef,omitempty"`
	CredentialRef   string    `json:"credentialRef,omitempty"`
	CADigest        string    `json:"caSha256,omitempty"`
	LeafDigest      string    `json:"leafSha256,omitempty"`
	CredentialUntil time.Time `json:"credentialUntil,omitempty"`
	ApprovedIP      string    `json:"approvedIp,omitempty"`
	Epoch           int64     `json:"epoch,omitempty"`
}

func (r request) valid(now time.Time) bool {
	if !uuid.MatchString(r.Project) || !uuid.MatchString(r.Instance) || !uuid.MatchString(r.Placement) {
		return false
	}
	if r.Action == "invalidate" {
		return r.Epoch > 0 && r.Revision == "" && r.UID == "" && r.Prober == "" && r.Host == "" && r.Port == 0 && r.Database == "" && r.AppRole == "" && r.TargetID == "" && r.CARef == "" && r.CredentialRef == "" && r.CADigest == "" && r.LeafDigest == "" && r.CredentialUntil.IsZero() && r.ApprovedIP == ""
	}
	ip, err := netip.ParseAddr(r.ApprovedIP)
	return r.Action == "enroll" && r.Epoch == 0 && digest.MatchString(r.Revision) && len(r.UID) > 0 && len(r.UID) <= 255 && identifier.MatchString(r.Prober) && len(r.Host) <= 253 && dns.MatchString(r.Host) && r.Port > 0 && r.Port <= 65535 && identifier.MatchString(r.Database) && identifier.MatchString(r.AppRole) && uuid.MatchString(r.TargetID) && uuid.MatchString(r.CARef) && uuid.MatchString(r.CredentialRef) && r.CARef != r.CredentialRef && digest.MatchString(r.CADigest) && digest.MatchString(r.LeafDigest) && r.CredentialUntil.After(now) && err == nil && ip.Zone() == ""
}

func readRequest(in io.Reader) (request, error) {
	var r request
	data, err := io.ReadAll(io.LimitReader(in, 32769))
	if err != nil || len(data) > 32768 {
		return request{}, fmt.Errorf("invalid request")
	}
	keys := json.NewDecoder(bytes.NewReader(data))
	open, err := keys.Token()
	if err != nil || open != json.Delim('{') {
		return request{}, fmt.Errorf("invalid request")
	}
	seen := make(map[string]bool)
	for keys.More() {
		token, err := keys.Token()
		key, ok := token.(string)
		if err != nil || !ok || seen[key] {
			return request{}, fmt.Errorf("invalid request")
		}
		seen[key] = true
		var value json.RawMessage
		if keys.Decode(&value) != nil {
			return request{}, fmt.Errorf("invalid request")
		}
	}
	if close, err := keys.Token(); err != nil || close != json.Delim('}') {
		return request{}, fmt.Errorf("invalid request")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&r); err != nil {
		return request{}, err
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return request{}, fmt.Errorf("invalid request")
	}
	if !r.valid(time.Now()) {
		return request{}, fmt.Errorf("invalid request")
	}
	return r, nil
}

func apply(ctx context.Context, conn *pgx.Conn, r request) (int64, error) {
	tx, err := conn.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
	if err != nil {
		return 0, err
	}
	defer tx.Rollback(ctx)
	var epoch int64
	if r.Action == "enroll" {
		err = tx.QueryRow(ctx, `SELECT dbaas.enroll_connection_binding($1,$2,$3,$4,$5,($6::text)::regrole,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,($17::text)::inet)`, r.Project, r.Instance, r.Placement, r.Revision, r.UID, r.Prober, r.Host, r.Port, r.Database, r.AppRole, r.TargetID, r.CARef, r.CredentialRef, r.CADigest, r.LeafDigest, r.CredentialUntil, r.ApprovedIP).Scan(&epoch)
	} else {
		var changed bool
		err = tx.QueryRow(ctx, `SELECT dbaas.invalidate_connection_binding($1,$2,$3,$4)`, r.Project, r.Instance, r.Placement, r.Epoch).Scan(&changed)
		if err == nil && !changed {
			return 0, fmt.Errorf("not eligible")
		}
		epoch = r.Epoch
	}
	if err != nil {
		return 0, err
	}
	_, err = tx.Exec(ctx, `INSERT INTO dbaas.access_audit(project_id,issuer,subject,action,resource) VALUES ($1,'database-role',session_user,$2,$3)`, r.Project, "connection_binding_"+r.Action, r.Instance)
	if err != nil {
		return 0, err
	}
	if err = tx.Commit(ctx); err != nil {
		return 0, err
	}
	return epoch, nil
}

func main() {
	socket := flag.String("metadata-socket", "", "authenticated local metadata socket directory")
	database := flag.String("metadata-database", "", "metadata database")
	login := flag.String("metadata-user", "", "database owner login")
	port := flag.Uint("metadata-port", 5432, "metadata socket port")
	flag.Parse()
	if flag.NArg() != 0 || !filepath.IsAbs(*socket) || !identifier.MatchString(*database) || !identifier.MatchString(*login) || *port == 0 || *port > 65535 {
		fmt.Fprintln(os.Stderr, "connection owner: invalid arguments")
		os.Exit(2)
	}
	r, err := readRequest(os.Stdin)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connection owner: invalid request")
		os.Exit(2)
	}
	for _, e := range os.Environ() {
		k, _, _ := strings.Cut(e, "=")
		if strings.HasPrefix(k, "PG") {
			if os.Unsetenv(k) != nil {
				fmt.Fprintln(os.Stderr, "connection owner: environment isolation failed")
				os.Exit(1)
			}
		}
	}
	c, err := pgx.ParseConfig("host=/nonexistent dbname=owner user=owner sslmode=disable passfile=''")
	if err != nil {
		fmt.Fprintln(os.Stderr, "connection owner: configuration failed")
		os.Exit(1)
	}
	c.Host, c.Port, c.Database, c.User = *socket, uint16(*port), *database, *login
	c.RuntimeParams["application_name"] = "dbaas-connection-owner"
	c.RuntimeParams["lock_timeout"] = "5s"
	c.RuntimeParams["statement_timeout"] = "8s"
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	conn, err := pgx.ConnectConfig(ctx, c)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connection owner: metadata connection failed")
		os.Exit(1)
	}
	defer conn.Close(context.Background())
	epoch, err := apply(ctx, conn, r)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connection owner: request not applied")
		os.Exit(1)
	}
	fmt.Printf("binding %s epoch %d\n", r.Action, epoch)
}

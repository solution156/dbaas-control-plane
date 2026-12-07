// connection-probe is an operator command for the disposable supervised fixture.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

var (
	identifier = regexp.MustCompile(`^[a-z_][a-z0-9_]{0,62}$`)
	uuid       = regexp.MustCompile(`^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$`)
)

type options struct {
	socket, metadataDB, login, material string
	project, instance, placement        string
	port                                uint
}

func (o options) valid() bool {
	return filepath.IsAbs(o.socket) && filepath.IsAbs(o.material) &&
		o.port > 0 && o.port <= 65535 && identifier.MatchString(o.metadataDB) && identifier.MatchString(o.login) &&
		uuid.MatchString(o.project) && uuid.MatchString(o.instance) && uuid.MatchString(o.placement)
}

func main() {
	var o options
	flag.StringVar(&o.socket, "metadata-socket", "", "trusted local metadata socket directory")
	flag.StringVar(&o.metadataDB, "metadata-database", "", "metadata database name")
	flag.UintVar(&o.port, "metadata-port", 5432, "metadata socket port")
	flag.StringVar(&o.login, "metadata-user", "", "dedicated metadata prober login")
	flag.StringVar(&o.material, "material-dir", "", "private directory of owner-provided version files")
	flag.StringVar(&o.project, "project", "", "project UUID")
	flag.StringVar(&o.instance, "instance", "", "instance UUID")
	flag.StringVar(&o.placement, "placement", "", "placement UUID")
	flag.Parse()
	if flag.NArg() != 0 || !o.valid() {
		fmt.Fprintln(os.Stderr, "connection probe: invalid arguments")
		os.Exit(2)
	}

	// This process takes connection parameters only from typed options and the
	// enrolled binding. pgx's parser otherwise reads PG* settings.
	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		if strings.HasPrefix(key, "PG") {
			if os.Unsetenv(key) != nil {
				fmt.Fprintln(os.Stderr, "connection probe: cannot isolate PostgreSQL settings")
				os.Exit(1)
			}
		}
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	if result := run(ctx, o); result != "" {
		fmt.Fprintln(os.Stderr, "connection probe:", result)
		os.Exit(1)
	}
	fmt.Println("connection proof published")
}

func baseConfig() (*pgx.ConnConfig, error) {
	// No DSN from a caller; start with one inert socket configuration and no
	// password file. The tenant dial adds a single mandatory TLS config.
	return pgx.ParseConfig("host=/nonexistent dbname=probe user=probe sslmode=disable passfile=''")
}

func run(ctx context.Context, o options) string {
	c, err := baseConfig()
	if err != nil {
		return "metadata configuration failed"
	}
	c.Host, c.Port, c.Database, c.User = o.socket, uint16(o.port), o.metadataDB, o.login
	c.RuntimeParams["application_name"] = "dbaas-connection-probe"
	c.RuntimeParams["lock_timeout"] = "5s"
	c.RuntimeParams["statement_timeout"] = "8s"
	c.RuntimeParams["default_transaction_isolation"] = "read committed"
	metadata, err := pgx.ConnectConfig(ctx, c)
	if err != nil {
		return "metadata connection failed"
	}
	defer closeConnection(metadata)

	var b binding
	err = metadata.QueryRow(ctx, `SELECT attempt::text, remote_uid, host, port, target_database, app_role,
		target_id::text, ca_ref::text, broker_ref::text, ca_sha256, leaf_sha256, approved_address
		FROM dbaas.begin_connection_probe($1, $2, $3)`, o.project, o.instance, o.placement).
		Scan(&b.attempt, &b.uid, &b.host, &b.port, &b.database, &b.appRole, &b.targetID, &b.caRef,
			&b.credentialRef, &b.caDigest, &b.leafDigest, &b.approvedAddress)
	if err != nil {
		return "no eligible attempt"
	}
	chainUntil, failure := probeTenant(ctx, o, b)
	if failure != "" {
		return failure
	}

	var published bool
	err = metadata.QueryRow(ctx, `SELECT dbaas.finish_connection_probe($1, $2, $3, $4, $5)`,
		o.project, o.instance, o.placement, b.attempt, chainUntil).Scan(&published)
	if err != nil {
		return "publication outcome unknown"
	}
	if !published {
		return "attempt no longer eligible"
	}
	return ""
}

func closeConnection(c *pgx.Conn) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	_ = c.Close(ctx)
}

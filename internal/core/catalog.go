package core

import "context"

type Offering struct {
	Code     string `json:"code"`
	Engine   string `json:"engine"`
	Version  string `json:"version"`
	Revision string `json:"revision"`
}
type Connection struct {
	Host      string `json:"host"`
	Port      int    `json:"port"`
	BrokerRef string `json:"brokerRef"`
	CARef     string `json:"caRef"`
	TLS       string `json:"sslmode"`
}

func (s Store) Offerings(ctx context.Context, a Actor, p string) ([]Offering, error) {
	if !UUID.MatchString(p) {
		return nil, ErrInvalid
	}
	tx, err := s.actorTx(ctx, a)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)
	var member bool
	if err = tx.QueryRow(ctx, `SELECT EXISTS(SELECT FROM dbaas.projects WHERE id=$1)`, p).Scan(&member); err != nil {
		return nil, err
	}
	if !member {
		return nil, ErrNotFound
	}
	rows, err := tx.Query(ctx, `SELECT code,engine,engine_version,coalesce(o.catalog_digest,dbaas.revision_key(code,engine,engine_version,spec)) FROM dbaas.offerings o JOIN dbaas.project_offerings g ON o.code=g.offering_code WHERE g.project_id=$1 AND o.kind='legacy' AND enabled ORDER BY code`, p)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Offering{}
	for rows.Next() {
		var o Offering
		if err := rows.Scan(&o.Code, &o.Engine, &o.Version, &o.Revision); err != nil {
			return nil, err
		}
		out = append(out, o)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return out, tx.Commit(ctx)
}
func (s Store) Enable(ctx context.Context, a Actor, p, c string) error {
	if !UUID.MatchString(p) || !offeringPattern.MatchString(c) {
		return ErrInvalid
	}
	tx, err := s.actorTx(ctx, a)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	var ok bool
	if err = tx.QueryRow(ctx, `SELECT dbaas.enable_revision($1,$2)`, p, c).Scan(&ok); err != nil {
		return err
	}
	if !ok {
		return ErrNotFound
	}
	return tx.Commit(ctx)
}
func (s Store) Connection(ctx context.Context, a Actor, p, id string) (v Connection, err error) {
	if !UUID.MatchString(p) || !UUID.MatchString(id) {
		return v, ErrInvalid
	}
	tx, err := s.actorTx(ctx, a)
	if err != nil {
		return v, err
	}
	defer tx.Rollback(ctx)
	var state string
	err = tx.QueryRow(ctx, `SELECT decision,coalesce(host,''),coalesce(port,0),coalesce(broker_ref::text,''),coalesce(ca_ref::text,'') FROM dbaas.connection_access($1,$2)`, p, id).Scan(&state, &v.Host, &v.Port, &v.BrokerRef, &v.CARef)
	if err != nil {
		return Connection{}, notFound(err)
	}
	if state != "available" {
		return Connection{}, ErrConflict
	}
	v.TLS = "verify-full"
	return v, tx.Commit(ctx)
}

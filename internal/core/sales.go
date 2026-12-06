package core

import (
	"context"
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5/pgconn"
)

var (
	catalogDigestPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)
	priceAmountPattern   = regexp.MustCompile(`^[0-9]{1,12}(\.[0-9]{1,6})?$`)
	currencyPattern      = regexp.MustCompile(`^[A-Z]{3}$`)
)

type CatalogProfile struct {
	Code   string `json:"code"`
	Digest string `json:"digest"`
}

type PackagePrice struct {
	Amount   string `json:"amount"`
	Currency string `json:"currency"`
	Unit     string `json:"unit"`
}

type PublishPackageRequest struct {
	Profile       CatalogProfile `json:"profile"`
	Terms         string         `json:"terms"`
	InstanceLimit int32          `json:"instanceLimit"`
	Price         *PackagePrice  `json:"price"`
}

type PackageVersion struct {
	Code string `json:"code"`
	PublishPackageRequest
	Status      string     `json:"status"`
	PublishedAt time.Time  `json:"publishedAt"`
	RetiredAt   *time.Time `json:"retiredAt"`
}

type Entitlement struct {
	ID          string    `json:"id"`
	ActivatedAt time.Time `json:"activatedAt"`
}

type Registration struct {
	ID                 string         `json:"id"`
	ProjectID          string         `json:"projectId"`
	PackageVersionCode string         `json:"packageVersionCode"`
	Profile            CatalogProfile `json:"profile"`
	Terms              string         `json:"terms"`
	InstanceLimit      int32          `json:"instanceLimit"`
	Price              *PackagePrice  `json:"price"`
	Status             string         `json:"status"`
	RequestedAt        time.Time      `json:"requestedAt"`
	DecidedAt          *time.Time     `json:"decidedAt"`
	Entitlement        *Entitlement   `json:"entitlement"`
}

func validText(value string, limit int) bool {
	return len(value) <= limit && strings.TrimSpace(value) != "" && !strings.ContainsRune(value, 0) && utf8.ValidString(value)
}

func (s Store) PublishPackage(ctx context.Context, actor Actor, code string, req PublishPackageRequest) (v PackageVersion, created bool, err error) {
	if !offeringPattern.MatchString(code) || !offeringPattern.MatchString(req.Profile.Code) ||
		!catalogDigestPattern.MatchString(req.Profile.Digest) || !validText(req.Terms, 4096) || req.InstanceLimit <= 0 {
		return v, false, ErrInvalid
	}
	var price any
	if p := req.Price; p != nil {
		if !priceAmountPattern.MatchString(p.Amount) || !currencyPattern.MatchString(p.Currency) || !validText(p.Unit, 64) {
			return v, false, ErrInvalid
		}
		price = p
	}
	created, err = s.salesWrite(ctx, actor, &v, `SELECT response, created FROM dbaas.publish_package($1,$2,$3,$4,$5,$6)`,
		code, req.Profile.Code, req.Profile.Digest, req.Terms, req.InstanceLimit, price)
	return v, created, err
}

func (s Store) RetirePackage(ctx context.Context, actor Actor, code string) (v PackageVersion, err error) {
	if !offeringPattern.MatchString(code) {
		return v, ErrInvalid
	}
	_, err = s.salesWrite(ctx, actor, &v, `SELECT response, created FROM dbaas.retire_package($1)`, code)
	return v, err
}

func (s Store) RegisterPackage(ctx context.Context, actor Actor, project, code string) (r Registration, created bool, err error) {
	if !UUID.MatchString(project) || !offeringPattern.MatchString(code) {
		return r, false, ErrInvalid
	}
	created, err = s.salesWrite(ctx, actor, &r, `SELECT response, created FROM dbaas.register_package($1,$2)`, project, code)
	return r, created, err
}

func (s Store) DecideRegistration(ctx context.Context, actor Actor, project, id, decision string) (r Registration, err error) {
	if !UUID.MatchString(project) || !UUID.MatchString(id) || (decision != "approve" && decision != "reject") {
		return r, ErrInvalid
	}
	_, err = s.salesWrite(ctx, actor, &r, `SELECT response, created FROM dbaas.decide_registration($1,$2,$3)`, project, id, decision)
	return r, err
}

func (s Store) salesWrite(ctx context.Context, actor Actor, result any, query string, args ...any) (bool, error) {
	tx, err := s.actorTx(ctx, actor)
	if err != nil {
		return false, err
	}
	defer tx.Rollback(ctx)
	var payload []byte
	var created bool
	if err := tx.QueryRow(ctx, query, args...).Scan(&payload, &created); err != nil {
		return false, salesError(err)
	}
	if err := json.Unmarshal(payload, result); err != nil {
		return false, err
	}
	return created, tx.Commit(ctx)
}

func salesError(err error) error {
	var pg *pgconn.PgError
	if errors.As(err, &pg) {
		switch pg.Code {
		case "DB400":
			return ErrInvalid
		case "DB404":
			return ErrNotFound
		case "DB409":
			return ErrConflict
		case "DB422":
			return ErrOffering
		case "DB429":
			return ErrQuota
		}
	}
	return err
}

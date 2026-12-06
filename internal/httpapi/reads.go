package httpapi

import (
	"context"
	"net/http"
	"net/url"
	"slices"
	"strconv"

	"github.com/solution156/dbaas-control-plane/internal/core"
)

const (
	defaultPageSize = 20
	maxPageSize     = 25
	maxReadQuery    = 2048
)

type actorHandler func(http.ResponseWriter, *http.Request, core.Actor)
type readList[T any] func(context.Context, core.Actor, string, core.PageQuery) ([]T, error)
type readDetail[T any] func(context.Context, core.Actor, *http.Request) (T, error)

type pagePolicy struct {
	defaultStatus string
	statuses      []string
	validKey      func(string) bool
}

func mountReads(mount func(string, actorHandler), db core.Store, key cursorKey) {
	uuidPage := pagePolicy{validKey: core.UUID.MatchString}
	publishedPage := pagePolicy{defaultStatus: "published", validKey: core.ValidPackageCode}
	packagePage := pagePolicy{defaultStatus: "all", statuses: []string{"all", "published", "retired"}, validKey: core.ValidPackageCode}
	registrationPage := pagePolicy{defaultStatus: "all", statuses: []string{"all", "pending", "approved", "rejected"}, validKey: core.ValidPackageCode}
	registrations := func(reviewer bool) readList[core.Registration] {
		return func(ctx context.Context, a core.Actor, project string, q core.PageQuery) ([]core.Registration, error) {
			return db.ListRegistrations(ctx, a, project, reviewer, q)
		}
	}
	registrationKey := func(r core.Registration) string { return r.PackageVersionCode }
	packageCode := func(v core.PackageVersion) string { return v.Code }

	mount("GET /v1/projects", listRead(key, uuidPage, func(ctx context.Context, a core.Actor, _ string, q core.PageQuery) ([]core.Project, error) {
		return db.ListProjects(ctx, a, q)
	}, func(p core.Project) string { return p.ID }))
	mount("GET /v1/projects/{project}/package-versions", listRead(key, publishedPage, db.ListPackageVersions, packageCode))
	mount("GET /v1/projects/{project}/registrations", listRead(key, registrationPage, registrations(false), registrationKey))
	mount("GET /v1/projects/{project}/package-versions/{code}/registration", exactRead(func(ctx context.Context, a core.Actor, r *http.Request) (core.Registration, error) {
		return db.GetPortalRegistration(ctx, a, r.PathValue("project"), r.PathValue("code"))
	}))
	mount("GET /v1/projects/{project}/instances", listRead(key, uuidPage, db.ListInstances, func(v core.Instance) string { return v.ID }))

	mount("GET /v1/admin/projects", listRead(key, uuidPage, func(ctx context.Context, a core.Actor, _ string, q core.PageQuery) ([]core.ReviewProject, error) {
		return db.ListReviewProjects(ctx, a, q)
	}, func(p core.ReviewProject) string { return p.ID }))
	mount("GET /v1/admin/projects/{project}/registrations", listRead(key, registrationPage, registrations(true), registrationKey))
	mount("GET /v1/admin/projects/{project}/registrations/{id}", exactRead(func(ctx context.Context, a core.Actor, r *http.Request) (core.Registration, error) {
		return db.GetReviewRegistration(ctx, a, r.PathValue("project"), r.PathValue("id"))
	}))
	mount("GET /v1/admin/package-versions", listRead(key, packagePage, db.ListPackageVersions, packageCode))
	mount("GET /v1/admin/package-versions/{code}", exactRead(func(ctx context.Context, a core.Actor, r *http.Request) (core.PackageVersion, error) {
		return db.GetPackageVersion(ctx, a, r.PathValue("code"))
	}))
}

func listRead[T any](key cursorKey, policy pagePolicy, list readList[T], itemKey func(T) string) actorHandler {
	return func(w http.ResponseWriter, r *http.Request, a core.Actor) {
		project := r.PathValue("project")
		if project != "" && !core.UUID.MatchString(project) {
			failure(w, 400, "invalid_request")
			return
		}
		query, cursor, code := parsePage(r.URL.RawQuery, policy)
		if code != "" {
			failure(w, 400, code)
			return
		}
		binding := cursorBinding{Route: r.Pattern, Actor: a, Project: project, Status: query.Status, Limit: query.Limit}
		if cursor != "" {
			var valid bool
			query.After, valid = key.decode(binding, cursor)
			if !valid || !policy.validKey(query.After) {
				failure(w, 400, "invalid_cursor")
				return
			}
		}
		items, err := list(r.Context(), a, project, query)
		if err != nil {
			storeError(w, err)
			return
		}
		var next *string
		if len(items) > query.Limit {
			items = items[:query.Limit]
			cursor := key.encode(binding, itemKey(items[len(items)-1]))
			next = &cursor
		}
		if items == nil {
			items = []T{}
		}
		reply(w, 200, struct {
			Items      []T     `json:"items"`
			NextCursor *string `json:"nextCursor"`
		}{Items: items, NextCursor: next})
	}
}

func parsePage(raw string, policy pagePolicy) (q core.PageQuery, cursor, code string) {
	if len(raw) > maxReadQuery {
		return q, "", "invalid_request"
	}
	params, err := url.ParseQuery(raw)
	if err != nil {
		return q, "", "invalid_request"
	}
	q.Limit, q.Status = defaultPageSize, policy.defaultStatus
	for name, values := range params {
		switch name {
		case "limit":
			limit, err := strconv.Atoi(values[0])
			if len(values) != 1 || err != nil || limit < 1 || limit > maxPageSize || strconv.Itoa(limit) != values[0] {
				return q, "", "invalid_request"
			}
			q.Limit = limit
		case "status":
			if len(values) != 1 || !slices.Contains(policy.statuses, values[0]) {
				return q, "", "invalid_request"
			}
			q.Status = values[0]
		case "cursor":
			if len(values) != 1 || values[0] == "" {
				return q, "", "invalid_cursor"
			}
			cursor = values[0]
		default:
			return q, "", "invalid_request"
		}
	}
	return q, cursor, ""
}

func exactRead[T any](load readDetail[T]) actorHandler {
	return func(w http.ResponseWriter, r *http.Request, a core.Actor) {
		if r.URL.RawQuery != "" {
			failure(w, 400, "invalid_request")
			return
		}
		v, err := load(r.Context(), a, r)
		if err != nil {
			storeError(w, err)
			return
		}
		reply(w, 200, v)
	}
}

package core

import (
	"context"
	"errors"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

const (
	projectA = "10000000-0000-4000-8000-000000000001"
	projectB = "10000000-0000-4000-8000-000000000002"
	clusterA = "20000000-0000-4000-8000-000000000001"
	clusterB = "20000000-0000-4000-8000-000000000002"
)

func TestProvisioningWithPostgres(t *testing.T) {
	apiDSN, workerDSN := os.Getenv("DBAAS_TEST_API_DSN"), os.Getenv("DBAAS_TEST_WORKER_DSN")
	if apiDSN == "" || workerDSN == "" {
		t.Skip("start disposable PostgreSQL with scripts/test-postgres.sh")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	api, err := pgxpool.New(ctx, apiDSN)
	if err != nil {
		t.Fatal(err)
	}
	defer api.Close()
	worker, err := pgxpool.New(ctx, workerDSN)
	if err != nil {
		t.Fatal(err)
	}
	defer worker.Close()
	a, w := Store{DB: api}, Store{DB: worker}
	if _, err = a.DB.Exec(ctx, `UPDATE dbaas.operations SET state='succeeded'`); err == nil {
		t.Fatal("API can update worker-owned operations")
	}
	if _, err = w.DB.Exec(ctx, `SELECT subject FROM dbaas.project_principals`); err == nil {
		t.Fatal("worker can read IAM membership")
	}
	alice, bob := Actor{"https://idp.example.invalid", "alice"}, Actor{"https://idp.example.invalid", "bob"}
	viewer := Actor{"https://idp.example.invalid", "viewer"}
	request := CreateRequest{Name: "original", Offering: "postgres@1"}
	op, err := a.Create(ctx, alice, projectA, "first", request)
	if err != nil {
		t.Fatal(err)
	}
	// Replays must work even when the reservation now consumes the last slot.
	for i := 0; i < 5; i++ {
		got, err := a.Create(ctx, alice, projectA, "first", request)
		if err != nil || got.ID != op.ID {
			t.Fatalf("replay: %#v %v", got, err)
		}
	}
	if _, err = a.Create(ctx, alice, projectA, "first", CreateRequest{Name: "different", Offering: "postgres@1"}); !errors.Is(err, ErrConflict) {
		t.Fatalf("different intent: %v", err)
	}
	if _, err = a.Create(ctx, viewer, projectA, "viewer", request); !errors.Is(err, ErrNotFound) {
		t.Fatalf("viewer mutation: %v", err)
	}
	if _, err = a.GetOperation(ctx, viewer, projectA, op.ID); err != nil {
		t.Fatalf("viewer read: %v", err)
	}
	if _, err = a.GetOperation(ctx, bob, projectA, op.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("cross tenant read: %v", err)
	}
	if _, err = a.GetOperation(ctx, bob, projectB, op.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("cross project id: %v", err)
	}
	if _, err = w.Claim(ctx, clusterB, 5*time.Second); !errors.Is(err, ErrNotFound) {
		t.Fatalf("foreign worker or empty queue: %v", err)
	}
	first, err := w.Claim(ctx, clusterA, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(1150 * time.Millisecond)
	second, err := w.Claim(ctx, clusterA, 5*time.Second)
	if err != nil || second.ID != first.ID || second.Fence == first.Fence {
		t.Fatalf("reclaim: %#v %v", second, err)
	}
	if err = w.Record(ctx, first, Observation{UID: "abc", Ready: true}); !errors.Is(err, ErrLeaseLost) {
		t.Fatalf("stale worker wrote: %v", err)
	}
	if err = w.Record(ctx, second, Observation{UID: "abc", Ready: true}); err != nil {
		t.Fatal(err)
	}
	if got, e := a.GetOperation(ctx, alice, projectA, op.ID); e != nil || got.State != "succeeded" {
		t.Fatalf("final state: %#v %v", got, e)
	}
	if _, err = a.Create(ctx, alice, projectA, "full", CreateRequest{Name: "another", Offering: "redis@1"}); !errors.Is(err, ErrQuota) {
		t.Fatalf("shared quota: %v", err)
	}

	// Race two distinct engines for the same last project/tenant reservation.
	var wg sync.WaitGroup
	results := make(chan error, 2)
	for _, r := range []CreateRequest{{"cache", "redis@1"}, {"database", "postgres@1"}} {
		wg.Add(1)
		go func(r CreateRequest) {
			defer wg.Done()
			_, err := a.Create(ctx, bob, projectB, r.Name, r)
			results <- err
		}(r)
	}
	wg.Wait()
	close(results)
	var ok, quota int
	for err := range results {
		switch {
		case err == nil:
			ok++
		case errors.Is(err, ErrQuota):
			quota++
		default:
			t.Fatal(err)
		}
	}
	if ok != 1 || quota != 1 {
		t.Fatalf("got %d successes and %d quota rejections", ok, quota)
	}
}

package main

import (
	"context"
	"fmt"
	"os"
	"time"

	"github.com/solution156/dbaas-control-plane/internal/catalogimport"
	"github.com/solution156/dbaas-control-plane/internal/platform"
)

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: catalog-import MANIFEST")
		os.Exit(2)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if err := run(ctx, os.Args[1]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(ctx context.Context, manifest string) error {
	db, err := platform.OpenDB(ctx)
	if err != nil {
		return err
	}
	defer db.Close()
	inserted, err := catalogimport.Import(ctx, db, manifest)
	if err != nil {
		return err
	}
	if inserted {
		fmt.Println("catalog revision imported")
	} else {
		fmt.Println("catalog revision already imported")
	}
	return nil
}

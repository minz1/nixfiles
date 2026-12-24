package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/fixtures"
)

var (
	errUsage   = errors.New("usage: labctl fixtures|idp|ntfy|approve|deny|freeze [flags] [argument]")
	errRefused = errors.New("refused")
	errEmpty   = errors.New("the file is empty")
)

type program struct {
	out io.Writer
	now func() time.Time
}

type command func(ctx context.Context, p program, args []string) error

func commands() map[string]command {
	return map[string]command{
		"fixtures": writeFixtures,
		"idp":      serveIDP,
		"ntfy":     serveNtfy,
		"approve":  approve,
		"deny":     deny,
		"freeze":   freeze,
	}
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	err := run(ctx, program{out: os.Stdout, now: time.Now}, os.Args[1:])
	stop()
	if err != nil {
		fmt.Fprintln(os.Stderr, "labctl:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, p program, args []string) error {
	if len(args) == 0 {
		return errUsage
	}
	chosen, ok := commands()[args[0]]
	if !ok {
		return errUsage
	}
	return chosen(ctx, p, args[1:])
}

func parse(flags *flag.FlagSet, args []string, arguments int) error {
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != arguments {
		return fmt.Errorf("%w: %s takes %d arguments, got %d", errUsage, flags.Name(), arguments, flags.NArg())
	}
	return nil
}

func readSecret(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	secret := strings.TrimSpace(string(data))
	if secret == "" {
		return "", fmt.Errorf("%s: %w", path, errEmpty)
	}
	return secret, nil
}

func writeFixtures(_ context.Context, _ program, args []string) error {
	flags := flag.NewFlagSet("fixtures", flag.ContinueOnError)
	if err := parse(flags, args, 1); err != nil {
		return err
	}
	return fixtures.Write(flags.Arg(0))
}

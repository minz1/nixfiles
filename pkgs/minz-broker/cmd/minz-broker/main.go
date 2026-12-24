package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"

	_ "modernc.org/sqlite"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/broker"
	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/systemd"
)

const privateUmask = 0o077

var version = "dev"

func main() {
	if err := command(os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func command(out io.Writer) error {
	configPath := flag.String("config", "", "path of the JSON configuration")
	checkOnly := flag.Bool("check-config", false, "check the configuration and exit")
	showDenied := flag.Bool("print-denied-hosts", false, "print the hosts that are never allowed as JSON and exit")
	showVersion := flag.Bool("version", false, "print the version and exit")
	flag.Parse()

	switch {
	case *showVersion:
		_, err := fmt.Fprintln(out, version)
		return err
	case *showDenied:
		return json.NewEncoder(out).Encode(broker.DeniedHosts())
	case *checkOnly:
		return broker.CheckConfig(*configPath)
	}

	log := broker.NewEventLog(out, time.Now)
	err := run(*configPath, log)
	if err != nil {
		log.Fatal(err)
	}
	return err
}

func run(configPath string, log *broker.EventLog) error {
	hangups := make(chan os.Signal, 1)
	signal.Notify(hangups, syscall.SIGHUP)
	defer signal.Stop(hangups)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	syscall.Umask(privateUmask)

	config, err := broker.LoadConfig(configPath)
	if err != nil {
		return err
	}
	listeners, err := systemd.Listeners(config.SocketNames())
	if err != nil {
		return err
	}
	if api, ok := listeners["api"]; ok {
		log.APIUnserved()
		if err = api.Close(); err != nil {
			return err
		}
	}
	b, err := broker.New(ctx, config, version, log, time.Now)
	if err != nil {
		return err
	}
	err = b.Serve(ctx, listeners["ui"], hangups, func() error { return systemd.Notify("READY=1") })
	return errors.Join(err, systemd.Notify("STOPPING=1"), b.Close())
}

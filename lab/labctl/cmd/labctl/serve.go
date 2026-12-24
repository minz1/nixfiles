package main

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"strings"
	"time"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/fixtures"
	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/idp"
	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/ntfy"
)

const (
	headerTimeout = 10 * time.Second
	stopTimeout   = 5 * time.Second
)

func serve(ctx context.Context, p program, address string, handler http.Handler) error {
	certificate, err := fixtures.ServicesCertificate()
	if err != nil {
		return err
	}
	var listening net.ListenConfig
	listener, err := listening.Listen(ctx, "tcp", address)
	if err != nil {
		return err
	}
	server := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: headerTimeout,
		TLSConfig:         &tls.Config{Certificates: []tls.Certificate{certificate}, MinVersion: tls.VersionTLS12},
	}
	stopped := make(chan error, 1)
	stop := context.AfterFunc(ctx, func() {
		grace, cancel := context.WithTimeout(context.WithoutCancel(ctx), stopTimeout)
		defer cancel()
		stopped <- server.Shutdown(grace)
	})
	if _, err = fmt.Fprintln(p.out, "listening on", listener.Addr()); err != nil {
		stop()
		return errors.Join(err, listener.Close())
	}
	err = server.ServeTLS(listener, "", "")
	if stop() {
		return err
	}
	if errors.Is(err, http.ErrServerClosed) {
		err = nil
	}
	return errors.Join(err, <-stopped)
}

func serveIDP(ctx context.Context, p program, args []string) error {
	flags := flag.NewFlagSet("idp", flag.ContinueOnError)
	listen := flags.String("listen", "10.10.0.3:443", "address to listen on")
	issuer := flags.String("issuer", "https://auth.minz1.com/application/o/broker/", "issuer URL")
	client := flags.String("client-id", "broker", "client ID")
	secretFile := flags.String("client-secret-file", "", "file with the client secret")
	redirect := flags.String("redirect-uri", "https://broker.minz1.com/auth/callback", "allowed redirect URI")
	subject := flags.String("subject", "lab-owner", "subject of every token")
	groups := flags.String("groups", "broker-approvers", "groups of every token, separated by commas")
	if err := parse(flags, args, 0); err != nil {
		return err
	}
	secret, err := readSecret(*secretFile)
	if err != nil {
		return err
	}
	key, err := fixtures.SigningKey()
	if err != nil {
		return err
	}
	server, err := idp.New(idp.Config{
		Issuer: *issuer, ClientID: *client, ClientSecret: secret, RedirectURI: *redirect,
		Subject: *subject, Groups: strings.Split(*groups, ","), Key: key, Now: p.now,
	})
	if err != nil {
		return err
	}
	return serve(ctx, p, *listen, server.Handler())
}

func serveNtfy(ctx context.Context, p program, args []string) error {
	flags := flag.NewFlagSet("ntfy", flag.ContinueOnError)
	listen := flags.String("listen", "10.10.0.6:443", "address to listen on")
	topic := flags.String("topic", "broker-approvals", "the only topic that can be written")
	username := flags.String("username", "broker", "user that may write")
	passwordFile := flags.String("password-file", "", "file with that user's password")
	if err := parse(flags, args, 0); err != nil {
		return err
	}
	password, err := readSecret(*passwordFile)
	if err != nil {
		return err
	}
	return serve(ctx, p, *listen, ntfy.New(*topic, *username, password, p.now).Handler())
}

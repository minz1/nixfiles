package broker

import (
	"context"
	"errors"
	"html/template"
	"log/slog"
	"net"
	"net/http"
	"os"
	"sync"
	"time"
)

const (
	sweepInterval     = 5 * time.Second
	shutdownLimit     = 10 * time.Second
	readHeaderTimeout = 5 * time.Second
	readTimeout       = 15 * time.Second
	writeTimeout      = 90 * time.Second
	idleTimeout       = 60 * time.Second
)

type Broker struct {
	config      Config
	version     string
	now         func() time.Time
	log         *EventLog
	store       *store
	passkeys    *passkeys
	identity    *identityProvider
	notifier    *notifier
	certificate *certificate
	actions     map[string]action
	pages       *template.Template
}

func New(
	ctx context.Context,
	config Config,
	version string,
	log *EventLog,
	now func() time.Time,
) (*Broker, error) {
	pages, err := parsePages()
	if err != nil {
		return nil, err
	}
	keys, err := newPasskeys(config.OIDC.Subject, config.Passkeys)
	if err != nil {
		return nil, err
	}
	identity, err := newIdentityProvider(config.OIDC)
	if err != nil {
		return nil, err
	}
	s, err := openStore(ctx, config.StateDir, log, now)
	if err != nil {
		return nil, err
	}
	if err = s.addCounters(ctx, keys.pinned); err != nil {
		return nil, errors.Join(err, s.db.Close())
	}
	b := &Broker{
		config:      config,
		version:     version,
		now:         now,
		log:         log,
		store:       s,
		passkeys:    keys,
		identity:    identity,
		notifier:    newNotifier(config.Ntfy, s),
		certificate: &certificate{config: config.TLS, now: now},
		actions:     builtinActions(),
		pages:       pages,
	}
	b.reloadCertificate()
	return b, nil
}

func (b *Broker) Close() error { return b.store.db.Close() }

func (b *Broker) Serve(ctx context.Context, ui net.Listener, hangups <-chan os.Signal, ready func() error) error {
	backgroundCtx, cancel := context.WithCancel(context.WithoutCancel(ctx))
	defer cancel()
	server := b.server()
	served := make(chan error, 1)
	var background sync.WaitGroup
	background.Go(func() { b.notifier.run(backgroundCtx) })
	background.Go(func() { b.every(backgroundCtx, sweepInterval, b.sweep) })
	background.Go(func() { b.every(backgroundCtx, b.config.heartbeat(), b.heartbeat) })
	background.Go(func() { b.reloadOn(backgroundCtx, hangups) })
	background.Go(func() { served <- server.ServeTLS(ui, "", "") })

	err := ready()
	if err == nil {
		select {
		case err = <-served:
		case <-ctx.Done():
		}
	}
	stopCtx, stop := context.WithTimeout(context.WithoutCancel(ctx), shutdownLimit)
	defer stop()
	if stopErr := server.Shutdown(stopCtx); stopErr != nil {
		err = errors.Join(err, stopErr, server.Close())
	}
	cancel()
	background.Wait()
	return err
}

func (b *Broker) server() *http.Server {
	return &http.Server{
		Handler:           b.uiHandler(),
		TLSConfig:         b.certificate.tlsConfig(),
		ReadHeaderTimeout: readHeaderTimeout,
		ReadTimeout:       readTimeout,
		WriteTimeout:      writeTimeout,
		IdleTimeout:       idleTimeout,
		MaxHeaderBytes:    maxBody,
		ErrorLog:          slog.NewLogLogger(serverLog{b.log}, slog.LevelError),
	}
}

func (b *Broker) every(ctx context.Context, interval time.Duration, fn func(context.Context) error) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		if err := fn(ctx); err != nil {
			b.log.emit(event{name: eventBackgroundFailed, detail: err.Error()}, nil)
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (b *Broker) sweep(ctx context.Context) error {
	return b.store.tx(ctx, func(ctx context.Context, t *txn) error { return t.expireDue(ctx) })
}

func (b *Broker) heartbeat(ctx context.Context) error {
	chain, err := b.store.head(context.WithoutCancel(ctx))
	if err != nil {
		return err
	}
	b.log.emit(event{name: eventHeartbeat, outcome: b.certificate.status()}, chain)
	return nil
}

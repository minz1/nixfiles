package broker

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"sync"
	"syscall"
	"testing"
	"testing/synctest"
	"time"
)

type pipeListener struct {
	conns  chan net.Conn
	closed chan struct{}
	close  func()
}

func newPipeListener() *pipeListener {
	closed := make(chan struct{})
	return &pipeListener{conns: make(chan net.Conn), closed: closed, close: sync.OnceFunc(func() { close(closed) })}
}

func (l *pipeListener) Accept() (net.Conn, error) {
	select {
	case conn := <-l.conns:
		return conn, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *pipeListener) Close() error { l.close(); return nil }

func (l *pipeListener) Addr() net.Addr { return &net.TCPAddr{} }

type bubble struct {
	*fixture

	listener *pipeListener
	hangups  chan os.Signal
	cancel   context.CancelFunc
	served   chan error
}

func inBubble(t *testing.T, check func(*bubble)) {
	t.Helper()
	f := newFixture(t, nil)
	if err := f.b.Close(); err != nil {
		t.Fatal(err)
	}
	outside := time.Now().Round(0)
	synctest.Test(t, func(t *testing.T) {
		f.t, f.logs = t, newSyncBuffer()
		f.offset.Store(int64(time.Until(outside)))
		f.start()
		b := &bubble{
			fixture: f, listener: newPipeListener(), hangups: make(chan os.Signal, 1), served: make(chan error, 1),
		}
		b.b.notifier.deliver = func(context.Context, request) error { return nil }
		t.Cleanup(func() {
			if err := f.b.Close(); err != nil {
				t.Error(err)
			}
		})
		check(b)
	})
	f.t = t
}

func (b *bubble) serve() {
	ctx, cancel := context.WithCancel(b.t.Context())
	b.cancel = cancel
	go func() { b.served <- b.b.Serve(ctx, b.listener, b.hangups, func() error { return nil }) }()
	synctest.Wait()
}

func (b *bubble) stop() {
	b.t.Helper()
	b.cancel()
	if err := <-b.served; err != nil {
		b.t.Errorf("serve: %v", err)
	}
}

func (b *bubble) mustCount(name eventName, want int) {
	b.t.Helper()
	if n := len(b.events(name)); n != want {
		b.t.Fatalf("%d %s events, want %d\n%s", n, name, want, b.logs.String())
	}
}

func TestHeartbeatTimer(t *testing.T) {
	t.Parallel()
	inBubble(t, func(b *bubble) {
		b.serve()
		b.mustCount(eventHeartbeat, 1)
		synctest.Sleep(defaultHeartbeat - time.Second)
		b.mustCount(eventHeartbeat, 1)
		synctest.Sleep(time.Second)
		b.mustCount(eventHeartbeat, 2)
		chain := hex.EncodeToString(must(b.b.store.head(b.t.Context())))
		if e := b.events(eventHeartbeat)[1]; e["outcome"] != "ok" || e["chain"] != chain {
			b.t.Fatalf("heartbeat: %v, chain %s", e, chain)
		}
		b.stop()
		synctest.Sleep(2 * defaultHeartbeat)
		b.mustCount(eventHeartbeat, 2)
	})
}

func TestSweepTimer(t *testing.T) {
	t.Parallel()
	inBubble(t, func(b *bubble) {
		b.serve()
		id := b.fresh().id
		synctest.Sleep(requestLifetime - sweepInterval)
		b.mustState(id, "pending")
		synctest.Sleep(2 * sweepInterval)
		b.mustState(id, "expired")
		if got := b.lastDetail(eventRequestExpired); got != "lifetime" {
			b.t.Fatalf("detail is %q", got)
		}
		b.stop()
	})
}

func TestFailingTimersKeepRunning(t *testing.T) {
	t.Parallel()
	inBubble(t, func(b *bubble) {
		if err := b.b.Close(); err != nil {
			b.t.Fatal(err)
		}
		b.serve()
		b.mustCount(eventBackgroundFailed, 2)
		synctest.Sleep(3 * sweepInterval)
		b.mustCount(eventBackgroundFailed, 5)
		if got := b.lastDetail(eventBackgroundFailed); got != "sql: database is closed" {
			b.t.Fatalf("detail is %q", got)
		}
		b.stop()
	})
}

func (b *bubble) details(name eventName) map[string]string {
	b.t.Helper()
	out := map[string]string{}
	for _, e := range b.events(name) {
		id, _ := e["request_id"].(string)
		out[id], _ = e["detail"].(string)
	}
	return out
}

func TestNotifierDrain(t *testing.T) {
	t.Parallel()
	inBubble(t, func(b *bubble) {
		b.b.notifier.deliver = func(ctx context.Context, _ request) error {
			<-ctx.Done()
			return ctx.Err()
		}
		b.serve()
		for i := range 1 + notifyQueue {
			b.b.notifier.enqueue(request{id: strconv.Itoa(i), targets: "[]"})
			synctest.Wait()
		}
		b.mustCount(eventNotifyFailed, 0)
		b.stop()
		b.mustCount(eventNotifyFailed, 1+notifyQueue)
		for id, got := range b.details(eventNotifyFailed) {
			if want := map[bool]error{true: context.Canceled, false: errStopping}[id == "0"]; got != want.Error() {
				b.t.Errorf("message %s: %q, want %v", id, got, want)
			}
		}
		if n := len(b.b.notifier.queue); n != 0 {
			b.t.Fatalf("%d messages are left", n)
		}
	})
}

func TestNotifierOutlivesTheServer(t *testing.T) {
	t.Parallel()
	inBubble(t, func(b *bubble) {
		delivered := make(chan string, 1)
		b.b.notifier.deliver = func(ctx context.Context, r request) error {
			delivered <- r.id
			return ctx.Err()
		}
		b.serve()
		ours, theirs := net.Pipe()
		b.listener.conns <- theirs
		synctest.Wait()
		b.cancel()
		synctest.Sleep(time.Second)
		if len(b.served) != 0 {
			b.t.Fatal("stopped with an open connection")
		}
		id := b.fresh().id
		if got := <-delivered; got != id {
			b.t.Fatalf("delivered %q", got)
		}
		if err := ours.Close(); err != nil {
			b.t.Fatal(err)
		}
		b.stop()
		if n := b.count("SELECT notified FROM requests WHERE id = ?", id); n != 1 {
			b.t.Fatalf("notified is %d", n)
		}
		b.mustCount(eventNotifyFailed, 0)
	})
}

func TestReloadEndsWithServe(t *testing.T) {
	t.Parallel()
	inBubble(t, func(b *bubble) {
		b.serve()
		b.mustCount(eventCertificateLoaded, 1)
		b.hangups <- syscall.SIGHUP
		synctest.Wait()
		b.mustCount(eventCertificateLoaded, 2)
		b.stop()
		b.hangups <- syscall.SIGHUP
		synctest.Wait()
		if len(b.hangups) != 1 {
			b.t.Fatal("something still reads the signals")
		}
		b.mustCount(eventCertificateLoaded, 2)
	})
}

func TestReadyFailureStopsServe(t *testing.T) {
	t.Parallel()
	inBubble(t, func(b *bubble) {
		err := b.b.Serve(b.t.Context(), b.listener, b.hangups, func() error { return errDisk })
		if !errors.Is(err, errDisk) {
			b.t.Fatalf("got %v", err)
		}
	})
}

func TestStalledClientDoesNotHoldTheShutdown(t *testing.T) {
	t.Parallel()
	inBubble(t, func(b *bubble) {
		b.serve()
		ours, theirs := net.Pipe()
		b.listener.conns <- theirs
		roots := x509.NewCertPool()
		roots.AddCert(b.ca.cert)
		client := tls.Client(ours, &tls.Config{RootCAs: roots, ServerName: Host, Time: b.now})
		_, err := fmt.Fprintf(client, "GET /healthz HTTP/1.1\r\nHost: %s\r\nContent-Length: 9\r\n\r\n", Host)
		if err != nil {
			b.t.Fatal(err)
		}
		var reading sync.WaitGroup
		reading.Go(func() { io.Copy(io.Discard, client) })
		synctest.Wait()
		begin := time.Now()
		b.cancel()
		if err = <-b.served; !errors.Is(err, context.DeadlineExceeded) {
			b.t.Fatalf("got %v", err)
		}
		if took := time.Since(begin); took != shutdownLimit {
			b.t.Fatalf("the shutdown took %v", took)
		}
		reading.Wait()
		if err = ours.Close(); err != nil {
			b.t.Fatal(err)
		}
		synctest.Sleep(time.Second)
	})
}

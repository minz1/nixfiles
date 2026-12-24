package broker

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"
)

const notifyQueue = 16

var (
	errQueueFull = errors.New("the notification queue is full")
	errStopping  = errors.New("the broker is stopping")
)

type notifier struct {
	config  NtfyConfig
	store   *store
	queue   chan request
	deliver func(context.Context, request) error
}

func newNotifier(c NtfyConfig, s *store) *notifier {
	n := &notifier{config: c, store: s, queue: make(chan request, notifyQueue)}
	n.deliver = n.send
	return n
}

func (n *notifier) enqueue(r request) {
	select {
	case n.queue <- r:
	default:
		n.failed(r, errQueueFull)
	}
}

func (n *notifier) failed(r request, reason error) {
	e := r.event(eventNotifyFailed)
	e.detail = reason.Error()
	n.store.log.emit(e, nil)
}

func (n *notifier) run(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			n.drain()
			return
		case r := <-n.queue:
			if err := n.handle(ctx, r); err != nil {
				n.failed(r, err)
			}
		}
	}
}

func (n *notifier) drain() {
	for {
		select {
		case r := <-n.queue:
			n.failed(r, errStopping)
		default:
			return
		}
	}
}

func (n *notifier) handle(ctx context.Context, r request) error {
	if ctx.Err() != nil {
		return errStopping
	}
	if err := n.deliver(ctx, r); err != nil {
		return err
	}
	return n.store.tx(ctx, func(ctx context.Context, t *txn) error {
		return t.one(ctx, "UPDATE requests SET notified = 1 WHERE id = ?", r.id)
	})
}

func (n *notifier) message(r request) ([]byte, error) {
	hosts, err := r.hosts()
	if err != nil {
		return nil, err
	}
	target := strings.Join(hosts, ", ")
	if target == "" {
		target = "no host"
	}
	link := Origin + "/r/" + r.id
	expires := time.Unix(r.expires, 0).UTC().Format("15:04:05 UTC")
	return json.Marshal(map[string]string{
		"topic":   n.config.Topic,
		"title":   "Approval requested",
		"message": fmt.Sprintf("%s asks for %s on %s.\nExpires %s.\n%s", r.requester, r.action, target, expires, link),
		"click":   link,
	})
}

func (n *notifier) send(ctx context.Context, r request) error {
	password, err := readSecret(n.config.PasswordFile)
	if err != nil {
		return err
	}
	client, err := pinnedClient(n.config.CAFile)
	if err != nil {
		return err
	}
	defer client.CloseIdleConnections()
	body, err := n.message(r)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, n.config.URL, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", mediaJSON)
	req.SetBasicAuth(n.config.Username, password)
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("ntfy answered %d", resp.StatusCode)
	}
	return nil
}

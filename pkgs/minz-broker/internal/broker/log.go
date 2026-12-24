package broker

import (
	"context"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"sync"
	"time"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

const keyAction = "action"

type eventName string

const (
	eventStarted             eventName = "started"
	eventStartFailed         eventName = "start_failed"
	eventAPIListenerClosed   eventName = "api_listener_closed"
	eventHeartbeat           eventName = "heartbeat"
	eventBackgroundFailed    eventName = "background_failed"
	eventLogFailed           eventName = "log_failed"
	eventCertificateLoaded   eventName = "certificate_loaded"
	eventCertificateRejected eventName = "certificate_rejected"
	eventHTTPError           eventName = "http_error"
	eventHTTPRefused         eventName = "http_refused"
	eventInternalError       eventName = "internal_error"
	eventLoginFailed         eventName = "login_failed"
	eventSessionCreated      eventName = "session_created"
	eventSessionEnded        eventName = "session_ended"
	eventPasskeyFailed       eventName = "passkey_failed"
	eventPasskeyPrinted      eventName = "passkey_printed"
	eventNotifyFailed        eventName = "notify_failed"
	eventDeniedTier          eventName = "denied_tier"
	eventRequestCreated      eventName = "request_created"
	eventRequestApproved     eventName = "request_approved"
	eventRequestDenied       eventName = "request_denied"
	eventRequestExpired      eventName = "request_expired"
	eventRequestFrozen       eventName = "request_frozen"
	eventExecutionRefused    eventName = "execution_refused"
	eventRequestExecuted     eventName = "request_executed"
	eventRequestFinished     eventName = "request_finished"
	eventAgentFrozen         eventName = "agent_frozen"
	eventAgentUnfrozen       eventName = "agent_unfrozen"
)

type event struct {
	name            eventName
	failed          eventName
	requestID       string
	requester       string
	action          string
	host            string
	digest          []byte
	source          string
	credentialLabel string
	outcome         string
	detail          string
}

func (e event) fields() map[string]any {
	out := map[string]any{"event": string(e.name)}
	for key, value := range map[string]string{
		"failed_event":     string(e.failed),
		"request_id":       e.requestID,
		"requester":        e.requester,
		keyAction:          e.action,
		"host":             e.host,
		"digest":           hex.EncodeToString(e.digest),
		"source":           e.source,
		"credential_label": e.credentialLabel,
		"outcome":          e.outcome,
		"detail":           e.detail,
	} {
		if value != "" {
			out[key] = strings.ToValidUTF8(value, "?")
		}
	}
	return out
}

type lostEvents struct {
	count  int
	last   eventName
	reason error
}

type EventLog struct {
	out io.Writer
	now func() time.Time

	mu   sync.Mutex
	lost lostEvents
	torn bool
}

func NewEventLog(out io.Writer, now func() time.Time) *EventLog {
	return &EventLog{out: out, now: now}
}

func (l *EventLog) emit(e event, chain []byte) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.reportLost()
	if err := l.write(e, chain); err != nil {
		l.lost = lostEvents{count: l.lost.count + 1, last: e.name, reason: err}
		l.reportLost()
	}
}

func (l *EventLog) reportLost() {
	if l.lost.count == 0 {
		return
	}
	detail := fmt.Sprintf("%d lost: %v", l.lost.count, l.lost.reason)
	if l.write(event{name: eventLogFailed, failed: l.lost.last, detail: detail}, nil) == nil {
		l.lost = lostEvents{}
	}
}

func (l *EventLog) write(e event, chain []byte) error {
	fields := e.fields()
	fields["time"] = l.now().UTC().Format(time.RFC3339Nano)
	if len(chain) > 0 {
		fields["chain"] = hex.EncodeToString(chain)
	}
	line, err := canon.Marshal(fields)
	if err != nil {
		return err
	}
	if l.torn {
		line = append([]byte{'\n'}, line...)
	}
	n, err := l.out.Write(append(line, '\n'))
	if err != nil {
		l.torn = l.torn || n > 0
		return err
	}
	l.torn = false
	return nil
}

func (l *EventLog) Fatal(err error) {
	l.emit(event{name: eventStartFailed, detail: err.Error()}, nil)
}

func (l *EventLog) APIUnserved() {
	l.emit(event{name: eventAPIListenerClosed, detail: "this build has no agent API"}, nil)
}

type serverLog struct{ log *EventLog }

func (s serverLog) Enabled(context.Context, slog.Level) bool { return true }

func (s serverLog) Handle(_ context.Context, r slog.Record) error {
	s.log.emit(event{name: eventHTTPError, detail: strings.TrimSpace(r.Message)}, nil)
	return nil
}

func (s serverLog) WithAttrs([]slog.Attr) slog.Handler { return s }

func (s serverLog) WithGroup(string) slog.Handler { return s }

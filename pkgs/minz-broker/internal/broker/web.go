package broker

import (
	"bytes"
	"context"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

const (
	contentPolicy = "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; " +
		"form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
	mediaJSON     = "application/json"
	mediaForm     = "application/x-www-form-urlencoded"
	internalError = "internal error"
	titleRefused  = "Refused"
	pageMessage   = "message"
)

//go:embed web
var webFiles embed.FS

var errBody = errors.New("invalid body")

type requestView struct {
	ID, Requester, Action, Summary, Reason string
	State, Outcome, Digest, Credential     string
	Hosts                                  []string
	Created, Expires                       int64
	Intact, Pending, CanApprove            bool
}

type agentView struct {
	ID, Digest string
	FrozenAt   int64
	Frozen     bool
}

type pageData struct {
	Title, CSRF, Message string
	Open, History        []requestView
	Agents               []agentView
	Passkeys             []PasskeyConfig
	Request              requestView
}

type sessionHandler func(http.ResponseWriter, *http.Request, session)

type apiHandler func(*http.Request, session) (any, error)

func parsePages() (*template.Template, error) {
	return template.New("").Funcs(template.FuncMap{
		"stamp": func(unix int64) string { return time.Unix(unix, 0).UTC().Format(time.RFC3339) },
		"human": func(unix int64) string { return time.Unix(unix, 0).UTC().Format("2006-01-02 15:04:05 UTC") },
	}).ParseFS(webFiles, "web/*.html")
}

func (b *Broker) uiHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		b.respond(w, http.StatusOK, "text/plain; charset=utf-8", []byte(b.version+"\n"))
	})
	mux.HandleFunc("GET /static/app.js", b.static("web/app.js", "text/javascript; charset=utf-8"))
	mux.HandleFunc("GET /static/app.css", b.static("web/app.css", "text/css; charset=utf-8"))
	mux.HandleFunc("GET /auth/login", b.handleLogin)
	mux.HandleFunc("GET /auth/callback", b.handleCallback)
	mux.HandleFunc("POST /auth/logout", b.form(b.handleLogout))
	mux.HandleFunc("GET /{$}", b.page(b.handleHome))
	mux.HandleFunc("GET /r/{id}", b.page(b.handleRequest))
	mux.HandleFunc("GET /enroll", b.page(b.handleEnrolPage))
	mux.HandleFunc("POST /requests/noop", b.form(b.handleCreate))
	mux.HandleFunc("POST /r/{id}/deny", b.form(b.handleDeny))
	mux.HandleFunc("POST /agents/{id}/freeze", b.form(b.handleFreeze))
	mux.HandleFunc("POST /r/{id}/options", b.api(b.options(decisionApprove)))
	mux.HandleFunc("POST /agents/{id}/unfreeze/options", b.api(b.options(decisionUnfreeze)))
	mux.HandleFunc("POST /r/{id}/approve", b.api(finish(b.approve)))
	mux.HandleFunc("POST /agents/{id}/unfreeze", b.api(finish(b.unfreeze)))
	mux.HandleFunc("POST /enroll/options", b.api(b.handleEnrolOptions))
	mux.HandleFunc("POST /enroll", b.api(b.handleEnrol))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Content-Security-Policy", contentPolicy)
		h.Set("Strict-Transport-Security", "max-age=63072000")
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("X-Frame-Options", "DENY")
		h.Set("Referrer-Policy", "same-origin")
		h.Set("Cross-Origin-Opener-Policy", "same-origin")
		h.Set("Cross-Origin-Resource-Policy", "same-origin")
		h.Set("Cache-Control", "no-store")
		if r.Host != Host && r.Host != Host+":443" {
			http.Error(w, "unknown host", http.StatusMisdirectedRequest)
			return
		}
		r.Body = http.MaxBytesReader(w, r.Body, maxBody)
		mux.ServeHTTP(w, r)
	})
}

func (b *Broker) respond(w http.ResponseWriter, code int, contentType string, body []byte) {
	w.Header().Set("Content-Type", contentType)
	w.WriteHeader(code)
	if _, err := w.Write(body); err != nil {
		b.log.emit(event{name: eventHTTPError, detail: "response: " + err.Error()}, nil)
	}
}

func (b *Broker) static(name, contentType string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		body, err := webFiles.ReadFile(name)
		if err != nil {
			b.fail(w, r, err)
			return
		}
		b.respond(w, http.StatusOK, contentType, body)
	}
}

func source(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func cookieValue(r *http.Request, name string) string {
	c, err := r.Cookie(name)
	if err != nil {
		return ""
	}
	return c.Value
}

func setCookie(w http.ResponseWriter, name, value string, age time.Duration) {
	c := &http.Cookie{
		Name: name, Value: value, Path: "/",
		MaxAge: int(age / time.Second), Secure: true, HttpOnly: true, SameSite: http.SameSiteLaxMode,
	}
	if value == "" {
		c.MaxAge = -1
	}
	http.SetCookie(w, c)
}

func status(err error) int {
	if _, tooLarge := errors.AsType[*http.MaxBytesError](err); tooLarge {
		return http.StatusRequestEntityTooLarge
	}
	switch {
	case errors.Is(err, errNotFound):
		return http.StatusNotFound
	case errors.Is(err, errReason), errors.Is(err, errBody):
		return http.StatusBadRequest
	case errors.Is(err, errNoSession):
		return http.StatusUnauthorized
	case errors.Is(err, errNotPending), errors.Is(err, errOpen), errors.Is(err, errFrozen), errors.Is(err, errStale),
		errors.Is(err, errNotFrozen), errors.Is(err, errNoPasskey), errors.Is(err, errConflict):
		return http.StatusConflict
	case errors.Is(err, errAssertion), errors.Is(err, errCeremony), errors.Is(err, errCounter),
		errors.Is(err, errAltered), errors.Is(err, errDenied), errors.Is(err, errSignIn):
		return http.StatusForbidden
	case errors.Is(err, errBusy):
		return http.StatusServiceUnavailable
	}
	return http.StatusInternalServerError
}

func (b *Broker) explain(r *http.Request, err error) (int, string) {
	code := status(err)
	if code != http.StatusInternalServerError {
		return code, err.Error()
	}
	b.log.emit(event{
		name: eventInternalError, source: source(r), detail: r.Method + " " + r.URL.Path + ": " + err.Error(),
	}, nil)
	return code, internalError
}

func (b *Broker) render(w http.ResponseWriter, code int, name string, data pageData) {
	var out bytes.Buffer
	if err := b.pages.ExecuteTemplate(&out, name, data); err != nil {
		b.log.emit(event{name: eventInternalError, detail: err.Error()}, nil)
		http.Error(w, internalError, http.StatusInternalServerError)
		return
	}
	b.respond(w, code, "text/html; charset=utf-8", out.Bytes())
}

func (b *Broker) fail(w http.ResponseWriter, r *http.Request, err error) {
	code, message := b.explain(r, err)
	b.render(w, code, pageMessage, pageData{Title: titleRefused, Message: message})
}

func (b *Broker) writeJSON(w http.ResponseWriter, code int, v any) {
	body, err := json.Marshal(v)
	if err != nil {
		b.log.emit(event{name: eventInternalError, detail: err.Error()}, nil)
		http.Error(w, internalError, http.StatusInternalServerError)
		return
	}
	b.respond(w, code, mediaJSON, append(body, '\n'))
}

func (b *Broker) page(next sessionHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		s, err := b.findSession(r.Context(), cookieValue(r, sessionCookie))
		if errors.Is(err, errNoSession) {
			http.Redirect(w, r, "/auth/login?return="+url.QueryEscape(r.URL.Path), http.StatusSeeOther)
			return
		}
		if err != nil {
			b.fail(w, r, err)
			return
		}
		next(w, r, s)
	}
}

type refusal struct {
	code   int
	detail string
}

func (b *Broker) guard(r *http.Request, mediaType string, csrf func() string) (session, *refusal) {
	if r.Header.Get("Origin") != Origin || r.Header.Get("Sec-Fetch-Site") != "same-origin" {
		return session{}, &refusal{http.StatusForbidden, "not a same-origin request"}
	}
	got, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || got != mediaType {
		return session{}, &refusal{http.StatusUnsupportedMediaType, "wrong content type"}
	}
	s, err := b.findSession(r.Context(), cookieValue(r, sessionCookie))
	if errors.Is(err, errNoSession) {
		return session{}, &refusal{http.StatusUnauthorized, "the session has ended, sign in again"}
	}
	if err != nil {
		code, detail := b.explain(r, err)
		return session{}, &refusal{code, detail}
	}
	if !s.checkCSRF(csrf()) {
		return session{}, &refusal{http.StatusForbidden, "wrong CSRF value"}
	}
	return s, nil
}

func (b *Broker) logRefusal(r *http.Request, refused *refusal) {
	b.log.emit(event{name: eventHTTPRefused, source: source(r), detail: r.URL.Path + ": " + refused.detail}, nil)
}

func (b *Broker) form(next sessionHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		s, refused := b.guard(r, mediaForm, func() string { return r.PostFormValue("csrf") })
		if refused != nil {
			b.logRefusal(r, refused)
			b.render(w, refused.code, pageMessage, pageData{Title: titleRefused, Message: refused.detail})
			return
		}
		next(w, r, s)
	}
}

func (b *Broker) api(next apiHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		s, refused := b.guard(r, mediaJSON, func() string { return r.Header.Get("X-Csrf-Token") })
		if refused != nil {
			b.logRefusal(r, refused)
			b.writeJSON(w, refused.code, map[string]string{"error": refused.detail})
			return
		}
		out, err := next(r, s)
		if err != nil {
			code, message := b.explain(r, err)
			b.writeJSON(w, code, map[string]string{"error": message})
			return
		}
		b.writeJSON(w, http.StatusOK, out)
	}
}

func readStrict(r *http.Request, into any) error {
	data, err := io.ReadAll(r.Body)
	if err != nil {
		return err
	}
	if err = canon.Unmarshal(data, into); err != nil {
		return fmt.Errorf("%w: %w", errBody, err)
	}
	return nil
}

func (b *Broker) handleLogin(w http.ResponseWriter, r *http.Request) {
	start, err := b.beginLogin(r.Context(), r.URL.Query().Get("return"))
	if err != nil {
		b.log.emit(event{name: eventLoginFailed, source: source(r), detail: err.Error()}, nil)
		b.render(w, http.StatusServiceUnavailable, pageMessage, pageData{
			Title: "Sign-in unavailable", Message: "Authentik did not answer. Try again in a moment.",
		})
		return
	}
	setCookie(w, loginCookie, start.cookie, loginLifetime)
	http.Redirect(w, r, start.location, http.StatusSeeOther)
}

func (b *Broker) handleCallback(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	setCookie(w, loginCookie, "", 0)
	result, err := b.finishLogin(r.Context(), loginReply{
		state: q.Get("state"), cookie: cookieValue(r, loginCookie), code: q.Get("code"),
		previous: cookieValue(r, sessionCookie), source: source(r),
	})
	if err != nil {
		b.log.emit(event{name: eventLoginFailed, source: source(r), detail: err.Error()}, nil)
		b.render(w, http.StatusForbidden, pageMessage, pageData{
			Title: "Sign-in failed", Message: "This sign-in was refused. Start again.",
		})
		return
	}
	setCookie(w, sessionCookie, result.token, sessionLifetime)
	http.Redirect(w, r, result.back, http.StatusSeeOther)
}

func (b *Broker) handleLogout(w http.ResponseWriter, r *http.Request, s session) {
	if err := b.endSession(r.Context(), s, source(r)); err != nil {
		b.fail(w, r, err)
		return
	}
	setCookie(w, sessionCookie, "", 0)
	b.render(w, http.StatusOK, pageMessage, pageData{Title: "Signed out", Message: "The session has ended."})
}

func (b *Broker) view(r request) requestView {
	v := requestView{
		ID: r.id, Requester: r.requester, Action: r.action, Reason: r.reason,
		State: string(r.phase.state), Outcome: string(r.phase.outcome), Digest: hex.EncodeToString(r.digest),
		Created: r.created, Expires: r.expires,
		Intact:  r.verify(b.actions) == nil,
		Pending: r.phase.state == statePending && r.expires > b.now().Unix(),
	}
	if hosts, err := r.hosts(); err == nil {
		v.Hosts = hosts
	}
	if review, err := canonicalObject(r.review); err == nil {
		v.Summary, _ = review["summary"].(string)
	}
	for _, k := range b.passkeys.pinned {
		if r.credentialID.Valid && k.CredentialID == r.credentialID.String {
			v.Credential = k.Label
		}
	}
	v.CanApprove = v.Pending && v.Intact && len(b.passkeys.pinned) > 0
	return v
}

func agentViews(found []agent) ([]agentView, error) {
	views := make([]agentView, len(found))
	for i, a := range found {
		digest, err := a.digest()
		if err != nil {
			return nil, err
		}
		views[i] = agentView{
			ID: a.id, Digest: hex.EncodeToString(digest), Frozen: a.frozenAt.Valid, FrozenAt: a.frozenAt.Int64,
		}
	}
	return views, nil
}

func (b *Broker) handleHome(w http.ResponseWriter, r *http.Request, s session) {
	data := pageData{Title: "Requests", CSRF: s.csrf, Passkeys: b.config.Passkeys}
	var recent []request
	err := b.store.decide(r.Context(), func(ctx context.Context, t *txn) error {
		var err error
		if recent, err = t.requests(
			ctx,
			selectRequests+"ORDER BY created_at DESC, id LIMIT ?",
			historyLength,
		); err != nil {
			return err
		}
		agents, err := t.agents(ctx)
		if err != nil {
			return err
		}
		data.Agents, err = agentViews(agents)
		return err
	})
	if err != nil {
		b.fail(w, r, err)
		return
	}
	for _, found := range recent {
		if v := b.view(found); v.Pending {
			data.Open = append(data.Open, v)
		} else {
			data.History = append(data.History, v)
		}
	}
	b.render(w, http.StatusOK, "home", data)
}

func (b *Broker) handleRequest(w http.ResponseWriter, r *http.Request, s session) {
	var found request
	err := b.store.decide(r.Context(), func(ctx context.Context, t *txn) error {
		var err error
		found, err = t.request(ctx, r.PathValue("id"))
		return err
	})
	if err != nil {
		b.fail(w, r, err)
		return
	}
	b.render(w, http.StatusOK, "request", pageData{
		Title: found.action, CSRF: s.csrf, Request: b.view(found), Passkeys: b.config.Passkeys,
	})
}

func (b *Broker) handleCreate(w http.ResponseWriter, r *http.Request, _ session) {
	reason := strings.TrimSpace(r.PostFormValue("reason"))
	made, err := b.createRequest(r.Context(), ownerID, "noop", reason, source(r))
	if err != nil {
		b.fail(w, r, err)
		return
	}
	http.Redirect(w, r, "/r/"+made.id, http.StatusSeeOther)
}

func (b *Broker) handleDeny(w http.ResponseWriter, r *http.Request, _ session) {
	denied, err := b.deny(r.Context(), r.PathValue("id"), source(r))
	if err != nil {
		b.fail(w, r, err)
		return
	}
	http.Redirect(w, r, "/r/"+denied.id, http.StatusSeeOther)
}

func (b *Broker) handleFreeze(w http.ResponseWriter, r *http.Request, _ session) {
	if err := b.freeze(r.Context(), r.PathValue("id"), source(r)); err != nil {
		b.fail(w, r, err)
		return
	}
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

type optionsBody struct {
	Digest string `json:"digest"`
}

type finishBody struct {
	Ceremony   string        `json:"ceremony"`
	Credential assertionBody `json:"credential"`
}

type enrolBody struct {
	Ceremony   string           `json:"ceremony"`
	Label      string           `json:"label"`
	Credential registrationBody `json:"credential"`
}

type ceremonyReply struct {
	Ceremony  string `json:"ceremony"`
	PublicKey any    `json:"public_key"`
}

func (b *Broker) options(kind decision) apiHandler {
	return func(r *http.Request, s session) (any, error) {
		var body optionsBody
		if err := readStrict(r, &body); err != nil {
			return nil, err
		}
		shown, err := hex.DecodeString(body.Digest)
		if err != nil {
			return nil, errStale
		}
		id, challenge, err := b.beginCeremony(r.Context(), s, kind, r.PathValue("id"), shown)
		if err != nil {
			return nil, err
		}
		options, err := b.passkeys.assertionOptions(challenge)
		return ceremonyReply{id, options}, err
	}
}

func finish(apply func(context.Context, response, assertionBody) error) apiHandler {
	return func(r *http.Request, s session) (any, error) {
		var body finishBody
		if err := readStrict(r, &body); err != nil {
			return nil, err
		}
		answer := response{session: s, ref: r.PathValue("id"), ceremonyID: body.Ceremony, source: source(r)}
		if err := apply(r.Context(), answer, body.Credential); err != nil {
			return nil, err
		}
		return map[string]string{"status": "ok"}, nil
	}
}

func (b *Broker) handleEnrolPage(w http.ResponseWriter, _ *http.Request, s session) {
	b.render(w, http.StatusOK, "enroll", pageData{Title: "Passkeys", CSRF: s.csrf, Passkeys: b.config.Passkeys})
}

func (b *Broker) handleEnrolOptions(r *http.Request, s session) (any, error) {
	if err := readStrict(r, &struct{}{}); err != nil {
		return nil, err
	}
	id, challenge, err := b.beginCeremony(r.Context(), s, decisionRegister, s.subject, nil)
	if err != nil {
		return nil, err
	}
	options, err := b.passkeys.registrationOptions(challenge)
	return ceremonyReply{id, options}, err
}

func (b *Broker) handleEnrol(r *http.Request, s session) (any, error) {
	var body enrolBody
	if err := readStrict(r, &body); err != nil {
		return nil, err
	}
	answer := response{session: s, ceremonyID: body.Ceremony, source: source(r)}
	entry, err := b.enrol(r.Context(), answer, body.Label, body.Credential)
	if err != nil {
		return nil, err
	}
	return map[string]any{"entry": entry}, nil
}

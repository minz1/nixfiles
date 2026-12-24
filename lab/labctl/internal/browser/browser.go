package browser

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"net"
	"net/http"
	"net/http/cookiejar"
	"net/netip"
	"net/url"
	"regexp"
	"strings"
	"time"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/authenticator"
)

const (
	timeout = 30 * time.Second
	maxPage = 1 << 20

	mediaForm = "application/x-www-form-urlencoded"
	mediaJSON = "application/json"
)

var errPage = errors.New("unexpected page")

type Config struct {
	Origin  string
	Roots   *x509.CertPool
	Source  netip.Addr
	Resolve map[string]string
	Now     func() time.Time
}

type Browser struct {
	config Config
	client *http.Client
	csrf   string
}

type Result struct {
	ID     string `json:"id"`
	Status int    `json:"status"`
	Error  string `json:"error,omitempty"`
}

func (r Result) Refused() bool { return r.Status >= http.StatusBadRequest }

type answer struct {
	status int
	path   string
	body   string
}

func New(c Config) (*Browser, error) {
	jar, err := cookiejar.New(nil)
	if err != nil {
		return nil, err
	}
	dialer := &net.Dialer{Timeout: timeout}
	if c.Source.IsValid() {
		dialer.LocalAddr = net.TCPAddrFromAddrPort(netip.AddrPortFrom(c.Source, 0))
	}
	return &Browser{config: c, client: &http.Client{
		Jar:     jar,
		Timeout: timeout,
		Transport: &http.Transport{
			ForceAttemptHTTP2: true,
			TLSClientConfig:   &tls.Config{RootCAs: c.Roots, MinVersion: tls.VersionTLS12},
			DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
				if other, ok := c.Resolve[address]; ok {
					address = other
				}
				return dialer.DialContext(ctx, network, address)
			},
		},
	}}, nil
}

func (b *Browser) send(r *http.Request) (answer, error) {
	response, err := b.client.Do(r)
	if err != nil {
		return answer{}, err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(io.LimitReader(response.Body, maxPage))
	if err != nil {
		return answer{}, err
	}
	return answer{status: response.StatusCode, path: response.Request.URL.Path, body: string(body)}, nil
}

func (b *Browser) get(ctx context.Context, path string) (answer, error) {
	r, err := http.NewRequestWithContext(ctx, http.MethodGet, b.config.Origin+path, http.NoBody)
	if err != nil {
		return answer{}, err
	}
	return b.send(r)
}

func (b *Browser) post(ctx context.Context, path, mediaType string, body []byte) (answer, error) {
	r, err := http.NewRequestWithContext(ctx, http.MethodPost, b.config.Origin+path, bytes.NewReader(body))
	if err != nil {
		return answer{}, err
	}
	r.Header.Set("Content-Type", mediaType)
	r.Header.Set("Origin", b.config.Origin)
	r.Header.Set("Sec-Fetch-Site", "same-origin")
	r.Header.Set("X-Csrf-Token", b.csrf)
	return b.send(r)
}

func (b *Browser) form(ctx context.Context, path string, values url.Values) (answer, error) {
	values.Set("csrf", b.csrf)
	return b.post(ctx, path, mediaForm, []byte(values.Encode()))
}

func (b *Browser) json(ctx context.Context, path string, body any) (answer, error) {
	encoded, err := json.Marshal(body)
	if err != nil {
		return answer{}, err
	}
	return b.post(ctx, path, mediaJSON, encoded)
}

func find(pattern, body string) string {
	match := regexp.MustCompile(pattern).FindStringSubmatch(body)
	if match == nil {
		return ""
	}
	return html.UnescapeString(match[1])
}

func (a answer) message() string {
	var reply struct {
		Error string `json:"error"`
	}
	if json.Unmarshal([]byte(a.body), &reply) == nil && reply.Error != "" {
		return reply.Error
	}
	if text := find(`(?s)<section>\s*<p>([^<]*)</p>`, a.body); text != "" {
		return text
	}
	return http.StatusText(a.status)
}

func (a answer) result(id string) Result {
	r := Result{ID: id, Status: a.status}
	if r.Refused() {
		r.Error = a.message()
	}
	return r
}

func (b *Browser) SignIn(ctx context.Context) (Result, error) {
	page, err := b.get(ctx, "/")
	if err != nil {
		return Result{}, err
	}
	if page.status != http.StatusOK {
		return page.result(""), nil
	}
	if b.csrf = find(`<meta name="csrf" content="([^"]+)">`, page.body); b.csrf == "" {
		return Result{}, fmt.Errorf("%w: no CSRF value on %s", errPage, page.path)
	}
	return page.result(""), nil
}

func (b *Browser) Create(ctx context.Context, reason string) (Result, error) {
	page, err := b.form(ctx, "/requests/noop", url.Values{"reason": {reason}})
	if err != nil {
		return Result{}, err
	}
	id, found := strings.CutPrefix(page.path, "/r/")
	if page.status == http.StatusOK && !found {
		return Result{}, fmt.Errorf("%w: a new request led to %s", errPage, page.path)
	}
	if !found {
		id = ""
	}
	return page.result(id), nil
}

func (b *Browser) Deny(ctx context.Context, id string) (Result, error) {
	page, err := b.form(ctx, "/r/"+url.PathEscape(id)+"/deny", url.Values{})
	return page.result(id), err
}

func (b *Browser) Freeze(ctx context.Context, requester string) (Result, error) {
	page, err := b.form(ctx, "/agents/"+url.PathEscape(requester)+"/freeze", url.Values{})
	return page.result(requester), err
}

type Approval struct {
	ID      string
	Passkey authenticator.Passkey
	Tamper  authenticator.Tamper
	Force   bool
}

func (b *Browser) Approve(ctx context.Context, a Approval) (Result, error) {
	path := "/r/" + url.PathEscape(a.ID)
	page, err := b.get(ctx, path)
	if err != nil {
		return Result{}, err
	}
	if page.status != http.StatusOK {
		return page.result(a.ID), nil
	}
	digest := find(`<dt>Digest</dt><dd><code>([0-9a-f]{64})</code>`, page.body)
	if digest == "" {
		return Result{}, fmt.Errorf("%w: no digest on %s", errPage, page.path)
	}
	reply, err := b.json(ctx, path+"/options", map[string]string{"digest": digest})
	if err != nil {
		return Result{}, err
	}
	if reply.status != http.StatusOK {
		return reply.result(a.ID), nil
	}
	var offer struct {
		Ceremony  string              `json:"ceremony"`
		PublicKey authenticator.Offer `json:"public_key"`
	}
	if err = json.Unmarshal([]byte(reply.body), &offer); err != nil {
		return Result{}, err
	}
	signed, err := a.Passkey.Assert(offer.PublicKey, b.config.Origin, b.config.Now(), a.Tamper, a.Force)
	if err != nil {
		return Result{}, err
	}
	final, err := b.json(ctx, path+"/approve", map[string]any{"ceremony": offer.Ceremony, "credential": signed})
	return final.result(a.ID), err
}

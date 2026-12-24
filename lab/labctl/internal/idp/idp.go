package idp

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/asn1"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"math/big"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/fixtures"
)

const (
	tokenLifetime = 5 * time.Minute
	scalarBytes   = 32
	maxBody       = 16 << 10
	mediaJSON     = "application/json"
	codeParameter = "code"
)

var errConfig = errors.New("identity provider")

type Config struct {
	Issuer       string
	ClientID     string
	ClientSecret string
	RedirectURI  string
	Subject      string
	Groups       []string
	Key          *ecdsa.PrivateKey
	Now          func() time.Time
}

type grant struct {
	nonce     string
	challenge string
}

type Change struct {
	Set  map[string]any `json:"set"`
	Drop []string       `json:"drop"`
}

type Server struct {
	config Config
	origin string
	path   string
	jwk    fixtures.JWK

	mu     sync.Mutex
	issued int
	grants map[string]grant
	change Change
}

func New(c Config) (*Server, error) {
	u, err := url.Parse(c.Issuer)
	if err != nil {
		return nil, err
	}
	if u.Scheme != "https" || u.Host == "" || !strings.HasSuffix(u.Path, "/") {
		return nil, fmt.Errorf("%w: the issuer must be an https URL that ends with a slash", errConfig)
	}
	for name, value := range map[string]string{
		"client ID": c.ClientID, "client secret": c.ClientSecret, "redirect URI": c.RedirectURI, "subject": c.Subject,
	} {
		if value == "" {
			return nil, fmt.Errorf("%w: the %s is empty", errConfig, name)
		}
	}
	jwk, err := fixtures.PublicJWK(&c.Key.PublicKey)
	if err != nil {
		return nil, err
	}
	return &Server{
		config: c, origin: u.Scheme + "://" + u.Host, path: u.Path, jwk: jwk, grants: map[string]grant{},
	}, nil
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET "+s.path+".well-known/openid-configuration", s.discovery)
	mux.HandleFunc("GET "+s.path+"jwks", s.keys)
	mux.HandleFunc("GET "+s.path+"authorize", s.authorize)
	mux.HandleFunc("POST "+s.path+"token", s.token)
	mux.HandleFunc("PUT /lab/next-token", s.setChange)
	return http.MaxBytesHandler(mux, maxBody)
}

func reply(w http.ResponseWriter, code int, v any) {
	body, err := json.Marshal(v)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", mediaJSON)
	w.WriteHeader(code)
	if _, err = w.Write(body); err != nil {
		return
	}
}

func (s *Server) discovery(w http.ResponseWriter, _ *http.Request) {
	base := s.origin + s.path
	reply(w, http.StatusOK, map[string]any{
		"issuer":                                s.config.Issuer,
		"authorization_endpoint":                base + "authorize",
		"token_endpoint":                        base + "token",
		"jwks_uri":                              base + "jwks",
		"response_types_supported":              []string{codeParameter},
		"subject_types_supported":               []string{"public"},
		"id_token_signing_alg_values_supported": []string{s.jwk.Algorithm},
		"code_challenge_methods_supported":      []string{"S256"},
	})
}

func (s *Server) keys(w http.ResponseWriter, _ *http.Request) {
	reply(w, http.StatusOK, map[string]any{"keys": []fixtures.JWK{s.jwk}})
}

func (s *Server) authorize(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	valid := q.Get("client_id") == s.config.ClientID &&
		q.Get("redirect_uri") == s.config.RedirectURI &&
		q.Get("response_type") == codeParameter &&
		q.Get("code_challenge_method") == "S256" &&
		q.Get("code_challenge") != "" && q.Get("state") != "" && q.Get("nonce") != "" &&
		slices.Contains(strings.Fields(q.Get("scope")), "openid")
	if !valid {
		http.Error(w, "invalid authorization request", http.StatusBadRequest)
		return
	}
	code := s.grant(grant{nonce: q.Get("nonce"), challenge: q.Get("code_challenge")})
	back := url.Values{codeParameter: {code}, "state": {q.Get("state")}}
	http.Redirect(w, r, s.config.RedirectURI+"?"+back.Encode(), http.StatusFound)
}

func (s *Server) grant(g grant) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.issued++
	sum := sha256.Sum256(fmt.Appendf(nil, "%d\x00%s\x00%s", s.issued, g.nonce, g.challenge))
	code := base64.RawURLEncoding.EncodeToString(sum[:])
	s.grants[code] = g
	return code
}

func (s *Server) redeem(code string) (grant, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	g, ok := s.grants[code]
	delete(s.grants, code)
	return g, ok
}

func (s *Server) takeChange() Change {
	s.mu.Lock()
	defer s.mu.Unlock()
	taken := s.change
	s.change = Change{}
	return taken
}

func (s *Server) setChange(w http.ResponseWriter, r *http.Request) {
	var change Change
	decoder := json.NewDecoder(r.Body)
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&change); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	s.mu.Lock()
	s.change = change
	s.mu.Unlock()
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) authenticated(r *http.Request) bool {
	id, secret, ok := r.BasicAuth()
	return ok && id == s.config.ClientID &&
		subtle.ConstantTimeCompare([]byte(secret), []byte(s.config.ClientSecret)) == 1
}

func (s *Server) token(w http.ResponseWriter, r *http.Request) {
	if !s.authenticated(r) {
		reply(w, http.StatusUnauthorized, map[string]string{"error": "invalid_client"})
		return
	}
	g, ok := s.redeem(r.PostFormValue(codeParameter))
	sum := sha256.Sum256([]byte(r.PostFormValue("code_verifier")))
	if !ok || r.PostFormValue("grant_type") != "authorization_code" ||
		r.PostFormValue("redirect_uri") != s.config.RedirectURI ||
		base64.RawURLEncoding.EncodeToString(sum[:]) != g.challenge {
		reply(w, http.StatusBadRequest, map[string]string{"error": "invalid_grant"})
		return
	}
	signed, err := s.sign(s.claims(g))
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	reply(w, http.StatusOK, map[string]any{
		"access_token": "lab",
		"token_type":   "Bearer",
		"expires_in":   int(tokenLifetime / time.Second),
		"id_token":     signed,
	})
}

func (s *Server) claims(g grant) map[string]any {
	now := s.config.Now()
	claims := map[string]any{
		"iss":    s.config.Issuer,
		"aud":    s.config.ClientID,
		"sub":    s.config.Subject,
		"nonce":  g.nonce,
		"groups": s.config.Groups,
		"iat":    now.Unix(),
		"exp":    now.Add(tokenLifetime).Unix(),
	}
	change := s.takeChange()
	maps.Copy(claims, change.Set)
	for _, name := range change.Drop {
		delete(claims, name)
	}
	return claims
}

func (s *Server) sign(claims map[string]any) (string, error) {
	header, err := json.Marshal(map[string]string{"alg": s.jwk.Algorithm, "kid": s.jwk.ID, "typ": "JWT"})
	if err != nil {
		return "", err
	}
	body, err := json.Marshal(claims)
	if err != nil {
		return "", err
	}
	b64 := base64.RawURLEncoding
	input := b64.EncodeToString(header) + "." + b64.EncodeToString(body)
	digest := sha256.Sum256([]byte(input))
	der, err := s.config.Key.Sign(nil, digest[:], crypto.SHA256)
	if err != nil {
		return "", err
	}
	var parts struct{ R, S *big.Int }
	if _, err = asn1.Unmarshal(der, &parts); err != nil {
		return "", err
	}
	raw := make([]byte, scalarBytes+scalarBytes)
	parts.R.FillBytes(raw[:scalarBytes])
	parts.S.FillBytes(raw[scalarBytes:])
	return input + "." + b64.EncodeToString(raw), nil
}

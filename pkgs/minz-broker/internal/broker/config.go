package broker

import (
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

const (
	Host     = "broker.minz1.com"
	Origin   = "https://" + Host
	domain   = "minz1.com/broker/v1/"
	callback = Origin + "/auth/callback"

	requestLifetime   = 5 * time.Minute
	ceremonyLifetime  = 2 * time.Minute
	loginLifetime     = 10 * time.Minute
	actionLimit       = time.Minute
	outboundTimeout   = 10 * time.Second
	sessionIdle       = 15 * time.Minute
	sessionLifetime   = 60 * time.Minute
	defaultHeartbeat  = 5 * time.Minute
	maxBody           = 16 << 10
	maxReason         = 500
	historyLength     = 50
	maxPendingLogins  = 256
	secretBytes       = 32
	ownerID           = "owner"
	sessionCookie     = "__Host-broker"
	loginCookie       = "__Host-broker-login"
	databaseFile      = "broker.db"
	maxHeartbeatInSec = 600
)

type Config struct {
	StateDir         string          `json:"state_dir"`
	APIListener      bool            `json:"api_listener"      canon:"optional"`
	HeartbeatSeconds int64           `json:"heartbeat_seconds" canon:"optional"`
	TLS              TLSConfig       `json:"ui_tls"`
	OIDC             OIDCConfig      `json:"oidc"`
	Ntfy             NtfyConfig      `json:"ntfy"`
	Passkeys         []PasskeyConfig `json:"passkeys"`
}

type TLSConfig struct {
	CertFile           string `json:"cert_file"`
	KeyFile            string `json:"key_file"`
	RootsFile          string `json:"roots_file"`
	IssuerOrganization string `json:"issuer_organization"`
}

type OIDCConfig struct {
	Issuer           string `json:"issuer"`
	ClientID         string `json:"client_id"`
	ClientSecretFile string `json:"client_secret_file"`
	CAFile           string `json:"ca_file"`
	Subject          string `json:"subject"`
	Group            string `json:"group"`
}

type NtfyConfig struct {
	URL          string `json:"url"`
	Topic        string `json:"topic"`
	Username     string `json:"username"`
	PasswordFile string `json:"password_file"`
	CAFile       string `json:"ca_file"`
}

type PasskeyConfig struct {
	Label          string `json:"label"`
	CredentialID   string `json:"credential_id"`
	PublicKey      string `json:"public_key"`
	AAGUID         string `json:"aaguid"`
	BackupEligible bool   `json:"backup_eligible"`
}

func LoadConfig(path string) (Config, error) {
	var c Config
	data, err := os.ReadFile(path)
	if err != nil {
		return c, err
	}
	if err = canon.Unmarshal(data, &c); err != nil {
		return c, fmt.Errorf("%s: %w", path, err)
	}
	return c, c.validate()
}

func (c Config) validate() error {
	for name, path := range map[string]string{
		"state_dir":               c.StateDir,
		"ui_tls.cert_file":        c.TLS.CertFile,
		"ui_tls.key_file":         c.TLS.KeyFile,
		"ui_tls.roots_file":       c.TLS.RootsFile,
		"oidc.client_secret_file": c.OIDC.ClientSecretFile,
		"oidc.ca_file":            c.OIDC.CAFile,
		"ntfy.password_file":      c.Ntfy.PasswordFile,
		"ntfy.ca_file":            c.Ntfy.CAFile,
	} {
		if !filepath.IsAbs(path) {
			return fmt.Errorf("%s must be an absolute path", name)
		}
	}
	for name, value := range map[string]string{
		"ui_tls.issuer_organization": c.TLS.IssuerOrganization,
		"oidc.client_id":             c.OIDC.ClientID,
		"oidc.subject":               c.OIDC.Subject,
		"oidc.group":                 c.OIDC.Group,
		"ntfy.topic":                 c.Ntfy.Topic,
		"ntfy.username":              c.Ntfy.Username,
	} {
		if value == "" {
			return fmt.Errorf("%s is empty", name)
		}
	}
	for name, value := range map[string]string{"oidc.issuer": c.OIDC.Issuer, "ntfy.url": c.Ntfy.URL} {
		u, err := url.Parse(value)
		if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil {
			return fmt.Errorf("%s must be an https URL without credentials", name)
		}
	}
	if c.HeartbeatSeconds < 0 || c.HeartbeatSeconds > maxHeartbeatInSec {
		return fmt.Errorf("heartbeat_seconds must be between 1 and %d", maxHeartbeatInSec)
	}
	return nil
}

func (c Config) heartbeat() time.Duration {
	if c.HeartbeatSeconds == 0 {
		return defaultHeartbeat
	}
	return time.Duration(c.HeartbeatSeconds) * time.Second
}

func (c Config) SocketNames() []string {
	if c.APIListener {
		return []string{"ui", "api"}
	}
	return []string{"ui"}
}

func readSecret(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	secret := strings.TrimRight(string(data), "\r\n")
	if secret == "" {
		return "", errors.New(path + " is empty")
	}
	return secret, nil
}

func CheckConfig(path string) error {
	c, err := LoadConfig(path)
	if err != nil {
		return err
	}
	_, err = newPasskeys(c.OIDC.Subject, c.Passkeys)
	return err
}

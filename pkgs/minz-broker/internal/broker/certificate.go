package broker

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"os"
	"slices"
	"sync/atomic"
	"time"
)

var errNoCertificate = errors.New("no valid certificate is loaded")

type certificate struct {
	config  TLSConfig
	now     func() time.Time
	current atomic.Pointer[tls.Certificate]
}

func (c *certificate) load() error {
	pair, err := tls.LoadX509KeyPair(c.config.CertFile, c.config.KeyFile)
	if err != nil {
		return err
	}
	if err = c.check(pair); err != nil {
		return err
	}
	c.current.Store(&pair)
	return nil
}

func (c *certificate) check(pair tls.Certificate) error {
	leaf := pair.Leaf
	if leaf.IsCA {
		return errors.New("the leaf is a CA certificate")
	}
	others := len(leaf.IPAddresses) + len(leaf.URIs) + len(leaf.EmailAddresses)
	if !slices.Equal(leaf.DNSNames, []string{Host}) || others > 0 {
		return fmt.Errorf("the names are %v, want only %s", leaf.DNSNames, Host)
	}
	if !slices.Equal(leaf.Issuer.Organization, []string{c.config.IssuerOrganization}) {
		return fmt.Errorf("the issuer is %q, want %q", leaf.Issuer.Organization, c.config.IssuerOrganization)
	}
	pem, err := os.ReadFile(c.config.RootsFile)
	if err != nil {
		return err
	}
	roots, intermediates := x509.NewCertPool(), x509.NewCertPool()
	if !roots.AppendCertsFromPEM(pem) {
		return fmt.Errorf("%s holds no certificate", c.config.RootsFile)
	}
	for _, der := range pair.Certificate[1:] {
		parent, parseErr := x509.ParseCertificate(der)
		if parseErr != nil {
			return parseErr
		}
		intermediates.AddCert(parent)
	}
	_, err = leaf.Verify(x509.VerifyOptions{
		DNSName:       Host,
		Roots:         roots,
		Intermediates: intermediates,
		CurrentTime:   c.now(),
		KeyUsages:     []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	})
	return err
}

func (c *certificate) tlsConfig() *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS13,
		NextProtos: []string{"h2", "http/1.1"},
		GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			if pair := c.current.Load(); pair != nil {
				return pair, nil
			}
			return nil, errNoCertificate
		},
	}
}

func (c *certificate) status() string {
	if c.current.Load() == nil {
		return "certificate_missing"
	}
	return "ok"
}

func (b *Broker) reloadCertificate() {
	if err := b.certificate.load(); err != nil {
		b.log.emit(event{
			name:    eventCertificateRejected,
			outcome: b.certificate.status(),
			detail:  err.Error(),
		}, nil)
		return
	}
	expiry := b.certificate.current.Load().Leaf.NotAfter.UTC().Format(time.RFC3339)
	b.log.emit(event{name: eventCertificateLoaded, detail: "valid until " + expiry}, nil)
}

func (b *Broker) reloadOn(ctx context.Context, hangups <-chan os.Signal) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-hangups:
			b.reloadCertificate()
		}
	}
}

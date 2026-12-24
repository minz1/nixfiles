package fixtures

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"math/big"
	"time"
)

const (
	firstYear = 2026
	lastYear  = 2046

	serialLead = 0x4c

	subjectMark = "minz-broker lab"
)

var errIssuer = errors.New("the issuer comes after its certificate")

type Certificate struct {
	Subject string `json:"subject"`
	SHA256  string `json:"sha256"`
	PEM     string `json:"pem"`
}

type pair struct {
	name  string
	cert  *x509.Certificate
	key   *ecdsa.PrivateKey
	chain []*x509.Certificate
}

type order struct {
	name, issuer, organization string
	pathLength                 int
	names                      []string
}

func orders() []order {
	return []order{
		{name: "root", pathLength: 1},
		{name: "intermediate", issuer: "root"},
		{name: "agent-ca"},
		{name: "ui-ca", organization: "Let's Encrypt"},
		{name: "ui", issuer: "ui-ca", names: []string{"broker.minz1.com"}},
		{name: "services", issuer: "intermediate", names: []string{"auth.minz1.com", "minz-services-0.internal"}},
	}
}

func (o order) template() (*x509.Certificate, error) {
	serial, err := derive("serial/"+o.name, serialBytes)
	if err != nil {
		return nil, err
	}
	serial[0] = serialLead
	template := &x509.Certificate{
		SerialNumber: new(big.Int).SetBytes(serial),
		Subject:      pkix.Name{CommonName: subjectMark + " " + o.name},
		NotBefore:    time.Date(firstYear, time.January, 1, 0, 0, 0, 0, time.UTC),
		NotAfter:     time.Date(lastYear, time.January, 1, 0, 0, 0, 0, time.UTC),
	}
	if o.organization != "" {
		template.Subject.Organization = []string{o.organization}
	}
	if len(o.names) > 0 {
		template.Subject.CommonName = o.names[0]
		template.DNSNames = o.names
		template.KeyUsage = x509.KeyUsageDigitalSignature
		template.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}
		return template, nil
	}
	template.IsCA, template.BasicConstraintsValid = true, true
	template.MaxPathLen, template.MaxPathLenZero = o.pathLength, o.pathLength == 0
	template.KeyUsage = x509.KeyUsageCertSign | x509.KeyUsageCRLSign
	return template, nil
}

func (o order) issue(made map[string]pair) (pair, error) {
	key, err := P256("certificate/" + o.name)
	if err != nil {
		return pair{}, err
	}
	template, err := o.template()
	if err != nil {
		return pair{}, err
	}
	parent, signer := template, key
	var chain []*x509.Certificate
	if o.issuer != "" {
		issuer, ok := made[o.issuer]
		if !ok {
			return pair{}, errIssuer
		}
		parent, signer = issuer.cert, issuer.key
		if parent.CheckSignatureFrom(parent) != nil {
			chain = append(chain, parent)
		}
	}
	der, err := x509.CreateCertificate(nil, template, parent, key.Public(), signer)
	if err != nil {
		return pair{}, err
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return pair{}, err
	}
	return pair{name: o.name, cert: cert, key: key, chain: chain}, nil
}

func certificates() (map[string]pair, error) {
	made := map[string]pair{}
	for _, o := range orders() {
		p, err := o.issue(made)
		if err != nil {
			return nil, err
		}
		made[o.name] = p
	}
	return made, nil
}

func (p pair) certificatePEM() []byte {
	var out bytes.Buffer
	for _, cert := range append([]*x509.Certificate{p.cert}, p.chain...) {
		out.Write(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert.Raw}))
	}
	return out.Bytes()
}

func (p pair) keyPEM() ([]byte, error) {
	der, err := x509.MarshalPKCS8PrivateKey(p.key)
	if err != nil {
		return nil, err
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), nil
}

func (p pair) public() Certificate {
	sum := sha256.Sum256(p.cert.Raw)
	return Certificate{
		Subject: p.cert.Subject.CommonName,
		SHA256:  hex.EncodeToString(sum[:]),
		PEM:     string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: p.cert.Raw})),
	}
}

func ServicesCertificate() (tls.Certificate, error) {
	made, err := certificates()
	if err != nil {
		return tls.Certificate{}, err
	}
	key, err := made["services"].keyPEM()
	if err != nil {
		return tls.Certificate{}, err
	}
	return tls.X509KeyPair(made["services"].certificatePEM(), key)
}

func Roots() (*x509.CertPool, error) {
	made, err := certificates()
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	pool.AddCert(made["root"].cert)
	pool.AddCert(made["ui-ca"].cert)
	return pool, nil
}

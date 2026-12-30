package wire

import (
	"crypto/ed25519"
	"time"
)

const (
	CertificatePrefix         = "QDC1"
	certificateLabel          = "QuietDesk device cert v1\n"
	CertificateClockTolerance = 5 * time.Minute
)

type Certificate struct {
	Version    int    `json:"v"`
	KID        string `json:"kid"`
	Issuer     string `json:"iss"`
	AccountID  string `json:"acct"`
	DeviceUUID string `json:"dev"`
	NID        int    `json:"nid"`
	Name       string `json:"name"`
	Platform   string `json:"plat"`
	SignPub    string `json:"spk"`
	IssuedAt   int64  `json:"iat"`
	ExpiresAt  int64  `json:"exp"`
}

func (c Certificate) valid() bool {
	if c.Version != 1 || !ValidKID(c.KID) || !ValidServerID(c.Issuer) || !ValidUUID(c.AccountID) ||
		!ValidDeviceUUID(c.DeviceUUID) || !ValidNID(c.NID) || !ValidDeviceName(c.Name) || !ValidPlatform(c.Platform) ||
		c.IssuedAt < 0 || c.ExpiresAt <= c.IssuedAt {
		return false
	}
	_, err := c.PublicKey()
	return err == nil
}

func (c Certificate) PublicKey() (ed25519.PublicKey, error) {
	return decodeB64USize(c.SignPub, ed25519.PublicKeySize)
}

func SignCertificate(claims Certificate, key ed25519.PrivateKey) (string, error) {
	if !claims.valid() {
		return "", ErrFormat
	}
	return signToken(CertificatePrefix, certificateLabel, claims, key)
}

// ParseCertificate reads unverified claims for display and routing.
func ParseCertificate(token string) (Certificate, error) {
	claims, _, _, err := parseCertificate(token)
	return claims, err
}

func parseCertificate(token string) (Certificate, []byte, []byte, error) {
	claims, payload, signature, err := parseToken[Certificate](CertificatePrefix, token)
	if err != nil || !claims.valid() {
		return Certificate{}, nil, nil, ErrFormat
	}
	return claims, payload, signature, nil
}

func VerifyCertificate(token string, keys map[string]ed25519.PublicKey, expectedIssuer string, now time.Time) (Certificate, error) {
	claims, payload, signature, err := parseCertificate(token)
	if err != nil || !verifyToken(certificateLabel, payload, signature, keys[claims.KID]) || claims.Issuer != expectedIssuer {
		return Certificate{}, ErrFormat
	}
	earliest := now.Add(-CertificateClockTolerance).Unix()
	latest := now.Add(CertificateClockTolerance).Unix()
	if claims.IssuedAt > latest || claims.ExpiresAt < earliest {
		return Certificate{}, ErrFormat
	}
	return claims, nil
}

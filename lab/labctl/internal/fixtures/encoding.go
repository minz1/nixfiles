package fixtures

import (
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/pem"
	"math"
	"strings"
)

const (
	sshType       = "ssh-ed25519"
	sshBlockBytes = 8

	bech32Alphabet  = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
	bech32Checksum  = 6
	bech32GroupBits = 5
	bech32GroupMask = 1<<bech32GroupBits - 1
	bech32TopShift  = 25
	bech32LowMask   = 1<<bech32TopShift - 1
	byteBits        = 8
)

func sshString(out []byte, values ...[]byte) []byte {
	for _, v := range values {
		out = binary.BigEndian.AppendUint32(out, uint32(len(v)&math.MaxUint32))
		out = append(out, v...)
	}
	return out
}

func sshBlob(key ed25519.PublicKey) []byte { return sshString(nil, []byte(sshType), key) }

func sshPublic(key ed25519.PublicKey) string {
	return sshType + " " + base64.StdEncoding.EncodeToString(sshBlob(key))
}

func sshFingerprint(key ed25519.PublicKey) string {
	sum := sha256.Sum256(sshBlob(key))
	return "SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])
}

func sshPrivate(key ed25519.PrivateKey, public ed25519.PublicKey, comment string) []byte {
	const checkInteger = 0x6c616221
	secret := binary.BigEndian.AppendUint32(nil, checkInteger)
	secret = binary.BigEndian.AppendUint32(secret, checkInteger)
	secret = sshString(secret, []byte(sshType), public, key, []byte(comment))
	for i := byte(1); len(secret)%sshBlockBytes != 0; i++ {
		secret = append(secret, i)
	}
	out := sshString([]byte("openssh-key-v1\x00"), []byte("none"), []byte("none"), nil)
	out = binary.BigEndian.AppendUint32(out, 1)
	out = sshString(out, sshBlob(public), secret)
	return pem.EncodeToMemory(&pem.Block{Type: "OPENSSH PRIVATE KEY", Bytes: out})
}

func bech32Polymod(values []byte) uint32 {
	generators := [bech32GroupBits]uint32{0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3}
	sum := uint32(1)
	for _, v := range values {
		top := sum >> bech32TopShift
		sum = (sum&bech32LowMask)<<bech32GroupBits ^ uint32(v)
		for i, g := range generators {
			if top>>i&1 == 1 {
				sum ^= g
			}
		}
	}
	return sum
}

func bech32(prefix string, data []byte) string {
	var groups []byte
	var pending uint32
	bits := 0
	for _, b := range data {
		pending = pending<<byteBits | uint32(b)
		for bits += byteBits; bits >= bech32GroupBits; {
			bits -= bech32GroupBits
			groups = append(groups, byte(pending>>bits&bech32GroupMask))
		}
	}
	if bits > 0 {
		groups = append(groups, byte(pending<<(bech32GroupBits-bits)&bech32GroupMask))
	}
	var expanded []byte
	for _, c := range []byte(prefix) {
		expanded = append(expanded, c>>bech32GroupBits)
	}
	expanded = append(expanded, 0)
	for _, c := range []byte(prefix) {
		expanded = append(expanded, c&bech32GroupMask)
	}
	expanded = append(append(expanded, groups...), make([]byte, bech32Checksum)...)
	sum := bech32Polymod(expanded) ^ 1
	for i := range bech32Checksum {
		groups = append(groups, byte(sum>>(bech32GroupBits*(bech32Checksum-1-i))&bech32GroupMask))
	}
	var out strings.Builder
	out.WriteString(prefix + "1")
	for _, g := range groups {
		out.WriteByte(bech32Alphabet[g])
	}
	return out.String()
}

func ageIdentity(name string) (string, string, error) {
	raw, err := derive("age/"+name, keyBytes)
	if err != nil {
		return "", "", err
	}
	key, err := ecdh.X25519().NewPrivateKey(raw)
	if err != nil {
		return "", "", err
	}
	return strings.ToUpper(bech32("age-secret-key-", raw)), bech32("age", key.PublicKey().Bytes()), nil
}

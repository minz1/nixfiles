package canon

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"unicode/utf8"
)

func Marshal(v any) ([]byte, error) {
	var b bytes.Buffer
	if err := encode(&b, v, 0); err != nil {
		return nil, err
	}
	return b.Bytes(), nil
}

func Digest(domain string, v any) ([]byte, error) {
	body, err := Marshal(v)
	if err != nil {
		return nil, err
	}
	h := sha256.New()
	h.Write([]byte(domain))
	h.Write([]byte{0})
	h.Write(body)
	return h.Sum(nil), nil
}

func ParseCanonical(data []byte) (any, error) {
	v, err := Parse(data)
	if err != nil {
		return nil, err
	}
	again, err := Marshal(v)
	if err != nil {
		return nil, err
	}
	if !bytes.Equal(again, data) {
		return nil, ErrNotCanonical
	}
	return v, nil
}

func encode(b *bytes.Buffer, v any, depth int) error {
	if depth > maxDepth {
		return ErrDepth
	}
	switch v := v.(type) {
	case string:
		return encodeString(b, v)
	case bool:
		b.WriteString(strconv.FormatBool(v))
		return nil
	case int:
		return encodeInt(b, int64(v))
	case int64:
		return encodeInt(b, v)
	case []string:
		return encodeArray(b, v, depth)
	case []any:
		return encodeArray(b, v, depth)
	case map[string]any:
		return encodeObject(b, v, depth)
	case nil:
		return ErrNull
	default:
		return fmt.Errorf("%w %T", ErrType, v)
	}
}

func encodeArray[T any](b *bytes.Buffer, items []T, depth int) error {
	b.WriteByte('[')
	for i, item := range items {
		if i > 0 {
			b.WriteByte(',')
		}
		if err := encode(b, item, depth+1); err != nil {
			return err
		}
	}
	b.WriteByte(']')
	return nil
}

func encodeObject(b *bytes.Buffer, fields map[string]any, depth int) error {
	b.WriteByte('{')
	for i, key := range slices.Sorted(maps.Keys(fields)) {
		if !ascii(key) {
			return ErrKey
		}
		if i > 0 {
			b.WriteByte(',')
		}
		if err := encodeString(b, key); err != nil {
			return err
		}
		b.WriteByte(':')
		if err := encode(b, fields[key], depth+1); err != nil {
			return err
		}
	}
	b.WriteByte('}')
	return nil
}

func encodeInt(b *bytes.Buffer, n int64) error {
	if n > MaxInteger || n < -MaxInteger {
		return ErrIntegerRange
	}
	b.WriteString(strconv.FormatInt(n, 10))
	return nil
}

func encodeString(b *bytes.Buffer, s string) error {
	if !utf8.ValidString(s) {
		return ErrUTF8
	}
	b.WriteByte('"')
	for i := range len(s) {
		switch c := s[i]; c {
		case '"', '\\':
			b.WriteByte('\\')
			b.WriteByte(c)
		case '\b':
			b.WriteString(`\b`)
		case '\f':
			b.WriteString(`\f`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			if c < firstPrintable {
				fmt.Fprintf(b, `\u%04x`, c)
			} else {
				b.WriteByte(c)
			}
		}
	}
	b.WriteByte('"')
	return nil
}

package canon

import (
	"errors"
	"fmt"
	"strconv"
	"unicode/utf16"
	"unicode/utf8"
)

const (
	MaxInteger = 1<<53 - 1
	maxDepth   = 32

	firstPrintable = 0x20
	hexDigits      = 4
	hexLetters     = 10
)

var (
	ErrSyntax       = errors.New("invalid JSON syntax")
	ErrDuplicateKey = errors.New("duplicate key")
	ErrIntegerRange = errors.New("integer outside the safe range")
	ErrFloat        = errors.New("number is not an integer")
	ErrNull         = errors.New("null is not allowed")
	ErrTrailing     = errors.New("trailing data")
	ErrUTF8         = errors.New("invalid UTF-8")
	ErrSurrogate    = errors.New("lone surrogate")
	ErrKey          = errors.New("key is not ASCII")
	ErrDepth        = errors.New("nesting too deep")
	ErrType         = errors.New("unexpected type")
	ErrUnknownField = errors.New("unknown field")
	ErrMissingField = errors.New("missing field")
	ErrNotCanonical = errors.New("not in canonical form")
)

type parser struct {
	data []byte
	pos  int
}

func Parse(data []byte) (any, error) {
	if !utf8.Valid(data) {
		return nil, ErrUTF8
	}
	p := &parser{data: data}
	p.space()
	v, err := p.value(0)
	if err != nil {
		return nil, fmt.Errorf("at byte %d: %w", p.pos, err)
	}
	p.space()
	if p.pos != len(p.data) {
		return nil, fmt.Errorf("at byte %d: %w", p.pos, ErrTrailing)
	}
	return v, nil
}

func (p *parser) space() {
	for p.pos < len(p.data) {
		switch p.data[p.pos] {
		case ' ', '\t', '\n', '\r':
			p.pos++
		default:
			return
		}
	}
}

func (p *parser) peek() byte {
	if p.pos < len(p.data) {
		return p.data[p.pos]
	}
	return 0
}

func (p *parser) literal(word string) error {
	if len(p.data)-p.pos < len(word) || string(p.data[p.pos:p.pos+len(word)]) != word {
		return ErrSyntax
	}
	p.pos += len(word)
	return nil
}

func (p *parser) value(depth int) (any, error) {
	if depth > maxDepth {
		return nil, ErrDepth
	}
	switch c := p.peek(); {
	case c == '{':
		return p.object(depth)
	case c == '[':
		return p.array(depth)
	case c == '"':
		return p.string()
	case c == 't':
		return true, p.literal("true")
	case c == 'f':
		return false, p.literal("false")
	case c == 'n':
		if err := p.literal("null"); err != nil {
			return nil, err
		}
		return nil, ErrNull
	case c == '-' || (c >= '0' && c <= '9'):
		return p.number()
	}
	return nil, ErrSyntax
}

func (p *parser) object(depth int) (any, error) {
	p.pos++
	out := map[string]any{}
	p.space()
	if p.peek() == '}' {
		p.pos++
		return out, nil
	}
	for {
		p.space()
		if p.peek() != '"' {
			return nil, ErrSyntax
		}
		key, err := p.string()
		if err != nil {
			return nil, err
		}
		if !ascii(key) {
			return nil, ErrKey
		}
		if _, seen := out[key]; seen {
			return nil, fmt.Errorf("%w %q", ErrDuplicateKey, key)
		}
		p.space()
		if p.peek() != ':' {
			return nil, ErrSyntax
		}
		p.pos++
		p.space()
		v, err := p.value(depth + 1)
		if err != nil {
			return nil, err
		}
		out[key] = v
		p.space()
		switch p.peek() {
		case ',':
			p.pos++
		case '}':
			p.pos++
			return out, nil
		default:
			return nil, ErrSyntax
		}
	}
}

func (p *parser) array(depth int) (any, error) {
	p.pos++
	out := []any{}
	p.space()
	if p.peek() == ']' {
		p.pos++
		return out, nil
	}
	for {
		p.space()
		v, err := p.value(depth + 1)
		if err != nil {
			return nil, err
		}
		out = append(out, v)
		p.space()
		switch p.peek() {
		case ',':
			p.pos++
		case ']':
			p.pos++
			return out, nil
		default:
			return nil, ErrSyntax
		}
	}
}

func (p *parser) digits() int {
	start := p.pos
	for c := p.peek(); c >= '0' && c <= '9'; c = p.peek() {
		p.pos++
	}
	return p.pos - start
}

func (p *parser) number() (any, error) {
	start := p.pos
	if p.peek() == '-' {
		p.pos++
	}
	first := p.peek()
	n := p.digits()
	if n == 0 || (first == '0' && n > 1) {
		return nil, ErrSyntax
	}
	switch p.peek() {
	case '.', 'e', 'E':
		return nil, ErrFloat
	}
	text := string(p.data[start:p.pos])
	if text == "-0" {
		return nil, ErrFloat
	}
	v, err := strconv.ParseInt(text, 10, 64)
	if err != nil || v > MaxInteger || v < -MaxInteger {
		return nil, ErrIntegerRange
	}
	return v, nil
}

func (p *parser) string() (string, error) {
	p.pos++
	var out []byte
	for p.pos < len(p.data) {
		c := p.data[p.pos]
		p.pos++
		switch {
		case c == '"':
			return string(out), nil
		case c < firstPrintable:
			return "", ErrSyntax
		case c != '\\':
			out = append(out, c)
			continue
		}
		e := p.peek()
		p.pos++
		switch e {
		case '"', '\\', '/':
			out = append(out, e)
		case 'b':
			out = append(out, '\b')
		case 'f':
			out = append(out, '\f')
		case 'n':
			out = append(out, '\n')
		case 'r':
			out = append(out, '\r')
		case 't':
			out = append(out, '\t')
		case 'u':
			r, err := p.unicodeEscape()
			if err != nil {
				return "", err
			}
			out = utf8.AppendRune(out, r)
		default:
			return "", ErrSyntax
		}
	}
	return "", ErrSyntax
}

func (p *parser) hex4() (rune, error) {
	if len(p.data)-p.pos < hexDigits {
		return 0, ErrSyntax
	}
	var r rune
	for _, c := range p.data[p.pos : p.pos+hexDigits] {
		r <<= 4
		switch {
		case c >= '0' && c <= '9':
			r |= rune(c - '0')
		case c >= 'a' && c <= 'f':
			r |= rune(c-'a') + hexLetters
		case c >= 'A' && c <= 'F':
			r |= rune(c-'A') + hexLetters
		default:
			return 0, ErrSyntax
		}
	}
	p.pos += hexDigits
	return r, nil
}

func (p *parser) unicodeEscape() (rune, error) {
	r, err := p.hex4()
	if err != nil || !utf16.IsSurrogate(r) {
		return r, err
	}
	if p.literal(`\u`) != nil {
		return 0, ErrSurrogate
	}
	low, err := p.hex4()
	if err != nil {
		return 0, err
	}
	full := utf16.DecodeRune(r, low)
	if full == utf8.RuneError {
		return 0, ErrSurrogate
	}
	return full, nil
}

func ascii(s string) bool {
	for i := range len(s) {
		if s[i] >= utf8.RuneSelf {
			return false
		}
	}
	return true
}

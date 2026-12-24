package canon

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"strings"
	"testing"
)

type acceptVector struct {
	Name      string `json:"name"`
	Input     string `json:"input"`
	Canonical string `json:"canonical"`
}

type rejectVector struct {
	Name  string `json:"name"`
	Input string `json:"input"`
	Error string `json:"error"`
}

type vectorFile struct {
	Accept    []acceptVector `json:"accept"`
	Reject    []rejectVector `json:"reject"`
	RejectHex []rejectVector `json:"reject_hex"`
}

func loadVectors(tb testing.TB) vectorFile {
	tb.Helper()
	data, err := os.ReadFile("testdata/vectors.json")
	if err != nil {
		tb.Fatal(err)
	}
	var file vectorFile
	if err = Unmarshal(data, &file); err != nil {
		tb.Fatal(err)
	}
	if len(file.Accept) == 0 || len(file.Reject) == 0 || len(file.RejectHex) == 0 {
		tb.Fatal("vector file is empty")
	}
	return file
}

func TestAcceptVectors(t *testing.T) {
	t.Parallel()
	for _, v := range loadVectors(t).Accept {
		t.Run(v.Name, func(t *testing.T) {
			t.Parallel()
			parsed, err := Parse([]byte(v.Input))
			if err != nil {
				t.Fatal(err)
			}
			got, err := Marshal(parsed)
			if err != nil {
				t.Fatal(err)
			}
			if string(got) != v.Canonical {
				t.Fatalf("got %s, want %s", got, v.Canonical)
			}
			if _, err = ParseCanonical(got); err != nil {
				t.Fatalf("canonical form is not stable: %v", err)
			}
			_, err = ParseCanonical([]byte(v.Input))
			if v.Input != v.Canonical && !errors.Is(err, ErrNotCanonical) {
				t.Fatalf("ParseCanonical accepted another spelling: %v", err)
			}
		})
	}
}

func TestRejectVectors(t *testing.T) {
	t.Parallel()
	file := loadVectors(t)
	for _, v := range file.Reject {
		t.Run(v.Name, func(t *testing.T) {
			t.Parallel()
			mustReject(t, []byte(v.Input), v.Error)
		})
	}
	for _, v := range file.RejectHex {
		t.Run(v.Name, func(t *testing.T) {
			t.Parallel()
			raw, err := hex.DecodeString(v.Input)
			if err != nil {
				t.Fatal(err)
			}
			mustReject(t, raw, v.Error)
		})
	}
}

func mustReject(t *testing.T, input []byte, want string) {
	t.Helper()
	v, err := Parse(input)
	if err == nil {
		t.Fatalf("accepted as %v", v)
	}
	if !strings.Contains(err.Error(), want) {
		t.Fatalf("got %q, want %q", err, want)
	}
}

func TestDepthLimit(t *testing.T) {
	t.Parallel()
	deep := strings.Repeat("[", maxDepth+2) + strings.Repeat("]", maxDepth+2)
	if _, err := Parse([]byte(deep)); !errors.Is(err, ErrDepth) {
		t.Fatalf("got %v", err)
	}
	ok := strings.Repeat("[", maxDepth+1) + strings.Repeat("]", maxDepth+1)
	if _, err := Parse([]byte(ok)); err != nil {
		t.Fatal(err)
	}
}

func TestParseErrorsAreTyped(t *testing.T) {
	t.Parallel()
	for input, want := range map[string]error{
		`[`:                     ErrSyntax,
		`1.0`:                   ErrFloat,
		`"\ud83d"`:              ErrSurrogate,
		`null`:                  ErrNull,
		`{} {}`:                 ErrTrailing,
		"\"\xff\"":              ErrUTF8,
		`{"é":1}`:               ErrKey,
		`"\uzzzz"`:              ErrSyntax,
		`9e9`:                   ErrFloat,
		`123456789012345678901`: ErrIntegerRange,
	} {
		if _, err := Parse([]byte(input)); !errors.Is(err, want) {
			t.Errorf("%s: got %v, want %v", input, err, want)
		}
	}
}

func TestMarshalRefusesWhatParseRefuses(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		value any
		want  error
	}{
		"large integer": {int64(MaxInteger + 1), ErrIntegerRange},
		"small integer": {int64(-MaxInteger - 1), ErrIntegerRange},
		"null":          {map[string]any{"a": nil}, ErrNull},
		"float":         {1.0, ErrType},
		"invalid UTF-8": {"\xff", ErrUTF8},
		"other key":     {map[string]any{"é": 1}, ErrKey},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			if _, err := Marshal(c.value); !errors.Is(err, c.want) {
				t.Fatalf("got %v, want %v", err, c.want)
			}
		})
	}
}

func TestDigestSeparatesDomains(t *testing.T) {
	t.Parallel()
	a, err := Digest("a", "x")
	if err != nil {
		t.Fatal(err)
	}
	b, err := Digest("b", "x")
	if err != nil {
		t.Fatal(err)
	}
	if string(a) == string(b) {
		t.Fatal("same digest under two prefixes")
	}
	want := sha256.Sum256([]byte("a\x00\"x\""))
	if !bytes.Equal(a, want[:]) {
		t.Fatalf("got %x, want %x", a, want)
	}
}

func TestUnmarshal(t *testing.T) {
	t.Parallel()
	type inner struct {
		N int64 `json:"n"`
	}
	type doc struct {
		Name  string  `json:"name"`
		On    bool    `json:"on"    canon:"optional"`
		Items []inner `json:"items"`
	}
	var ok doc
	if err := Unmarshal([]byte(`{"name":"x","items":[{"n":3}]}`), &ok); err != nil {
		t.Fatal(err)
	}
	if ok.Name != "x" || ok.On || len(ok.Items) != 1 || ok.Items[0].N != 3 {
		t.Fatalf("got %+v", ok)
	}
	for name, c := range map[string]struct {
		input string
		want  error
	}{
		"unknown field":        {`{"name":"x","items":[],"extra":1}`, ErrUnknownField},
		"unknown nested field": {`{"name":"x","items":[{"n":1,"m":2}]}`, ErrUnknownField},
		"other letter case":    {`{"Name":"x","items":[]}`, ErrMissingField},
		"missing field":        {`{"name":"x"}`, ErrMissingField},
		"wrong type":           {`{"name":1,"items":[]}`, ErrType},
		"duplicate key":        {`{"name":"x","name":"y","items":[]}`, ErrDuplicateKey},
		"trailing data":        {`{"name":"x","items":[]}{}`, ErrTrailing},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			var d doc
			if err := Unmarshal([]byte(c.input), &d); !errors.Is(err, c.want) {
				t.Fatalf("got %v, want %v", err, c.want)
			}
		})
	}
}

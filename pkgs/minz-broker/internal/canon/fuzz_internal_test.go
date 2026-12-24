package canon

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"reflect"
	"testing"
)

func decodeStandard(t *testing.T, data []byte) any {
	t.Helper()
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	var v any
	if err := decoder.Decode(&v); err != nil {
		t.Fatalf("encoding/json refuses %q: %v", data, err)
	}
	return v
}

func FuzzParse(f *testing.F) {
	file := loadVectors(f)
	for _, v := range file.Accept {
		f.Add([]byte(v.Input))
		f.Add([]byte(v.Canonical))
	}
	for _, v := range file.Reject {
		f.Add([]byte(v.Input))
	}
	for _, v := range file.RejectHex {
		raw, err := hex.DecodeString(v.Input)
		if err != nil {
			f.Fatal(err)
		}
		f.Add(raw)
	}
	f.Fuzz(func(t *testing.T, input []byte) {
		parsed, err := Parse(input)
		if err != nil {
			return
		}
		if !json.Valid(input) {
			t.Fatalf("accepted %q, which encoding/json refuses", input)
		}
		canonical, err := Marshal(parsed)
		if err != nil {
			t.Fatalf("%q does not encode again: %v", input, err)
		}
		again, err := ParseCanonical(canonical)
		if err != nil || !reflect.DeepEqual(again, parsed) {
			t.Fatalf("%q became %q: %v, %v", input, canonical, again, err)
		}
		if !reflect.DeepEqual(decodeStandard(t, input), decodeStandard(t, canonical)) {
			t.Fatalf("%q and %q mean different things", input, canonical)
		}
	})
}

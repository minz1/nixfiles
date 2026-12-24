package canon

import (
	"fmt"
	"reflect"
)

func Unmarshal(data []byte, dst any) error {
	v, err := Parse(data)
	if err != nil {
		return err
	}
	target := reflect.ValueOf(dst)
	if target.Kind() != reflect.Pointer || target.IsNil() {
		return fmt.Errorf("%w: destination must be a pointer", ErrType)
	}
	return assign("$", v, target.Elem())
}

func assign(path string, v any, dst reflect.Value) error {
	kind := dst.Kind()
	switch v := v.(type) {
	case string:
		if kind == reflect.String {
			dst.SetString(v)
			return nil
		}
	case bool:
		if kind == reflect.Bool {
			dst.SetBool(v)
			return nil
		}
	case int64:
		if kind == reflect.Int64 {
			dst.SetInt(v)
			return nil
		}
	case []any:
		if kind == reflect.Slice {
			return assignSlice(path, v, dst)
		}
	case map[string]any:
		if kind == reflect.Struct {
			return assignStruct(path, v, dst)
		}
	}
	return fmt.Errorf("%s: %w", path, ErrType)
}

func assignSlice(path string, items []any, dst reflect.Value) error {
	out := reflect.MakeSlice(dst.Type(), len(items), len(items))
	for i, item := range items {
		if err := assign(fmt.Sprintf("%s[%d]", path, i), item, out.Index(i)); err != nil {
			return err
		}
	}
	dst.Set(out)
	return nil
}

func assignStruct(path string, fields map[string]any, dst reflect.Value) error {
	known := map[string]bool{}
	for i := range dst.NumField() {
		field := dst.Type().Field(i)
		name := field.Tag.Get("json")
		known[name] = true
		v, present := fields[name]
		if !present {
			if field.Tag.Get("canon") == "optional" {
				continue
			}
			return fmt.Errorf("%s.%s: %w", path, name, ErrMissingField)
		}
		if err := assign(path+"."+name, v, dst.Field(i)); err != nil {
			return err
		}
	}
	for name := range fields {
		if !known[name] {
			return fmt.Errorf("%s.%s: %w", path, name, ErrUnknownField)
		}
	}
	return nil
}

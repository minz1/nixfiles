package archtest_test

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"maps"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
)

const (
	moduleRoot = "../.."
	mainDir    = "cmd/labctl/"
)

type tree map[string]string

type source struct {
	name string
	fset *token.FileSet
	file *ast.File
}

type guard func(source) []string

func guards() map[string]guard {
	return map[string]guard{
		"comments":    commentGuard,
		"dot imports": dotImportGuard,
		"goroutines":  goroutineGuard,
		"contexts":    calls("context", "Background", "TODO"),
		"clock":       calls("time", "Now", "Since", "Until"),
		"sleeps":      calls("time", "Sleep"),
	}
}

func loadTree(tb testing.TB) tree {
	tb.Helper()
	out := tree{}
	err := filepath.WalkDir(moduleRoot, func(name string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() || path.Ext(name) != ".go" {
			return err
		}
		rel, err := filepath.Rel(moduleRoot, name)
		if err != nil {
			return err
		}
		data, err := os.ReadFile(name)
		out[rel] = string(data)
		return err
	})
	if err != nil {
		tb.Fatal(err)
	}
	return out
}

func (t tree) findings(tb testing.TB, check guard) []string {
	tb.Helper()
	var out []string
	for _, name := range slices.Sorted(maps.Keys(t)) {
		fset := token.NewFileSet()
		file, err := parser.ParseFile(fset, name, t[name], parser.ParseComments|parser.SkipObjectResolution)
		if err != nil {
			tb.Fatal(err)
		}
		out = append(out, check(source{name, fset, file})...)
	}
	return out
}

func (s source) library() bool {
	return !strings.HasPrefix(s.name, mainDir) && !strings.HasSuffix(s.name, "_test.go")
}

func (s source) finding(node ast.Node, what string) string {
	return fmt.Sprintf("%s:%d: %s", s.name, s.fset.Position(node.Pos()).Line, what)
}

func (s source) importNames(importPath string) []string {
	var out []string
	for _, spec := range s.file.Imports {
		switch {
		case spec.Path.Value != strconv.Quote(importPath):
		case spec.Name != nil:
			out = append(out, spec.Name.Name)
		default:
			out = append(out, path.Base(importPath))
		}
	}
	return out
}

func commentGuard(s source) []string {
	var out []string
	for _, group := range s.file.Comments {
		for _, comment := range group.List {
			if !strings.HasPrefix(comment.Text, "//go:embed ") {
				out = append(out, s.finding(comment, "comment"))
			}
		}
	}
	return out
}

func dotImportGuard(s source) []string {
	var out []string
	for _, spec := range s.file.Imports {
		if spec.Name != nil && spec.Name.Name == "." {
			out = append(out, s.finding(spec, "dot import"))
		}
	}
	return out
}

func goroutineGuard(s source) []string {
	var out []string
	ast.Inspect(s.file, func(node ast.Node) bool {
		if statement, ok := node.(*ast.GoStmt); ok && s.library() {
			out = append(out, s.finding(statement, "bare go statement"))
		}
		return true
	})
	return out
}

func calls(importPath string, names ...string) guard {
	return func(s source) []string {
		var out []string
		if !s.library() {
			return out
		}
		local := s.importNames(importPath)
		ast.Inspect(s.file, func(node ast.Node) bool {
			selector, ok := node.(*ast.SelectorExpr)
			if !ok || !slices.Contains(names, selector.Sel.Name) {
				return true
			}
			if pkg, isName := selector.X.(*ast.Ident); isName && slices.Contains(local, pkg.Name) {
				out = append(out, s.finding(node, importPath+"."+selector.Sel.Name))
			}
			return true
		})
		return out
	}
}

func TestArchitecture(t *testing.T) {
	t.Parallel()
	clean := loadTree(t)
	for _, name := range []string{mainDir + "main.go", "internal/browser/browser.go"} {
		if clean[name] == "" {
			t.Errorf("%s is gone, so the guards may check nothing", name)
		}
	}
	for name, check := range guards() {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			for _, finding := range clean.findings(t, check) {
				t.Error(finding)
			}
		})
	}
}

type plant struct {
	guard string
	file  string
	text  string
	want  string
}

func plants() map[string]plant {
	const (
		library = "internal/browser/planted.go"
		tests   = "internal/browser/planted_test.go"
		main    = mainDir + "planted.go"
		clock   = "package x\n\nimport \"time\"\n\n"
		context = "package x\n\nimport \"context\"\n\n"
		start   = "package x\n\nfunc x() { go x() }\n"
	)
	return map[string]plant{
		"comment":         {"comments", library, "package x\n\n// x\n", "planted.go:3: comment"},
		"block comment":   {"comments", main, "package x\n\n/* x */\n", "planted.go:3: comment"},
		"test comment":    {"comments", tests, "package x\n\n// x\n", "planted_test.go:3: comment"},
		"nolint":          {"comments", library, "package x\n\nvar x = 1 //nolint:mnd\n", "planted.go:3: comment"},
		"generate":        {"comments", library, "package x\n\n//go:generate x\n", "planted.go:3: comment"},
		"embed":           {"comments", library, "package x\n\n//go:embed x\nvar x string\n", ""},
		"dot import":      {"dot imports", library, "package x\n\nimport . \"time\"\n", "planted.go:3: dot import"},
		"goroutine":       {"goroutines", library, start, "planted.go:3: bare go statement"},
		"main goroutine":  {"goroutines", main, start, ""},
		"test goroutine":  {"goroutines", tests, start, ""},
		"background":      {"contexts", library, context + "var x = context.Background()\n", "context.Background"},
		"todo":            {"contexts", library, context + "var x = context.TODO()\n", "context.TODO"},
		"main background": {"contexts", main, context + "var x = context.Background()\n", ""},
		"now":             {"clock", library, clock + "var x = time.Now\n", "time.Now"},
		"since":           {"clock", library, clock + "var x = time.Since\n", "time.Since"},
		"until":           {"clock", library, clock + "var x = time.Until\n", "time.Until"},
		"renamed import":  {"clock", library, "package x\n\nimport t \"time\"\n\nvar x = t.Now\n", "time.Now"},
		"two imports": {
			"clock",
			library,
			"package x\n\nimport \"time\"\nimport t \"time\"\n\nvar x = t.Now\n",
			"time.Now",
		},
		"another package":  {"clock", library, "package x\n\nvar x = time.Now\n", ""},
		"main clock":       {"clock", main, clock + "var x = time.Now\n", ""},
		"test clock":       {"clock", tests, clock + "var x = time.Now\n", ""},
		"sleep":            {"sleeps", library, clock + "func x() { time.Sleep(1) }\n", "time.Sleep"},
		"sleep in a value": {"sleeps", library, clock + "var x = time.Sleep\n", "time.Sleep"},
	}
}

func TestGuardsFindPlantedViolations(t *testing.T) {
	t.Parallel()
	caught := map[string]bool{}
	for name, p := range plants() {
		caught[p.guard] = caught[p.guard] || p.want != ""
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			found := tree{p.file: p.text}.findings(t, guards()[p.guard])
			switch {
			case p.want == "" && len(found) > 0:
				t.Errorf("found %q in allowed code", found)
			case p.want != "" && (len(found) != 1 || !strings.Contains(found[0], p.want)):
				t.Errorf("found %q, want %q", found, p.want)
			}
		})
	}
	for name := range guards() {
		if !caught[name] {
			t.Errorf("the guard %q has no planted violation", name)
		}
	}
}

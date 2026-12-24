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
	"regexp"
	"slices"
	"strings"
	"testing"
)

const (
	moduleRoot = "../.."
	brokerDir  = "internal/broker"
	schemaFile = brokerDir + "/schema.sql"
	agentsFile = "AGENTS.md"
	claudeFile = "CLAUDE.md"
	classFile  = "inventory/class-map.md"
	stateFile  = "inventory/state.md"
	errorFile  = "inventory/errors.md"
	effectFile = "inventory/effects.md"
)

type tree struct {
	files map[string]string
	links map[string]string
}

func (t tree) clone() tree {
	return tree{files: maps.Clone(t.files), links: maps.Clone(t.links)}
}

func loadTree(tb testing.TB) tree {
	tb.Helper()
	t := tree{files: map[string]string{}, links: map[string]string{}}
	err := filepath.WalkDir(moduleRoot, func(name string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(moduleRoot, name)
		if err != nil {
			return err
		}
		switch {
		case entry.IsDir() && rel == "vendor":
			return filepath.SkipDir
		case entry.IsDir():
			return nil
		case entry.Type()&fs.ModeSymlink != 0:
			t.links[rel], err = os.Readlink(name)
			return err
		}
		data, err := os.ReadFile(name)
		t.files[rel] = string(data)
		return err
	})
	if err != nil {
		tb.Fatal(err)
	}
	return t
}

func (t tree) names(match func(string) bool) []string {
	var out []string
	for _, name := range slices.Sorted(maps.Keys(t.files)) {
		if match(name) {
			out = append(out, name)
		}
	}
	return out
}

func isTest(name string) bool { return strings.HasSuffix(name, "_test.go") }

func isProduction(name string) bool { return path.Ext(name) == ".go" && !isTest(name) }

type source struct {
	name string
	fset *token.FileSet
	file *ast.File
}

func (s source) at(node ast.Node) string {
	return fmt.Sprintf("%s:%d", s.name, s.fset.Position(node.Pos()).Line)
}

func (s source) importName(importPath string) string {
	for _, spec := range s.file.Imports {
		if spec.Path.Value != `"`+importPath+`"` {
			continue
		}
		if spec.Name != nil {
			return spec.Name.Name
		}
		return path.Base(importPath)
	}
	return ""
}

func (t tree) sources(match func(string) bool) []source {
	var out []source
	for _, name := range t.names(match) {
		fset := token.NewFileSet()
		file, err := parser.ParseFile(fset, name, t.files[name], parser.ParseComments|parser.SkipObjectResolution)
		if err != nil {
			panic(err)
		}
		out = append(out, source{name, fset, file})
	}
	return out
}

func (t tree) section(name, title string) string {
	_, after, _ := strings.Cut(t.files[name], "\n## "+title+"\n")
	body, _, _ := strings.Cut(after, "\n## ")
	return body
}

func (t tree) listed(name, title string) []string {
	var out []string
	for _, row := range regexp.MustCompile("(?m)^\\| `([^`]+)` \\|").FindAllStringSubmatch(t.section(name, title), -1) {
		out = append(out, row[1])
	}
	return out
}

func differences(kind, inventory string, code, documented []string) []string {
	var out []string
	if len(code) == 0 {
		out = append(out, kind+": nothing found in the code")
	}
	for _, name := range code {
		if !slices.Contains(documented, name) {
			out = append(out, fmt.Sprintf("%s %s is missing from %s", kind, name, inventory))
		}
	}
	seen := map[string]bool{}
	for _, name := range documented {
		if !slices.Contains(code, name) {
			out = append(out, fmt.Sprintf("%s %s in %s is not in the code", kind, name, inventory))
		}
		if seen[name] {
			out = append(out, fmt.Sprintf("%s %s is listed twice in %s", kind, name, inventory))
		}
		seen[name] = true
	}
	return out
}

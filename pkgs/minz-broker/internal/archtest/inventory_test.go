package archtest_test

import (
	"fmt"
	"go/ast"
	"go/types"
	"path"
	"regexp"
	"slices"
	"strings"
)

func inventories() []string { return []string{classFile, stateFile, errorFile, effectFile} }

func moduleGuard(t tree) []string {
	return differences("module", classFile, t.names(isProduction), t.listed(classFile, "Modules"))
}

type member struct {
	name  string
	state bool
}

func isMutex(kind string) bool { return kind == "sync.Mutex" || kind == "sync.RWMutex" }

func holdsState(kind string) bool {
	for _, part := range []string{"atomic.", "chan ", "map["} {
		if strings.Contains(kind, part) {
			return true
		}
	}
	return false
}

func members(spec *ast.TypeSpec) []member {
	var out []member
	fields, ok := spec.Type.(*ast.StructType)
	if !ok {
		return nil
	}
	guarded := false
	for _, field := range fields.Fields.List {
		kind := types.ExprString(field.Type)
		for _, name := range field.Names {
			out = append(out, member{name.Name, !isMutex(kind) && (guarded || holdsState(kind))})
		}
		guarded = guarded || isMutex(kind)
	}
	return out
}

type index struct {
	types   []string
	state   []string
	symbols map[string]bool
}

func (x *index) addSpec(pkg string, spec ast.Spec) {
	switch s := spec.(type) {
	case *ast.TypeSpec:
		name := pkg + "." + s.Name.Name
		x.types = append(x.types, name)
		x.symbols[name] = true
		for _, m := range members(s) {
			x.symbols[name+"."+m.name] = true
			if m.state {
				x.state = append(x.state, name+"."+m.name)
			}
		}
	case *ast.ValueSpec:
		for _, name := range s.Names {
			x.symbols[pkg+"."+name.Name] = true
		}
	}
}

func receiver(fn *ast.FuncDecl) string {
	if fn.Recv == nil {
		return ""
	}
	return strings.TrimPrefix(types.ExprString(fn.Recv.List[0].Type), "*") + "."
}

func newIndex(t tree) index {
	x := index{symbols: map[string]bool{}}
	for _, s := range t.sources(isProduction) {
		pkg := s.file.Name.Name
		for _, decl := range s.file.Decls {
			switch d := decl.(type) {
			case *ast.FuncDecl:
				x.symbols[pkg+"."+receiver(d)+d.Name.Name] = true
			case *ast.GenDecl:
				for _, spec := range d.Specs {
					x.addSpec(pkg, spec)
				}
			}
		}
	}
	slices.Sort(x.types)
	return x
}

func typeGuard(t tree) []string {
	return differences("type", classFile, newIndex(t).types, t.listed(classFile, "Types"))
}

func memoryGuard(t tree) []string {
	x := newIndex(t)
	documented := t.listed(stateFile, "In-memory state")
	var out []string
	if len(x.state) == 0 {
		out = append(out, "in-memory state: nothing found in the code")
	}
	for _, name := range x.state {
		if !slices.Contains(documented, name) {
			out = append(out, "in-memory state "+name+" is missing from "+stateFile)
		}
	}
	return out
}

func referenceGuard(t tree) []string {
	x := newIndex(t)
	pattern := regexp.MustCompile("`((?:broker|canon|systemd|main)\\.[A-Za-z][\\w.]*)`")
	var out []string
	for _, name := range append(inventories(), agentsFile) {
		for _, found := range pattern.FindAllStringSubmatch(t.files[name], -1) {
			if !x.symbols[found[1]] {
				out = append(out, name+" names "+found[1]+", which is not in the code")
			}
		}
	}
	return out
}

func tables(t tree) []string {
	var out []string
	for _, found := range regexp.MustCompile(`(?m)^CREATE TABLE (\w+)`).FindAllStringSubmatch(t.files[schemaFile], -1) {
		out = append(out, found[1])
	}
	return out
}

func tableGuard(t tree) []string {
	return differences("table", stateFile, tables(t), t.listed(stateFile, "Tables"))
}

func reservedGuard(t tree) []string {
	used := map[string]bool{}
	statement := regexp.MustCompile(`(?i)\b(?:FROM|INTO|UPDATE|JOIN)\s+(\w+)`)
	for _, s := range t.sources(isProduction) {
		for _, text := range s.strings() {
			for _, found := range statement.FindAllStringSubmatch(text, -1) {
				used[found[1]] = true
			}
		}
	}
	var unused []string
	for _, table := range tables(t) {
		if !used[table] {
			unused = append(unused, table)
		}
	}
	var documented []string
	for _, name := range t.listed(stateFile, "Reserved for later phases") {
		if slices.Contains(tables(t), name) {
			documented = append(documented, name)
		}
	}
	return differences("reserved table", stateFile, unused, documented)
}

func sentinels(t tree) []string {
	var out []string
	inspect(t.sources(isProduction), func(s source, node ast.Node) string {
		spec, ok := node.(*ast.ValueSpec)
		if !ok {
			return ""
		}
		for _, name := range spec.Names {
			if regexp.MustCompile(`^[eE]rr[A-Z]`).MatchString(name.Name) {
				out = append(out, s.file.Name.Name+"."+name.Name)
			}
		}
		return ""
	})
	slices.Sort(out)
	return out
}

func sentinelGuard(t tree) []string {
	return differences("sentinel", errorFile, sentinels(t), t.listed(errorFile, "Sentinels"))
}

type eventConstant struct{ name, value string }

func events(t tree) []eventConstant {
	var out []eventConstant
	inspect(t.sources(isProduction), func(_ source, node ast.Node) string {
		spec, ok := node.(*ast.ValueSpec)
		if !ok || spec.Type == nil || types.ExprString(spec.Type) != "eventName" {
			return ""
		}
		for i, name := range spec.Names {
			out = append(out, eventConstant{name.Name, literalText(spec.Values[i])})
		}
		return ""
	})
	return out
}

func eventGuard(t tree) []string {
	var values []string
	for _, e := range events(t) {
		values = append(values, e.value)
	}
	out := differences("event", errorFile, values, t.listed(errorFile, "Events"))
	return append(out, inspect(t.sources(isProduction), func(_ source, node ast.Node) string {
		pair, ok := node.(*ast.KeyValueExpr)
		if !ok {
			return ""
		}
		if key, named := pair.Key.(*ast.Ident); named && key.Name == "name" && literalText(pair.Value) != "" {
			return "an event name without a constant"
		}
		return ""
	})...)
}

func testsOf(t tree, dir string) string {
	var out strings.Builder
	for _, name := range t.names(isTest) {
		if path.Dir(name) == dir {
			out.WriteString(t.files[name])
		}
	}
	return out.String()
}

func mentions(text, word string) bool {
	return regexp.MustCompile(`\b` + regexp.QuoteMeta(word) + `\b`).MatchString(text)
}

func coverageGuard(t tree) []string {
	var out []string
	dirs := map[string]string{"broker": brokerDir, "canon": "internal/canon", "systemd": "internal/systemd"}
	for _, name := range sentinels(t) {
		pkg, symbol, _ := strings.Cut(name, ".")
		if !mentions(testsOf(t, dirs[pkg]), symbol) {
			out = append(out, "sentinel "+name+" has no test")
		}
	}
	tests := testsOf(t, brokerDir)
	for _, e := range events(t) {
		if !mentions(tests, e.name) {
			out = append(out, "event "+e.value+" has no test")
		}
	}
	return out
}

func namedTestGuard(t tree) []string {
	known := map[string]bool{}
	inspect(t.sources(isTest), func(_ source, node ast.Node) string {
		if fn, ok := node.(*ast.FuncDecl); ok && fn.Recv == nil {
			known[fn.Name.Name] = true
		}
		return ""
	})
	var out []string
	for _, name := range append(inventories(), agentsFile) {
		found := regexp.MustCompile(`\b(?:Test|Fuzz)[A-Z]\w+`).FindAllString(t.files[name], -1)
		if len(found) == 0 && name != agentsFile {
			out = append(out, name+" names no test")
		}
		for _, test := range found {
			if !known[test] {
				out = append(out, name+" names "+test+", which does not exist")
			}
		}
	}
	return out
}

func proseGuard(t tree) []string {
	const longest = 80
	var out []string
	for _, name := range inventories() {
		if t.files[name] == "" {
			out = append(out, name+" is gone")
		}
		if found := regexp.MustCompile(`(?i)\.\w+:\d+|\blines? \d+`).FindString(t.files[name]); found != "" {
			out = append(out, fmt.Sprintf("%s holds the line number %q", name, found))
		}
		for _, row := range regexp.MustCompile(`(?m)^\|(?:.*\|)?[ \t]*\|`).FindAllString(t.files[name], -1) {
			out = append(out, fmt.Sprintf("%s has an empty cell in %q", name, row))
		}
	}
	for _, title := range []string{"Problem classes ruled out"} {
		if t.section(classFile, title) == "" {
			out = append(out, classFile+" lacks the section "+title)
		}
	}
	if n := strings.Count(t.files[agentsFile], "\n"); n == 0 || n > longest {
		out = append(out, fmt.Sprintf("%s has %d lines, the limit is %d", agentsFile, n, longest))
	}
	if t.links[claudeFile] != agentsFile {
		out = append(out, claudeFile+" is not a link to "+agentsFile)
	}
	return out
}

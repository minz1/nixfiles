package archtest_test

import (
	"go/ast"
	"go/token"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

func packages() []string {
	return []string{"cmd/minz-broker", brokerDir, "internal/canon", "internal/systemd"}
}

func packageGuard(t tree) []string {
	var found, out []string
	for _, name := range t.names(isProduction) {
		if dir := path.Dir(name); !slices.Contains(found, dir) {
			found = append(found, dir)
		}
	}
	for _, dir := range packages() {
		if !slices.Contains(found, dir) {
			out = append(out, "package "+dir+" is gone, so its guards check nothing")
		}
	}
	for _, dir := range found {
		if !slices.Contains(packages(), dir) {
			out = append(out, "package "+dir+" is not known to the guards")
		}
	}
	return out
}

func inspect(sources []source, check func(source, ast.Node) string) []string {
	var out []string
	for _, s := range sources {
		ast.Inspect(s.file, func(node ast.Node) bool {
			if node == nil {
				return false
			}
			if message := check(s, node); message != "" {
				out = append(out, s.at(node)+": "+message)
			}
			return true
		})
	}
	return out
}

func goroutineGuard(t tree) []string {
	return inspect(t.sources(isProduction), func(_ source, node ast.Node) string {
		if _, ok := node.(*ast.GoStmt); ok {
			return "bare go statement"
		}
		return ""
	})
}

func selected(s source, node ast.Node, importPath string, names ...string) string {
	sel, ok := node.(*ast.SelectorExpr)
	if !ok || !slices.Contains(names, sel.Sel.Name) {
		return ""
	}
	pkg, ok := sel.X.(*ast.Ident)
	if !ok || pkg.Name != s.importName(importPath) {
		return ""
	}
	return path.Base(importPath) + "." + sel.Sel.Name
}

func libraries(t tree) []source {
	return t.sources(func(name string) bool { return isProduction(name) && !strings.HasPrefix(name, "cmd/") })
}

func contextGuard(t tree) []string {
	return inspect(libraries(t), func(s source, node ast.Node) string {
		return selected(s, node, "context", "Background", "TODO")
	})
}

func clockGuard(t tree) []string {
	return inspect(libraries(t), func(s source, node ast.Node) string {
		return selected(s, node, "time", "Now", "Since", "Until")
	})
}

func sleepGuard(t tree) []string {
	all := t.sources(func(name string) bool { return path.Ext(name) == ".go" })
	return inspect(all, func(s source, node ast.Node) string {
		return selected(s, node, "time", "Sleep")
	})
}

func literalText(node ast.Expr) string {
	switch n := node.(type) {
	case *ast.BasicLit:
		if n.Kind == token.STRING {
			text, err := strconv.Unquote(n.Value)
			if err == nil {
				return text
			}
		}
	case *ast.BinaryExpr:
		return literalText(n.X) + literalText(n.Y)
	case *ast.ParenExpr:
		return literalText(n.X)
	}
	return ""
}

func (s source) strings() map[ast.Node]string {
	out := map[ast.Node]string{}
	ast.Inspect(s.file, func(node ast.Node) bool {
		expr, ok := node.(ast.Expr)
		if !ok {
			return true
		}
		if text := literalText(expr); text != "" {
			out[node] = text
			return false
		}
		return true
	})
	return out
}

type stateWrite struct {
	what string
	home string
}

func statementWrite(text string) stateWrite {
	update := regexp.MustCompile(`(?is)\bUPDATE\s+(?:OR\s+\w+\s+)?requests\s+SET\b(.*)`).FindStringSubmatch(text)
	if update != nil {
		set := regexp.MustCompile(`(?i)\bWHERE\b`).Split(update[1], 2)[0]
		if regexp.MustCompile(`(?i)\b(state|outcome)\b\s*(=|,|\))`).MatchString(set) {
			return stateWrite{"UPDATE of the request state", "transition"}
		}
	}
	if regexp.MustCompile(`(?is)\b(INSERT|REPLACE)\b[\w\s]*\bINTO\s+requests\b`).MatchString(text) {
		return stateWrite{"INSERT of a request", "insertRequest"}
	}
	return stateWrite{}
}

func names(expr ast.Expr, field string) bool {
	switch e := expr.(type) {
	case *ast.SelectorExpr:
		return e.Sel.Name == field || names(e.X, field)
	case *ast.StarExpr:
		return names(e.X, field)
	}
	return false
}

func nodeWrite(node ast.Node) stateWrite {
	switch n := node.(type) {
	case *ast.AssignStmt:
		if slices.ContainsFunc(n.Lhs, func(e ast.Expr) bool { return names(e, "phase") }) {
			return stateWrite{"assignment to a request phase", "transition"}
		}
	case *ast.UnaryExpr:
		if n.Op == token.AND && names(n.X, "phase") {
			return stateWrite{"address of a request phase", "scanRequest"}
		}
	case *ast.KeyValueExpr:
		if key, ok := n.Key.(*ast.Ident); ok && key.Name == "phase" {
			return stateWrite{"request literal with a phase", "draftRequest"}
		}
	case ast.Expr:
		return statementWrite(literalText(n))
	}
	return stateWrite{}
}

func (s source) stateWrites(decl ast.Decl) []string {
	var out []string
	ast.Inspect(decl, func(node ast.Node) bool {
		if node == nil {
			return false
		}
		write := nodeWrite(node)
		if write.home == "" {
			return true
		}
		if fn, ok := decl.(*ast.FuncDecl); ok && path.Dir(s.name) == brokerDir && fn.Name.Name == write.home {
			out = append(out, write.home)
		} else {
			out = append(out, s.at(node)+": "+write.what+" outside "+write.home)
		}
		return true
	})
	return out
}

func requestStateGuard(t tree) []string {
	var out []string
	homes := map[string]bool{}
	for _, s := range t.sources(isProduction) {
		for _, decl := range s.file.Decls {
			for _, found := range s.stateWrites(decl) {
				if strings.Contains(found, " ") {
					out = append(out, found)
				} else {
					homes[found] = true
				}
			}
		}
	}
	for _, home := range []string{"transition", "insertRequest", "scanRequest", "draftRequest"} {
		if !homes[home] {
			out = append(out, home+" does not write the request state any more, so this guard checks nothing")
		}
	}
	return out
}

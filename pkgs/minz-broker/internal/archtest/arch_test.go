package archtest_test

import (
	"maps"
	"slices"
	"strings"
	"testing"
)

type guard func(tree) []string

func guards() map[string]guard {
	return map[string]guard{
		"packages":      packageGuard,
		"comments":      commentGuard,
		"goroutines":    goroutineGuard,
		"contexts":      contextGuard,
		"clock":         clockGuard,
		"sleeps":        sleepGuard,
		"request state": requestStateGuard,
		"modules":       moduleGuard,
		"types":         typeGuard,
		"memory":        memoryGuard,
		"references":    referenceGuard,
		"tables":        tableGuard,
		"reserved":      reservedGuard,
		"sentinels":     sentinelGuard,
		"events":        eventGuard,
		"coverage":      coverageGuard,
		"named tests":   namedTestGuard,
		"prose":         proseGuard,
	}
}

func TestArchitecture(t *testing.T) {
	t.Parallel()
	clean := loadTree(t)
	for name, check := range guards() {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			for _, finding := range check(clean) {
				t.Error(finding)
			}
		})
	}
}

type plant struct {
	guard string
	file  string
	old   string
	text  string
	want  string
}

func plants() map[string]plant {
	const (
		web   = brokerDir + "/web.go"
		store = brokerDir + "/store.go"
		main  = "cmd/minz-broker/main.go"
		tests = brokerDir + "/state_internal_test.go"
	)
	added := func(guard, file, text, want string) plant {
		return plant{guard: guard, file: file, text: text, want: want}
	}
	return map[string]plant{
		"new package":  added("packages", "internal/other/other.go", "package other\n", "internal/other is not known"),
		"go comment":   added("comments", web, "// x\n", "web.go:"),
		"nolint":       added("comments", web, "var x = 1 //nolint:mnd\n", "web.go:"),
		"test comment": added("comments", tests, "/* x */\n", "state_internal_test.go:"),
		"sql comment":  added("comments", schemaFile, "-- x\n", "schema.sql:"),
		"sql block":    added("comments", schemaFile, "SELECT '--' /* x */;\n", "schema.sql:"),
		"js comment":   added("comments", brokerDir+"/web/app.js", "f(\"//\"); // x\n", "app.js:"),
		"css comment":  added("comments", brokerDir+"/web/app.css", "/* x */\n", "app.css:"),
		"html comment": added("comments", brokerDir+"/web/ui.html", "<!-- x -->\n", "ui.html:"),
		"yml comment":  added("comments", ".golangci.yml", "x: 'a # b' # c\n", ".golangci.yml:"),
		"nix comment":  added("comments", "default.nix", "\"#\" # x\n", "default.nix:"),
		"embed typo":   added("comments", store, "//go:generate x\n", "store.go:"),

		"goroutine":         added("goroutines", web, "func x() { go x() }\n", "web.go:"),
		"goroutine in main": added("goroutines", main, "func x() { go x() }\n", "main.go:"),
		"background":        added("contexts", web, "var x = context.Background()\n", "context.Background"),
		"todo, renamed": added("contexts", "internal/canon/x.go",
			"package canon\n\nimport c \"context\"\n\nvar x = c.TODO()\n", "context.TODO"),
		"now":           added("clock", web, "var x = time.Now\n", "time.Now"),
		"since":         added("clock", web, "func x(t time.Time) any { return time.Since(t) }\n", "time.Since"),
		"sleep":         added("sleeps", tests, "func x() { time.Sleep(1) }\n", "time.Sleep"),
		"sleep in main": added("sleeps", main, "func x() { time.Sleep(1) }\n", "time.Sleep"),

		"state update": added(
			"request state",
			web,
			"const x = `UPDATE requests SET notified = 1, state = 'approved'`\n",
			"UPDATE of",
		),
		"split update": added(
			"request state",
			store,
			"const x = \"UPDATE requests \" + \"SET outcome = 'ok' WHERE 1\"\n",
			"UPDATE of",
		),
		"row update": added("request state", web,
			"const x = \"UPDATE requests SET (state, outcome) = ('executed', 'ok')\"\n", "UPDATE of"),
		"state insert": added(
			"request state",
			web,
			"const x = `INSERT OR REPLACE INTO requests VALUES (1)`\n",
			"INSERT of",
		),
		"phase": added(
			"request state",
			web,
			"func x(r *request) { r.phase.state = stateApproved }\n",
			"assignment",
		),
		"phase pointer": added("request state", web, "func x(r *request) *phase { return &r.phase }\n", "address"),
		"phase literal": added(
			"request state",
			web,
			"var x = request{phase: phase{state: stateApproved}}\n",
			"literal",
		),
		"no transition": {
			"request state",
			brokerDir + "/state.go",
			"transition(ctx",
			"move(ctx",
			"outside transition",
		},
		"new module": added("modules", web[:len(web)-3]+"2.go", "package broker\n", "web2.go is missing"),
		"new type":   added("types", web, "type ghost struct{}\n", "broker.ghost is missing"),
		"new state": added(
			"memory",
			web,
			"type ghost struct{ seen map[string]bool }\n",
			"broker.ghost.seen is missing",
		),
		"guarded state": added(
			"memory",
			web,
			"type ghost struct {\n\tmu sync.Mutex\n\tn int\n}\n",
			"broker.ghost.n is missing",
		),
		"old symbol":     added("references", effectFile, "`broker.Broker.ghost`\n", "broker.Broker.ghost"),
		"new table":      added("tables", schemaFile, "CREATE TABLE ghosts (id TEXT);\n", "ghosts is missing"),
		"new unused":     added("reserved", schemaFile, "CREATE TABLE ghosts (id TEXT);\n", "ghosts is missing"),
		"used at last":   added("reserved", web, "const x = `SELECT 1 FROM manifests`\n", "manifests in"),
		"new sentinel":   added("sentinels", web, "var errGhost = errors.New(\"x\")\n", "broker.errGhost is missing"),
		"new event":      added("events", web, "const eventGhost eventName = \"ghost\"\n", "event ghost is missing"),
		"loose event":    added("events", web, "var x = event{name: \"ghost\"}\n", "without a constant"),
		"untested":       added("coverage", web, "var errGhost = errors.New(\"x\")\n", "broker.errGhost has no test"),
		"untested event": added("coverage", web, "const eventGhost eventName = \"ghost\"\n", "event ghost has no test"),
		"missing test":   added("named tests", effectFile, "TestGhost\n", "TestGhost"),
		"line number":    added("prose", stateFile, "see store.go:12\n", "line number"),
		"empty cell":     added("prose", effectFile, "| x | |\n", "empty cell"),
		"long guide":     added("prose", agentsFile, strings.Repeat("x\n", 80), "the limit is 80"),
	}
}

func (p plant) apply(clean tree) tree {
	planted := clean.clone()
	if p.old == "" {
		planted.files[p.file] += p.text
		return planted
	}
	planted.files[p.file] = strings.Replace(planted.files[p.file], p.old, p.text, 1)
	return planted
}

func mustFind(t *testing.T, name, want string, planted tree) {
	t.Helper()
	found := guards()[name](planted)
	if !slices.ContainsFunc(found, func(finding string) bool { return strings.Contains(finding, want) }) {
		t.Errorf("the guard %q found %q, want %q", name, found, want)
	}
}

func TestGuardsFindPlantedViolations(t *testing.T) {
	t.Parallel()
	clean := loadTree(t)
	used := map[string]bool{}
	for name, p := range plants() {
		used[p.guard] = true
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			mustFind(t, p.guard, p.want, p.apply(clean))
		})
	}
	for _, name := range slices.Sorted(maps.Keys(guards())) {
		if !used[name] {
			t.Errorf("the guard %q has no planted violation", name)
		}
	}
}

func TestGuardsNoticeMissingTargets(t *testing.T) {
	t.Parallel()
	clean := loadTree(t)
	without := func(prefix string) tree {
		out := clean.clone()
		maps.DeleteFunc(out.files, func(name, _ string) bool { return strings.HasPrefix(name, prefix) })
		maps.DeleteFunc(out.links, func(name, _ string) bool { return strings.HasPrefix(name, prefix) })
		return out
	}
	for _, dir := range packages() {
		mustFind(t, "packages", "package "+dir+" is gone", without(dir+"/"))
	}
	for _, name := range inventories() {
		mustFind(t, "prose", name+" is gone", without(name))
	}
	for file, extension := range map[string]string{
		".golangci.yml": ".yml", "default.nix": ".nix", schemaFile: ".sql", brokerDir + "/web/app.js": ".js",
		brokerDir + "/web/app.css": ".css", brokerDir + "/web/ui.html": ".html",
	} {
		mustFind(t, "comments", "extension "+extension, without(file))
	}
	mustFind(t, "prose", "is not a link", without(claudeFile))
	mustFind(t, "prose", "has 0 lines", without(agentsFile))
	mustFind(t, "request state", "transition does not write", without(brokerDir+"/state.go"))
	for guard, want := range map[string]string{
		"modules": "module: nothing", "types": "type: nothing", "memory": "in-memory state: nothing",
		"tables": "table: nothing", "sentinels": "sentinel: nothing", "events": "event: nothing",
	} {
		mustFind(t, guard, want, tree{})
	}
}

func TestInventoriesHaveNoStaleRows(t *testing.T) {
	t.Parallel()
	clean := loadTree(t)
	for guard, p := range map[string]plant{
		"modules":   {file: classFile, old: "\n## Types\n", want: "module ghost"},
		"types":     {file: classFile, old: "\n## Problem classes ruled out\n", want: "type ghost"},
		"tables":    {file: stateFile, old: "\n## Request state\n", want: "table ghost"},
		"sentinels": {file: errorFile, old: "\n## Events\n", want: "sentinel ghost"},
		"events":    {file: errorFile, old: "\n## How errors travel\n", want: "event ghost"},
	} {
		p.text = "| `ghost` | x |\n" + p.old
		mustFind(t, guard, p.want, p.apply(clean))
	}
}

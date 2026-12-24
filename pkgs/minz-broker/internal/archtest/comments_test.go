package archtest_test

import (
	"fmt"
	"path"
	"strings"
)

type syntax struct {
	quotes  []string
	markers []string
	spaced  bool
}

func syntaxes() map[string]syntax {
	return map[string]syntax{
		".sql":  {quotes: []string{"'", `"`}, markers: []string{"--", "/*"}},
		".js":   {quotes: []string{"'", `"`, "`"}, markers: []string{"//", "/*"}},
		".css":  {quotes: []string{"'", `"`}, markers: []string{"/*"}},
		".yml":  {quotes: []string{"'", `"`}, markers: []string{"#"}, spaced: true},
		".nix":  {quotes: []string{"''", `"`}, markers: []string{"#", "/*"}},
		".html": {markers: []string{"<!--", "{{/*", "{{- /*"}},
	}
}

func prefix(text string, candidates []string) string {
	for _, c := range candidates {
		if strings.HasPrefix(text, c) {
			return c
		}
	}
	return ""
}

func quoted(text, quote string) int {
	for i := len(quote); i < len(text); i++ {
		if text[i] == '\\' {
			i++
			continue
		}
		if strings.HasPrefix(text[i:], quote) {
			return i + len(quote)
		}
	}
	return len(text)
}

func (s syntax) commentLines(text string) []int {
	var out []int
	for i := 0; i < len(text); {
		rest := text[i:]
		if s.spaced && i > 0 && !strings.ContainsRune(" \t\n[{(,", rune(text[i-1])) {
			i++
			continue
		}
		if quote := prefix(rest, s.quotes); quote != "" {
			i += quoted(rest, quote)
			continue
		}
		if prefix(rest, s.markers) != "" {
			out = append(out, strings.Count(text[:i], "\n")+1)
			line, _, _ := strings.Cut(rest, "\n")
			i += len(line)
			continue
		}
		i++
	}
	return out
}

func commentGuard(t tree) []string {
	var out []string
	for _, s := range t.sources(func(name string) bool { return path.Ext(name) == ".go" }) {
		for _, group := range s.file.Comments {
			for _, comment := range group.List {
				if !strings.HasPrefix(comment.Text, "//go:embed ") {
					out = append(out, s.at(comment)+": comment")
				}
			}
		}
	}
	for extension, rules := range syntaxes() {
		names := t.names(func(name string) bool { return path.Ext(name) == extension })
		if len(names) == 0 {
			out = append(out, "nothing to check with the extension "+extension)
		}
		for _, name := range names {
			for _, line := range rules.commentLines(t.files[name]) {
				out = append(out, fmt.Sprintf("%s:%d: comment", name, line))
			}
		}
	}
	return out
}

package ntfy

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func publish(s *Server, password, body string) int {
	r := httptest.NewRequest(http.MethodPost, "/", strings.NewReader(body))
	r.SetBasicAuth("broker", password)
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, r)
	return w.Code
}

func recorded(t *testing.T, s *Server) []Message {
	t.Helper()
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/lab/messages", http.NoBody))
	var out []Message
	if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func TestRecord(t *testing.T) {
	t.Parallel()
	s := New("approvals", "broker", "secret", func() time.Time { return time.Unix(7, 0) })
	if got := recorded(t, s); len(got) != 0 {
		t.Errorf("starts with %+v", got)
	}
	for _, c := range []struct {
		password, body string
		code           int
	}{
		{"secret", `{"topic":"approvals","title":"one","message":"m","click":"c"}`, http.StatusOK},
		{"wrong", `{"topic":"approvals"}`, http.StatusForbidden},
		{"secret", `{"topic":"other"}`, http.StatusForbidden},
		{"secret", `{`, http.StatusBadRequest},
		{"secret", `{"topic":"approvals","title":"two","id":"forged","username":"forged"}`, http.StatusOK},
	} {
		if got := publish(s, c.password, c.body); got != c.code {
			t.Errorf("%s as %s: %d, want %d", c.body, c.password, got, c.code)
		}
	}
	got := recorded(t, s)
	first := Message{
		ID: "lab1", Time: 7, Event: "message", Topic: "approvals", Title: "one", Message: "m", Click: "c",
		Username: "broker",
	}
	if len(got) != 2 || got[0] != first || got[1].ID != "lab2" || got[1].Username != "broker" {
		t.Errorf("recorded %+v", got)
	}
}

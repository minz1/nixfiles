package broker

import (
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

type statusCase struct {
	err  error
	code int
}

func statusCases() map[string]statusCase {
	return map[string]statusCase{
		"errAltered":       {errAltered, http.StatusForbidden},
		"errAssertion":     {errAssertion, http.StatusForbidden},
		"errBody":          {errBody, http.StatusBadRequest},
		"errBusy":          {errBusy, http.StatusServiceUnavailable},
		"errCeremony":      {errCeremony, http.StatusForbidden},
		"errConflict":      {errConflict, http.StatusConflict},
		"errCounter":       {errCounter, http.StatusForbidden},
		"errDenied":        {errDenied, http.StatusForbidden},
		"errFrozen":        {errFrozen, http.StatusConflict},
		"errNoCertificate": {errNoCertificate, http.StatusInternalServerError},
		"errNoPasskey":     {errNoPasskey, http.StatusConflict},
		"errNoSession":     {errNoSession, http.StatusUnauthorized},
		"errNotFound":      {errNotFound, http.StatusNotFound},
		"errNotFrozen":     {errNotFrozen, http.StatusConflict},
		"errNotPending":    {errNotPending, http.StatusConflict},
		"errOpen":          {errOpen, http.StatusConflict},
		"errQueueFull":     {errQueueFull, http.StatusInternalServerError},
		"errReason":        {errReason, http.StatusBadRequest},
		"errRowCount":      {errRowCount, http.StatusInternalServerError},
		"errSignIn":        {errSignIn, http.StatusForbidden},
		"errStale":         {errStale, http.StatusConflict},
		"errStopping":      {errStopping, http.StatusInternalServerError},
	}
}

func TestEverySentinelHasOneStatus(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	documented := string(must(os.ReadFile("../../inventory/errors.md")))
	if n := strings.Count(documented, "| `broker.err"); n != len(statusCases()) {
		t.Errorf("the inventory lists %d broker sentinels, this test %d", n, len(statusCases()))
	}
	for name, c := range statusCases() {
		if row := fmt.Sprintf("| `broker.%s` | %d |", name, c.code); !strings.Contains(documented, row) {
			t.Errorf("the inventory lacks %q", row)
		}
		wrapped := fmt.Errorf("%w: private text", c.err)
		before := len(f.events(eventInternalError))
		code, message := f.b.explain(httptest.NewRequest(http.MethodGet, "/x", nil), wrapped)
		logged := len(f.events(eventInternalError)) - before
		if code != c.code || status(c.err) != c.code {
			t.Errorf("%s: status %d, want %d", name, code, c.code)
		}
		if code == http.StatusInternalServerError {
			if message != internalError || logged != 1 {
				t.Errorf("%s: %q was shown, %d log lines", name, message, logged)
			}
		} else if message != wrapped.Error() || logged != 0 {
			t.Errorf("%s: %q was shown, %d log lines", name, message, logged)
		}
	}
	if got := status(errors.New("other")); got != http.StatusInternalServerError {
		t.Errorf("an unknown error has status %d", got)
	}
	if got := status(&http.MaxBytesError{Limit: 1}); got != http.StatusRequestEntityTooLarge {
		t.Errorf("a large body has status %d", got)
	}
}

func TestRefusalsOverHTTP(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	unknown := "/r/" + newID("req_")
	zero := map[string]string{"digest": strings.Repeat("0", 64)}
	mustSee := func(want error, w *httptest.ResponseRecorder) {
		t.Helper()
		if w.Code != status(want) || !strings.Contains(w.Body.String(), want.Error()) {
			t.Errorf("got %d %s, want %d %v", w.Code, w.Body, status(want), want)
		}
	}
	mustSee(errNotFound, c.json(unknown+"/options", zero))
	mustSee(errNotFound, c.form(unknown+"/deny", nil))
	mustSee(errNotFound, c.json("/agents/nobody/unfreeze/options", zero))
	free := map[string]string{"digest": hex.EncodeToString(must(agent{id: ownerID}.digest()))}
	mustSee(errNotFrozen, c.json("/agents/owner/unfreeze/options", free))
	mustSee(errReason, c.form("/requests/noop", url.Values{"reason": {"a\nb"}}))
	path := "/r/" + c.create("")
	mustSee(errStale, c.json(path+"/options", zero))
	mustSee(errStale, c.json(path+"/options", map[string]string{"digest": "not hex"}))
	mustSee(errBody, c.raw(path+"/options", "{}"))
	mustSee(errOpen, c.form("/requests/noop", nil))
	c.form("/agents/owner/freeze", nil)
	mustSee(errNotPending, c.form(path+"/deny", nil))
	mustSee(errStale, c.json("/agents/owner/unfreeze/options", zero))
	mustSee(errFrozen, c.form("/requests/noop", nil))
}

func TestTooManyPendingLogins(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	f.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?1)
		INSERT INTO oidc_transactions SELECT CAST('s' || i AS BLOB), CAST('c' || i AS BLOB), '', '', '/', ?2, ?3 FROM n`,
		maxPendingLogins, f.b.store.generationHash, f.now().Unix()+seconds(loginLifetime))
	if w := f.browser().get("/auth/login"); w.Code != http.StatusServiceUnavailable {
		t.Fatalf("status %d", w.Code)
	}
	if got := f.lastDetail(eventLoginFailed); got != errBusy.Error() {
		t.Fatalf("refused by %q", got)
	}
	f.advance(loginLifetime)
	f.browser().login()
}

func TestStoredListsAreChecked(t *testing.T) {
	t.Parallel()
	for _, targets := range []string{`{}`, `[1]`} {
		if _, err := (request{targets: targets}).hosts(); !errors.Is(err, canon.ErrType) {
			t.Errorf("%s: %v", targets, err)
		}
	}
	if _, err := canonicalObject(`[]`); !errors.Is(err, canon.ErrType) {
		t.Errorf("an array passes as an object: %v", err)
	}
}

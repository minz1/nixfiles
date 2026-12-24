package systemd

import (
	"errors"
	"net"
	"path/filepath"
	"testing"
	"time"
)

func TestSocketNames(t *testing.T) {
	t.Parallel()
	ui := []string{"ui"}
	both := []string{"ui", "api"}
	for name, c := range map[string]struct {
		pid, fds, names string
		expected        []string
		ok              bool
	}{
		"ui":                    {"7", "1", "ui", ui, true},
		"ui and api":            {"7", "2", "ui:api", both, true},
		"any order":             {"7", "2", "api:ui", both, true},
		"no activation":         {"", "", "", ui, false},
		"another process":       {"8", "1", "ui", ui, false},
		"zero descriptors":      {"7", "0", "", ui, false},
		"negative count":        {"7", "-1", "ui", ui, false},
		"unknown name":          {"7", "1", "web", ui, false},
		"systemd default name":  {"7", "1", "broker-ui.socket", ui, false},
		"empty name":            {"7", "1", "", ui, false},
		"other letter case":     {"7", "1", "UI", ui, false},
		"api without being on":  {"7", "2", "ui:api", ui, false},
		"api missing":           {"7", "1", "ui", both, false},
		"ui missing":            {"7", "1", "api", both, false},
		"twice":                 {"7", "2", "ui:ui", ui, false},
		"twice, other missing":  {"7", "2", "ui:ui", both, false},
		"more names than fds":   {"7", "1", "ui:api", both, false},
		"fewer names than fds":  {"7", "2", "ui", ui, false},
		"names variable is off": {"7", "1", "", both, false},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			env := map[string]string{"LISTEN_PID": c.pid, "LISTEN_FDS": c.fds, "LISTEN_FDNAMES": c.names}
			_, err := SocketNames(func(k string) string { return env[k] }, 7, c.expected)
			if c.ok && err != nil {
				t.Fatal(err)
			}
			if !c.ok && !errors.Is(err, ErrSockets) {
				t.Fatalf("got %v", err)
			}
		})
	}
}

func TestNotify(t *testing.T) {
	path := filepath.Join(t.TempDir(), "notify")
	conn, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: path, Net: "unixgram"})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	t.Setenv("NOTIFY_SOCKET", path)
	if err = Notify("READY=1"); err != nil {
		t.Fatal(err)
	}
	if err = conn.SetReadDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 64)
	n, err := conn.Read(buf)
	if err != nil || string(buf[:n]) != "READY=1" {
		t.Fatalf("got %q, %v", buf[:n], err)
	}
	t.Setenv("NOTIFY_SOCKET", "")
	if err = Notify("READY=1"); err != nil {
		t.Fatal(err)
	}
}

package systemd

import (
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"testing"
)

const childVariable = "MINZ_BROKER_TEST_LISTENERS"

type report struct {
	Addresses   map[string]string `json:"addresses"`
	Environment []string          `json:"environment"`
	Inheritable bool              `json:"inheritable"`
	Error       string            `json:"error"`
	IsErr       bool              `json:"is_err"`
}

func TestMain(m *testing.M) {
	expected, child := os.LookupEnv(childVariable)
	if !child {
		os.Exit(m.Run())
	}
	if err := json.NewEncoder(os.Stdout).Encode(inheritAsChild(strings.Fields(expected))); err != nil {
		os.Exit(1)
	}
}

func inheritAsChild(expected []string) report {
	if err := os.Setenv("LISTEN_PID", strconv.Itoa(os.Getpid())); err != nil {
		return report{Error: err.Error()}
	}
	listeners, err := Listeners(expected)
	if err != nil {
		return report{Error: err.Error(), IsErr: errors.Is(err, ErrSockets)}
	}
	out := report{Addresses: map[string]string{}}
	for name, listener := range listeners {
		out.Addresses[name] = listener.Addr().String()
		out.Inheritable = out.Inheritable || inheritable(listener)
	}
	for _, entry := range os.Environ() {
		if strings.HasPrefix(entry, "LISTEN_") {
			out.Environment = append(out.Environment, entry)
		}
	}
	return out
}

func inheritable(listener net.Listener) bool {
	tcp, ok := listener.(*net.TCPListener)
	if !ok {
		return true
	}
	raw, err := tcp.SyscallConn()
	if err != nil {
		return true
	}
	leaks := true
	err = raw.Control(func(fd uintptr) {
		flags, _, errno := syscall.Syscall(syscall.SYS_FCNTL, fd, syscall.F_GETFD, 0)
		leaks = errno != 0 || flags&syscall.FD_CLOEXEC == 0
	})
	return leaks || err != nil
}

func runChild(t *testing.T, expected, names string, files ...*os.File) report {
	t.Helper()
	cmd := exec.CommandContext(t.Context(), os.Args[0])
	cmd.Env = append(os.Environ(),
		childVariable+"="+expected, "LISTEN_FDNAMES="+names, "LISTEN_FDS="+strconv.Itoa(len(files)))
	cmd.ExtraFiles = files
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	var got report
	if err = json.Unmarshal(out, &got); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	return got
}

type fileListener interface {
	net.Listener
	File() (*os.File, error)
}

func socket(t *testing.T, network, address string) (*os.File, string) {
	t.Helper()
	listener, err := net.Listen(network, address)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	source, ok := listener.(fileListener)
	if !ok {
		t.Fatalf("%T has no file", listener)
	}
	file, err := source.File()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { file.Close() })
	return file, listener.Addr().String()
}

func TestListeners(t *testing.T) {
	t.Parallel()
	ui, uiAddress := socket(t, "tcp", "127.0.0.1:0")
	api, apiAddress := socket(t, "tcp", "127.0.0.1:0")
	got := runChild(t, "ui api", "api:ui", api, ui)
	if got.Error != "" || len(got.Addresses) != 2 || got.Addresses["ui"] != uiAddress ||
		got.Addresses["api"] != apiAddress {
		t.Fatalf("got %+v, want ui %s and api %s", got, uiAddress, apiAddress)
	}
	if got.Inheritable || len(got.Environment) != 0 {
		t.Fatalf("a child process would see the sockets: %+v", got)
	}
}

func TestListenersRefuseOtherDescriptors(t *testing.T) {
	t.Parallel()
	regular, err := os.CreateTemp(t.TempDir(), "file")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { regular.Close() })
	tcp, _ := socket(t, "tcp", "127.0.0.1:0")
	unix, _ := socket(t, "unix", t.TempDir()+"/s")
	for name, c := range map[string]struct {
		names string
		files []*os.File
		want  string
	}{
		"regular file":  {"ui", []*os.File{regular}, `socket "ui": `},
		"unix socket":   {"ui", []*os.File{unix}, `socket "ui" is not TCP`},
		"unknown name":  {"web", []*os.File{tcp}, "unexpected socket"},
		"no descriptor": {"", nil, "LISTEN_FDS"},
	} {
		got := runChild(t, "ui", c.names, c.files...)
		if !got.IsErr || !strings.Contains(got.Error, c.want) {
			t.Errorf("%s: got %+v, want %q", name, got, c.want)
		}
	}
}

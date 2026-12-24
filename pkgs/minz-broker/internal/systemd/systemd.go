package systemd

import (
	"errors"
	"fmt"
	"net"
	"os"
	"slices"
	"strconv"
	"strings"
	"syscall"
)

const firstFD = 3

var ErrSockets = errors.New("socket activation")

func SocketNames(getenv func(string) string, pid int, expected []string) ([]string, error) {
	if got := getenv("LISTEN_PID"); got != strconv.Itoa(pid) {
		return nil, fmt.Errorf("%w: LISTEN_PID is %q, this process is %d", ErrSockets, got, pid)
	}
	count, err := strconv.Atoi(getenv("LISTEN_FDS"))
	if err != nil || count < 1 {
		return nil, fmt.Errorf("%w: LISTEN_FDS is %q", ErrSockets, getenv("LISTEN_FDS"))
	}
	names := strings.Split(getenv("LISTEN_FDNAMES"), ":")
	if len(names) != count {
		return nil, fmt.Errorf("%w: %d descriptors with %d names", ErrSockets, count, len(names))
	}
	seen := map[string]bool{}
	for _, name := range names {
		if !slices.Contains(expected, name) {
			return nil, fmt.Errorf("%w: unexpected socket %q", ErrSockets, name)
		}
		if seen[name] {
			return nil, fmt.Errorf("%w: socket %q passed twice", ErrSockets, name)
		}
		seen[name] = true
	}
	for _, name := range expected {
		if !seen[name] {
			return nil, fmt.Errorf("%w: socket %q is missing", ErrSockets, name)
		}
	}
	return names, nil
}

func Listeners(expected []string) (map[string]net.Listener, error) {
	names, err := SocketNames(os.Getenv, os.Getpid(), expected)
	if err != nil {
		return nil, err
	}
	for _, key := range []string{"LISTEN_PID", "LISTEN_FDS", "LISTEN_FDNAMES"} {
		if err = os.Unsetenv(key); err != nil {
			return nil, err
		}
	}
	out := map[string]net.Listener{}
	for i, name := range names {
		if out[name], err = inherit(firstFD+i, name); err != nil {
			return nil, err
		}
	}
	return out, nil
}

func inherit(fd int, name string) (net.Listener, error) {
	syscall.CloseOnExec(fd)
	file := os.NewFile(uintptr(fd), name)
	listener, err := net.FileListener(file)
	if err = errors.Join(err, file.Close()); err != nil {
		return nil, fmt.Errorf("%w: socket %q: %w", ErrSockets, name, err)
	}
	if _, ok := listener.(*net.TCPListener); !ok {
		return nil, errors.Join(fmt.Errorf("%w: socket %q is not TCP", ErrSockets, name), listener.Close())
	}
	return listener, nil
}

func Notify(state string) error {
	path := os.Getenv("NOTIFY_SOCKET")
	if path == "" {
		return nil
	}
	conn, err := net.DialUnix("unixgram", nil, &net.UnixAddr{Name: path, Net: "unixgram"})
	if err != nil {
		return err
	}
	defer conn.Close()
	_, err = conn.Write([]byte(state))
	return err
}

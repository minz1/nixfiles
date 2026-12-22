import array
import fcntl
import select
import subprocess
import sys
import termios
import time

CURSOR_QUERY = b"\x1b[6n"
SCREEN_SIZE = b"\x1b[24;200R"
CURSOR_AT = b"\x1b[1;50R"
MAX_PASSWORD_BYTES = 72
TIMEOUT = 30


class PromptError(Exception):
    pass


def unread(pipe):
    count = array.array("i", [0])
    fcntl.ioctl(pipe, termios.FIONREAD, count)
    return count[0]


def check(proc, deadline):
    if proc.poll() is not None:
        raise PromptError("cscli exited with %d before reading the password" % proc.returncode)
    if time.monotonic() > deadline:
        raise PromptError("cscli did not show its password prompt")


def answer(proc, reply, deadline):
    seen = b""
    while CURSOR_QUERY not in seen:
        check(proc, deadline)
        if select.select([proc.stdout], [], [], 0.1)[0]:
            seen += proc.stdout.read(1)
    proc.stdin.write(reply)
    while unread(proc.stdin):
        check(proc, deadline)
        time.sleep(0.01)


def register(cscli, machine, password):
    command = cscli + ["machines", "add", machine, "--force", "-f", "/dev/null", "-i"]
    deadline = time.monotonic() + TIMEOUT
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0) as proc:
        try:
            for reply in (SCREEN_SIZE, CURSOR_AT):
                answer(proc, reply, deadline)
            proc.stdin.write(password.encode() + b"\r")
            return proc.wait(timeout=TIMEOUT)
        except (PromptError, OSError, subprocess.TimeoutExpired):
            proc.kill()
            raise


def main(argv):
    machine, password_file, *cscli = argv
    with open(password_file, encoding="utf-8") as fh:
        password = fh.read().strip()
    if not password.isprintable() or not 0 < len(password.encode()) <= MAX_PASSWORD_BYTES:
        print("the machine password is empty, too long or not printable", file=sys.stderr)
        return 1
    try:
        return register(cscli, machine, password)
    except (PromptError, OSError) as exc:
        print(exc, file=sys.stderr)
    except subprocess.TimeoutExpired:
        print("cscli did not finish", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

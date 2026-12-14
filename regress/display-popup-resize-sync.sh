#!/bin/sh

[ -n "$TMUX_REGRESS_ROOT" ] || exec python3 "$(dirname "$0")/run-regress.py" "$0"

python3 - "$TEST_TMUX" <<'PY'
import fcntl
import os
from pathlib import Path
import select
import shlex
import struct
import subprocess
import sys
import termios
import time

server = [sys.argv[1], "-Lpopup-resize-sync", "-f/dev/null"]
sync_end = b"\033[?2026l"
background = b"SHARED_PANE_READY"
popup_ready = b"PRIVATE_POPUP_READY"
scratch = Path(os.environ["TMUX_REGRESS_ROOT"])
program = scratch / "popup.py"
resizes = scratch / "popup-sizes"

program.write_text('''\
import os
import signal
import sys


def repaint(_signum: int, _frame: object) -> None:
    os.write(1, b"\\033[?2026h\\033[HPRIVATE_RESIZE_OPEN")
    columns, lines = os.get_terminal_size(1)
    with open(sys.argv[1], "a", encoding="ascii") as sizes:
        sizes.write(f"{columns}x{lines}\\n")


signal.signal(signal.SIGWINCH, repaint)
os.write(1, b"\\033[?1049h\\033[?2026h\\033[HPRIVATE_POPUP_READY\\033[?2026l")
while True:
    signal.pause()
''', encoding="ascii")


def run(*args: str, check: bool = True) -> str:
    return subprocess.run(server + list(args), capture_output=True, text=True,
                          timeout=5, check=check).stdout.strip()


def set_size(fd: int, columns: int, lines: int) -> None:
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", lines, columns, 0, 0))


def attach(columns: int, lines: int) -> tuple[int, int]:
    pid, fd = os.forkpty()
    if pid == 0:
        set_size(0, columns, lines)
        os.environ["TERM"] = "xterm-256color"
        os.execv(server[0], server + ["attach-session", "-t", "resize"])
    return pid, fd


def redraw(fd: int, marker: bytes, timeout: float = 5.0) -> None:
    output = bytearray()
    deadline = time.monotonic() + timeout
    while marker not in output or sync_end not in output.split(marker, 1)[1]:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
            raise AssertionError(f"missing redraw for {marker!r}: {output!r}")
        chunk = os.read(fd, 65536)
        assert chunk, "terminal closed while waiting for a redraw"
        output.extend(chunk)


def wait_for_size(expected: str) -> None:
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if resizes.exists() and expected in resizes.read_text(encoding="ascii").splitlines():
            return
        time.sleep(.005)
    raise AssertionError(f"popup PTY did not receive {expected} via SIGWINCH")


clients: list[tuple[int, int]] = []
popup = None
try:
    run("new-session", "-d", "-s", "resize", "-x", "80", "-y", "24",
        "printf 'SHARED_PANE_READY'; exec sleep 100")
    run("set-option", "-g", "status", "3")
    run("set-option", "-g", "status-interval", "0")
    run("set-option", "-g", "window-size", "manual")
    run("set-option", "-g", "mouse", "on")
    run("bind-key", "-n", "MouseDown3Empty", "wait-for", "-S", "empty-mouse")
    run("set-option", "-as", "terminal-features", ",*:sync")
    for columns, lines in ((80, 24), (100, 12)):
        clients.append(attach(columns, lines))
        redraw(clients[-1][1], background)
    terminals = dict(line.split() for line in
                     run("list-clients", "-F", "#{client_pid} #{client_tty}").splitlines())
    (owner, owner_fd), (other, other_fd) = [(terminals[str(pid)], fd) for pid, fd in clients]
    os.write(other_fd, b"\033[<2;91;4M")
    try:
        run("wait-for", "empty-mouse")
    except subprocess.TimeoutExpired as error:
        raise AssertionError("MouseDown3Empty at x90 in a 100x12 terminal was lost") from error
    run("refresh-client", "-t", owner, "-f", "ignore-size")
    popup = subprocess.Popen(server + [
        "display-popup", "-c", owner, "-B", "-x", "2", "-y", "10", "-w", "32",
        "-h", "9", shlex.join(("python3", str(program), str(resizes))),
    ], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    redraw(owner_fd, popup_ready)

    set_size(owner_fd, 28, 4)
    wait_for_size("28x1")
    # The popup app begins a synchronized frame on SIGWINCH and never ends it.
    # B must redraw before a shared barrier's one-second hard timeout.
    run("refresh-client", "-t", other)
    redraw(other_fd, background, 0.6)

    # Three status lines cannot fit in three rows; all become pane rows.
    set_size(owner_fd, 28, 3)
    wait_for_size("28x3")
    set_size(owner_fd, 27, 4)
    wait_for_size("27x1")
    assert run("display-message", "-p", "#{window_width}x#{window_height}") == "80x24"
finally:
    run("kill-server", check=False)
    for pid, fd in clients:
        os.close(fd)
        os.waitpid(pid, 0)
    if popup is not None:
        popup.communicate(timeout=5)
PY

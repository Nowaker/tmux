#!/bin/sh

PATH=/bin:/usr/bin
[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)

python3 - "$TEST_TMUX" <<'PY'
import fcntl
import os
import select
import signal
import struct
import subprocess
import sys
import termios
import time
from typing import Callable

tmux = sys.argv[1]
server = [tmux, "-LtestInput%d" % os.getpid(), "-f/dev/null"]
terminals: dict[int, int] = {}
output: dict[int, bytearray] = {}
query = b"\033[?996n"


def run(*args: str, input_text: str = "", check: bool = True) -> str:
    p = subprocess.run(server + list(args), input=input_text,
                       capture_output=True, text=True, timeout=5)
    assert not check or p.returncode == 0, (args, p.stderr)
    return p.stdout.strip()


def wait_for(description: str, ready: Callable[[], bool]) -> None:
    deadline = time.monotonic() + 5
    while not ready():
        assert time.monotonic() < deadline, description
        for fd in select.select(list(output), [], [], .01)[0]:
            output[fd].extend(os.read(fd, 65536))


def set_size(fd: int, rows: int, cols: int) -> None:
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


def client(name: str, fmt: str) -> str:
    return run("display-message", "-p", "-c", name, fmt)


def timestamps(first: str, second: str) -> tuple[str, str]:
    return client(first, "#{client_input_ms}"), client(second, "#{client_input_ms}")


def attach() -> tuple[int, str]:
    pid, fd = os.forkpty()
    if pid == 0:
        os.environ["TERM"] = "xterm-256color"
        set_size(0, 24, 80)
        os.execv(tmux, server + ["attach-session", "-t", "input"])
    terminals[pid] = fd
    os.set_inheritable(fd, False)
    output[fd] = bytearray()
    wait_for("client did not start its terminal", lambda: query in output[fd])
    names = [name for client_pid, name in
             (line.split() for line in run("list-clients", "-F",
                  "#{client_pid} #{client_name}").splitlines())
             if int(client_pid) == pid]
    assert len(names) == 1, names
    return fd, names[0]


def wait_seen(mark: str) -> None:
    wait_for(mark, lambda: run("show-option", "-gqv", "@seen") == mark)


def now_ms() -> int:
    return time.time_ns() // 1_000_000


def genuine(fd: int, name: str, wire: bytes, mark: str, previous: int) -> int:
    wait_for("wall clock did not advance", lambda: now_ms() > previous)
    before = now_ms()
    os.write(fd, wire)
    wait_seen(mark)
    actual = int(client(name, "#{client_input_ms}"))
    assert before <= actual <= now_ms(), (mark, before, actual)
    return actual


def reap_clients(pids: set[int]) -> set[int]:
    deadline = time.monotonic() + 2
    while pids:
        pids = {pid for pid in pids if os.waitpid(pid, os.WNOHANG)[0] == 0}
        if not pids or time.monotonic() >= deadline:
            break
        time.sleep(.01)
    return pids


try:
    run("new-session", "-d", "-s", "input", "-x80", "-y24", "exec sleep 100")
    right = run("split-window", "-hdPF", "#{pane_id}", "exec sleep 100")
    run("set-option", "-g", "status", "off")
    run("set-option", "-g", "focus-events", "on")
    run("set-option", "-g", "focus-follows-mouse", "on")
    run("set-option", "-g", "mouse", "on")
    run("set-option", "-g", "assume-paste-time", "0")
    for key, mark in (("a", "key"), ("b", "injected"),
                      ("MouseDown1Pane", "press"),
                      ("MouseDrag1Pane", "drag"), ("MouseDragEnd1Pane", "release"),
                      ("WheelUpPane", "wheel")):
        run("bind-key", "-n", key, "set-option", "-g", "@seen", mark)
    for event in ("focus-in", "focus-out"):
        run("set-hook", "-g", "client-" + event, "set-option -g @seen " + event)

    probe = run("display-message", "-p", "#{client_tty}|#{client_input_ms}")
    assert probe == "|0", ("no terminal client", probe)
    fd_a, a = attach()
    fd_b, b = attach()
    assert timestamps(a, b) == ("0", "0"), ("attach", timestamps(a, b))

    os.write(fd_b, b"\033P>|InputClockTest\033\\")
    wait_for("terminal identity report", lambda:
             client(b, "#{client_termtype}") == "InputClockTest")
    os.write(fd_b, b"\033[200~\033[201~\033[?997;1n")
    wait_for("theme report after paste delimiters", lambda:
             client(b, "#{client_theme}") == "dark")
    os.write(fd_b, b"\033[<35;70;3M")
    wait_for("mouse motion", lambda: client(b, "#{pane_id}") == right)
    assert timestamps(a, b) == ("0", "0"), ("terminal reports", timestamps(a, b))

    # Answers tmux no longer waits for are read as keys but are not input.
    os.write(fd_b, b"\033P>|InputClockTest\033\\" + b"\033[>65;20;1c" * 2 +
             b"\033[?65;4;1c" * 2 + b"\033[?2026;2$y" * 2 + b"\033[?0u" +
             b"\033]10;rgb:ffff/ffff/ffff\007" * 2)
    os.write(fd_b, b"\033[?997;2n")
    wait_for("theme report after late answers", lambda:
             client(b, "#{client_theme}") == "light")
    assert timestamps(a, b) == ("0", "0"), ("late answers", timestamps(a, b))

    typed = genuine(fd_a, a, b"\033[>65;20;1c" * 2 + b"a", "key", 0)
    assert timestamps(a, b) == (str(typed), "0"), "keyboard input affected both clients"
    os.write(fd_a, b"\033[O")
    wait_seen("focus-out")
    os.write(fd_b, b"\033[I")
    wait_seen("focus-in")
    assert timestamps(a, b) == (str(typed), "0"), ("focus", timestamps(a, b))

    run("select-pane", "-t", right)
    run("send-keys", "-t", right, "b")
    run("send-keys", "-K", "-c", a, "b")
    wait_seen("injected")
    set_size(fd_b, 20, 70)
    wait_for("client resize", lambda: client(b, "#{client_width}") == "70")
    output[fd_a].clear()
    run("set-option", "-g", "lock-command", "true")
    run("lock-client", "-t", a)
    wait_for("client did not restart its terminal after unlock", lambda:
             query in output[fd_a])
    assert timestamps(a, b) == (str(typed), "0"), ("server events", timestamps(a, b))

    pressed = genuine(fd_b, b, b"\033[<0;3;3M", "press", typed)
    os.write(fd_b, b"\033[<32;4;3M")
    wait_seen("drag")
    os.write(fd_b, b"\033[<0;4;3m")
    wait_seen("release")
    assert timestamps(a, b) == (str(typed), str(pressed)), ("drag", timestamps(a, b))

    scrolled = genuine(fd_a, a, b"\033[<64;3;3M", "wheel", pressed)
    assert timestamps(a, b) == (str(scrolled), str(pressed)), "wheel affected both clients"

    control = run("-C", "attach-session", "-t", "input", input_text=(
        "display-message -p 'control #{client_control_mode} #{client_input_ms}'\n"))
    assert "control 1 0" in control.splitlines(), control
finally:
    # A client can block writing its exit message to an undrained PTY.
    for fd in terminals.values():
        os.close(fd)
    try:
        run("kill-server", check=False)
    finally:
        pending = reap_clients(set(terminals))
        for pid in pending:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        pending = reap_clients(pending)
        assert not pending, ("could not reap PTY clients", pending)
PY

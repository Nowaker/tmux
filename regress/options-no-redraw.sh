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

tmux = sys.argv[1]
server = [tmux, "-LtestOptionRedraw%d" % os.getpid(), "-f/dev/null"]
clients = {}


def run(*args, check=True):
    result = subprocess.run(server + list(args), capture_output=True, text=True,
                            timeout=5, check=check)
    return result.stdout.strip()


def attach(session):
    pid, fd = os.forkpty()
    if pid == 0:
        os.environ.pop("TMUX", None)
        os.environ["TERM"] = "xterm-256color"
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        os.execv(tmux, server + ["attach-session", "-t", session])
    clients[pid] = fd
    output = bytearray()
    deadline = time.monotonic() + 5
    while session.encode() not in output:
        ready, _, _ = select.select([fd], [], [], max(0, deadline - time.monotonic()))
        assert ready, ("fixture did not paint", session)
        output.extend(os.read(fd, 65536))


def written():
    return {int(pid): int(n) for pid, n in
            (row.split() for row in run("list-clients", "-F",
             "#{client_pid} #{client_written}").splitlines()) if int(pid) in clients}


try:
    for session in ("foreground-a", "foreground-b"):
        run("new-session", "-d", "-s", session, "-x80", "-y24",
            "printf '%s\\n' %s; exec sleep 90" % ("%s", session))
    run("set-option", "-g", "status", "off")
    run("set-option", "-g", "@probe", "same")
    run("set-option", "-g", "status-style", "fg=red")
    run("set-option", "-g", "focus-events", "on")
    run("set-option", "-g", "status-format[0]", "unchanged")
    run("set-option", "-g", "update-environment", "ONE,TWO")
    for session in ("foreground-a", "foreground-b"):
        attach(session)
    for args in (
        ("-g", "@probe", "same"),
        ("-ga", "@probe", ""),
        ("-g", "status-style", "fg=red"),
        ("-g", "focus-events", "yes"),
        ("-g", "status-format[0]", "unchanged"),
        ("-g", "update-environment", "ONE TWO"),
    ):
        before = written()
        assert before.keys() == clients.keys(), before
        run("set-option", *args)
        after = written()
        assert after == before, ("equal option redrew clients", args,
                                 {pid: after[pid] - n for pid, n in before.items()})

    run("set-option", "-p", "-t", "foreground-a:", "@probe", "same")
    before = written()
    run("set-option", "-g", "@probe", "changed")
    after = written()
    assert all(after[pid] > n for pid, n in before.items()), ("changed option not redrawn", before, after)
    assert run("show-option", "-pv", "-t", "foreground-a:", "@probe") == "same"
finally:
    for pid, fd in clients.items():
        os.close(fd)
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    run("kill-server", check=False)
    for pid in clients:
        os.waitpid(pid, 0)
PY

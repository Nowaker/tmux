#!/bin/sh

# Acceptance test for docs/input-provenance.md, version 1. Drives a private
# server through real PTY clients and reports every contract row separately.
# Set TEST_TMUX_OLD to a tmux without the feature to check that it reports no
# version.

PATH=/bin:/usr/bin
[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)

python3 -B - "$TEST_TMUX" "${TEST_TMUX_OLD:-}" <<'PY'
from __future__ import annotations

import fcntl
import os
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
from typing import Callable

tmux, old_tmux = sys.argv[1], sys.argv[2]
label = "testProvenance%d" % os.getpid()
server = [tmux, "-L" + label, "-f/dev/null"]
scratch = tempfile.mkdtemp(prefix="tmux-provenance-")
# tmux leaves its socket behind after kill-server; keep the sockets in a
# short directory of our own (macOS caps socket paths near 104 bytes).
sockets = tempfile.mkdtemp(prefix="tmux-prov-", dir="/tmp")
os.environ["TMUX_TMPDIR"] = sockets
# Run from inside a tmux pane, every client below would count as nested in it.
os.environ.pop("TMUX", None)
os.environ.pop("TMUX_PANE", None)
terminals: dict[int, int] = {}
output: dict[int, bytearray] = {}
failures: list[str] = []
# Bytes each reader received before its pane's current epoch began.
base: dict[str, int] = {}
query = b"\033[?996n"


def run(*args: str, check: bool = True) -> str:
    p = subprocess.run(server + list(args), capture_output=True, text=True,
                       timeout=5)
    assert not check or p.returncode == 0, (args, p.stderr.strip())
    return p.stdout.strip()


def pump() -> None:
    for fd in select.select(list(output), [], [], .01)[0]:
        try:
            output[fd].extend(os.read(fd, 65536))
        except OSError:
            pass


def wait_for(description: str, ready: Callable[[], bool], seconds: float = 5) -> None:
    deadline = time.monotonic() + seconds
    while not ready():
        assert time.monotonic() < deadline, "timed out: " + description
        pump()


def check(name: str, body: Callable[[], None]) -> None:
    try:
        body()
        print("ok   " + name)
    except (AssertionError, subprocess.SubprocessError, OSError, ValueError) as error:
        failures.append(name)
        print("FAIL %s: %s" % (name, error))


def now_ms() -> int:
    return time.time_ns() // 1_000_000


def attach(session: str) -> tuple[int, str]:
    pid, fd = os.forkpty()
    if pid == 0:
        os.environ["TERM"] = "xterm-256color"
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        os.execv(tmux, server + ["attach-session", "-t", session])
    terminals[pid] = fd
    output[fd] = bytearray()
    wait_for("client terminal setup", lambda: query in output[fd])
    names = [name for client_pid, name in
             (line.split() for line in run("list-clients", "-F",
                  "#{client_pid} #{client_name}").splitlines())
             if int(client_pid) == pid]
    assert len(names) == 1, names
    return fd, names[0]


def reader(name: str, modes: str = "") -> str:
    """A pane command that enables `modes`, then records every input byte."""
    path = os.path.join(scratch, name)
    open(path, "wb").close()
    return ("sh -c \"printf '%s'; stty raw -echo; exec cat >%s\"" % (modes, path))


def received(name: str) -> int:
    """Bytes the reader has received in its pane's current epoch."""
    return os.path.getsize(os.path.join(scratch, name)) - base.get(name, 0)


def pane(fmt: str, target: str) -> str:
    return run("display-message", "-p", "-t", target, fmt)


def count(target: str) -> int:
    return int(pane("#{pane_input_count}", target) or "-1")


def coverage(target: str, after: int | None = None) -> tuple[dict[str, int], list[tuple[int, int, int, str]], bool]:
    args = ["input-coverage", "-t", target]
    if after is not None:
        args += ["-a", str(after)]
    lines = run(*args).splitlines()
    assert lines, "input-coverage printed nothing"
    head = lines[0].split()
    assert head[0::2] == ["epoch", "cursor", "first", "next"], lines[0]
    header = {key: int(value) for key, value in zip(head[0::2], head[1::2])}
    if lines[1:] == ["gap"]:
        return header, [], True
    records = []
    for line in lines[1:]:
        seq, start, length, trust = line.split()
        assert trust in ("t", "u"), line
        records.append((int(seq), int(start), int(length), trust))
    return header, records, False


def settled(target: str, name: str) -> None:
    """Every byte the server wrote has reached the reader, and coverage adds up."""
    def done() -> bool:
        header, _, _ = coverage(target)
        return received(name) == header["cursor"]
    wait_for("reader caught up with the cursor of " + target, done)
    header, records, gap = coverage(target)
    assert not gap, "unexpected gap"
    position = records[0][1] if records else header["cursor"]
    for _, start, length, _ in records:
        assert start == position, ("not contiguous", records)
        position += length
    assert position == header["cursor"], ("sum of lengths", position, header)


def last_record(target: str) -> tuple[int, int, int, str]:
    _, records, _ = coverage(target)
    assert records, "no records"
    return records[-1]


def classes_since(target: str, start: int) -> set[str]:
    _, records, _ = coverage(target)
    return {trust for _, begin, length, trust in records if begin + length > start}


try:
    run("new-session", "-d", "-s", "main", "-x80", "-y24",
        reader("main", "\\033[?1003h\\033[?1006h\\033[?1004h"))
    main = pane("#{pane_id}", "main:")
    run("set-option", "-g", "status", "off")
    run("set-option", "-g", "mouse", "on")
    run("set-option", "-g", "focus-events", "on")
    run("set-option", "-g", "assume-paste-time", "0")
    run("new-session", "-d", "-s", "host", "-x80", "-y24", reader("host"))
    host = pane("#{pane_id}", "host:")

    def version() -> None:
        value = run("display-message", "-p", "[#{input_provenance_version}]")
        assert value == "[1]", value
    check("version format reports 1", version)

    if old_tmux:
        def old() -> None:
            p = subprocess.run([old_tmux, "-L" + label + "old", "-f/dev/null",
                                "new-session", "-d", ";", "display-message",
                                "-p", "[#{input_provenance_version}]", ";",
                                "kill-server"], capture_output=True, text=True,
                               timeout=5)
            assert p.stdout.strip() == "[]", p.stdout
        check("unsupported server reports an empty version", old)

    fd, client = attach("main")

    def typed_key() -> None:
        before_count, before = count(main), now_ms()
        os.write(fd, b"a")
        wait_for("key notice", lambda: count(main) == before_count + 1)
        at = int(pane("#{pane_input_ms}", main))
        assert before <= at <= now_ms(), (before, at)
        assert last_record(main)[2:] == (1, "t"), last_record(main)
        settled(main, "main")
    check("a typed key is trusted and counted", typed_key)

    def synthetic() -> None:
        before_count = count(main)
        start = coverage(main)[0]["cursor"]
        run("send-keys", "-t", main, "b")
        run("send-keys", "-t", main, "-l", "cd")
        run("send-keys", "-t", main, "-H", "65")
        run("send-keys", "-K", "-c", client, "f")
        run("set-buffer", "zz")
        run("paste-buffer", "-t", main)
        settled(main, "main")
        assert coverage(main)[0]["cursor"] - start == 7, "byte arithmetic"
        assert classes_since(main, start) == {"u"}, classes_since(main, start)
        assert count(main) == before_count, "synthetic input counted"
    check("send-keys, send-keys -K and paste-buffer are untrusted", synthetic)

    def bracketed_paste() -> None:
        before_count = count(main)
        start = coverage(main)[0]["cursor"]
        os.write(fd, b"\033[200~hello\033[201~")
        wait_for("paste notice", lambda: count(main) == before_count + 1)
        settled(main, "main")
        assert classes_since(main, start) == {"t"}, classes_since(main, start)
    check("a terminal bracketed paste is one trusted notice", bracketed_paste)

    def focus() -> None:
        before_count = count(main)
        start = coverage(main)[0]["cursor"]
        os.write(fd, b"\033[O\033[I")
        wait_for("focus reports reach the pane",
                 lambda: coverage(main)[0]["cursor"] > start)
        settled(main, "main")
        assert classes_since(main, start) == {"u"}, classes_since(main, start)
        assert count(main) == before_count
    check("focus reports are untrusted and not counted", focus)

    def late_answers() -> None:
        before_count = count(main)
        start = coverage(main)[0]["cursor"]
        # tmux takes the first answer itself, the second is read as keys.
        os.write(fd, b"\033[>65;20;1c" * 2)
        wait_for("a late answer reaches the pane",
                 lambda: coverage(main)[0]["cursor"] > start)
        settled(main, "main")
        assert classes_since(main, start) == {"u"}, classes_since(main, start)
        assert count(main) == before_count
    check("a terminal's late answers are untrusted and not counted", late_answers)

    def mouse() -> None:
        before_count = count(main)
        start = coverage(main)[0]["cursor"]
        os.write(fd, b"\033[<35;10;5M")
        wait_for("motion reaches the pane",
                 lambda: coverage(main)[0]["cursor"] > start)
        assert count(main) == before_count, "hover motion counted"
        os.write(fd, b"\033[<0;10;5M\033[<0;10;5m")
        wait_for("press notice", lambda: count(main) > before_count)
        os.write(fd, b"\033[<64;10;5M")
        wait_for("wheel notice", lambda: count(main) == before_count + 3)
        settled(main, "main")
        assert classes_since(main, start) == {"t"}, classes_since(main, start)
    check("mouse press, release and wheel count; motion does not", mouse)

    def query_reply() -> None:
        target = run("split-window", "-d", "-t", main, "-PF", "#{pane_id}",
                     reader("reply", "\\033[c"))
        wait_for("device attributes reply", lambda: received("reply") > 0)
        settled(target, "reply")
        assert classes_since(target, 0) == {"u"}, classes_since(target, 0)
        assert count(target) == 0
        run("kill-pane", "-t", target)
    check("terminal query replies are untrusted", query_reply)

    def mirrored() -> None:
        other = run("split-window", "-d", "-t", main, "-PF", "#{pane_id}",
                    reader("mirror"))
        run("set-option", "-w", "-t", main, "synchronize-panes", "on")
        before_main, before_other = count(main), count(other)
        os.write(fd, b"m")
        wait_for("mirrored key", lambda: received("mirror") == 1)
        run("set-option", "-w", "-t", main, "synchronize-panes", "off")
        assert count(main) == before_main + 1
        assert count(other) == before_other
        settled(other, "mirror")
        assert classes_since(other, 0) == {"u"}, classes_since(other, 0)
        run("kill-pane", "-t", other)
    check("synchronize-panes copies are untrusted", mirrored)

    def binding_trust() -> None:
        run("bind-key", "-n", "F5", "if-shell", "-F", "1",
            "set-option -gF @trusted '#{event_trusted}'")
        os.write(fd, b"\033[15~")
        wait_for("real F5", lambda: run("show-option", "-gqv", "@trusted") == "1")
        run("set-option", "-g", "@trusted", "unset")
        run("send-keys", "-K", "-c", client, "F5")
        wait_for("injected F5", lambda: run("show-option", "-gqv", "@trusted") == "0")
        assert run("display-message", "-p", "[#{event_trusted}]") == "[0]"
        run("unbind-key", "-n", "F5")
    check("event_trusted is 1 for a terminal key, 0 for send-keys -K and commands", binding_trust)

    def binding_writes() -> None:
        shell_send = "%s -L%s send-keys -t %s E" % (tmux, label, main)
        run("bind-key", "-n", "F6",
            "send-keys -t %s -H 41 ; run-shell -C \"send-keys -t %s -l BC\" ; "
            "set-buffer -b provenance D ; paste-buffer -b provenance -t %s ; "
            "run-shell \"%s\"" % (main, main, main, shell_send))
        before_count = count(main)
        start = coverage(main)[0]["cursor"]
        os.write(fd, b"\033[17~")
        wait_for("binding writes", lambda: received("main") >= start + 5)
        settled(main, "main")
        _, records, _ = coverage(main)
        trusts = [trust for _, begin, length, trust in records if begin + length > start]
        assert trusts == ["t", "u"], trusts
        assert last_record(main)[2:] == (1, "u"), "run-shell child write trusted"
        assert count(main) == before_count + 1, "one binding event is one notice"
        start = coverage(main)[0]["cursor"]
        run("send-keys", "-K", "-c", client, "F6")
        wait_for("injected binding writes", lambda: received("main") >= start + 5)
        settled(main, "main")
        assert classes_since(main, start) == {"u"}, classes_since(main, start)
        assert count(main) == before_count + 1, "injected binding counted"
        run("unbind-key", "-n", "F6")

        run("bind-key", "-n", "MouseDown3Pane", "send-keys", "-t", "=", "-H", "52")
        start = coverage(main)[0]["cursor"]
        os.write(fd, b"\033[<2;10;5M")
        wait_for("right-click binding write", lambda: received("main") >= start + 1)
        settled(main, "main")
        assert classes_since(main, start) == {"t"}, classes_since(main, start)
        run("unbind-key", "-n", "MouseDown3Pane")
    check("a terminal-fired binding's own send-keys and paste-buffer writes are trusted; "
          "its run-shell children and send-keys -K are not", binding_writes)

    def nested() -> None:
        viewer = run("new-window", "-t", "main", "-PF", "#{pane_id}",
                     "env -u TMUX %s -L%s attach-session -t host" % (tmux, label))
        wait_for("nested client", lambda: len(run("list-clients").splitlines()) == 2)
        before = count(host)
        start = coverage(host)[0]["cursor"]
        os.write(fd, b"n")
        wait_for("nested key reaches host", lambda: count(host) == before + 1)
        run("send-keys", "-t", viewer, "s")
        settled(host, "host")
        _, records, _ = coverage(host)
        trusts = [trust for _, begin, length, trust in records if begin + length > start]
        assert trusts == ["t", "u"], trusts
        assert count(host) == before + 1, "key injected into the viewer counted"
        run("kill-pane", "-t", viewer)
    check("nested viewer inherits the outer classification", nested)

    def foreign(term: str) -> None:
        # What ssh from a pane of another tmux looks like: no TMUX, no TMUX_PANE.
        outer = [tmux, "-L" + label + "outer", "-f/dev/null"]
        clients = len(run("list-clients").splitlines())
        subprocess.run(outer + ["new-session", "-d", "-x", "80", "-y", "24",
                       "env -u TMUX -u TMUX_PANE %s %s -L%s attach-session -t host" % (term, tmux, label)],
                       check=True, timeout=5)
        try:
            wait_for("outer tmux to identify itself", lambda: any(
                line.startswith("tmux ") for line in run("list-clients", "-t", "host", "-F", "#{client_termtype}").splitlines()))
            before = count(host)
            start = coverage(host)[0]["cursor"]
            subprocess.run(outer + ["send-keys", "s"], check=True, timeout=5)
            wait_for("injected key reaches host", lambda: coverage(host)[0]["cursor"] > start)
            settled(host, "host")
            trusts = {trust for _, begin, length, trust in coverage(host)[1] if begin + length > start}
            assert trusts == {"u"}, trusts
            assert count(host) == before, "key injected through another tmux counted"
        finally:
            subprocess.run(outer + ["kill-server"], capture_output=True, timeout=5)
            wait_for("outer client to leave", lambda: len(run("list-clients").splitlines()) == clients)
    check("another server's tmux without TMUX_PANE, as over ssh, is untrusted", lambda: foreign(""))
    check("the same with TERM overridden is untrusted", lambda: foreign("TERM=xterm-256color"))

    def barrier() -> None:
        header, _, _ = coverage(main)
        held = run("input-coverage", "-b", "-t", main).split()
        assert held[0::2][:2] == ["epoch", "cursor"], held
        run("send-keys", "-t", main, "x")
        # Commands run in order, so the held write is already queued here.
        assert coverage(main)[0]["cursor"] == header["cursor"], "write passed the barrier"
        run("input-coverage", "-r", "-t", main)
        settled(main, "main")
        run("input-coverage", "-b", "-t", main)
        wait_for("barrier expires", lambda:
                 coverage(main)[0]["epoch"] != header["epoch"], seconds=3)
        # Nothing was held, so the new epoch starts after every byte so far.
        base["main"] = base.get("main", 0) + received("main")
    check("barrier holds writes and expires into a new epoch", barrier)

    def gap() -> None:
        epoch = coverage(main)[0]["epoch"]
        first = coverage(main)[0]["next"]
        for _ in range(520):
            os.write(fd, b"g")
            run("send-keys", "-t", main, "h")
        settled(main, "main")
        header, _, missing = coverage(main, first - 1)
        assert header["epoch"] == epoch
        assert header["first"] > first, header
        assert missing, "evicted records were not reported as a gap"
    check("evicted records are reported as a gap", gap)

    def fence() -> None:
        head = run("input-coverage", "-f", "-t", main).splitlines()[0].split()
        assert head[8] == "fence", head
        start, length, nonce = int(head[9]), int(head[10]), head[11]
        assert len(nonce) == 32 and all(c in "0123456789abcdef" for c in nonce), nonce
        expected = b"\033]9997;fence;" + nonce.encode() + b"\033\\"
        assert length == len(expected), (length, expected)
        assert int(head[3]) == start + length, head
        settled(main, "main")
        with open(os.path.join(scratch, "main"), "rb") as written:
            written.seek(base.get("main", 0) + start)
            assert written.read(length) == expected, "fence bytes"
        assert classes_since(main, start) == {"u"}, classes_since(main, start)
        second = run("input-coverage", "-f", "-t", main).splitlines()[0].split()[11]
        assert second != nonce, "nonce reused"
        settled(main, "main")
    check("a fence lands in order as untrusted bytes carrying a fresh nonce", fence)

    def moved() -> None:
        moving = run("split-window", "-d", "-t", main, "-PF", "#{pane_id}", reader("moving"))
        run("send-keys", "-t", moving, "x")
        settled(moving, "moving")
        before = coverage(moving)
        run("swap-pane", "-d", "-s", moving, "-t", host)
        run("swap-pane", "-d", "-s", host, "-t", moving)
        run("break-pane", "-d", "-s", moving)
        run("join-pane", "-d", "-s", moving, "-t", main)
        run("move-pane", "-d", "-s", moving, "-t", host)
        assert coverage(moving) == before, (before, coverage(moving))
        run("kill-pane", "-t", moving)
    check("swap-pane, break-pane, join-pane and move-pane keep a pane's epoch and records", moved)

    def control() -> None:
        p = subprocess.run(server + ["-C", "attach-session", "-t", "host"],
                           input="input-coverage -t %s\n" % host,
                           capture_output=True, text=True, timeout=5)
        lines = p.stdout.splitlines()
        heads = [i for i, line in enumerate(lines[1:], 1)
                 if lines[i - 1].startswith("%begin") and line.startswith("epoch ")]
        assert heads, lines
        assert lines[heads[0]].split()[0::2][:4] == ["epoch", "cursor", "first", "next"], lines
        assert any(line.startswith("%end") for line in lines[heads[0]:]), lines
    check("input-coverage answers through a control-mode client", control)
finally:
    subprocess.run(server + ["kill-server"], capture_output=True, timeout=5)
    for pid, fd in terminals.items():
        try:
            os.kill(pid, signal.SIGTERM)
            os.waitpid(pid, 0)
        except (ProcessLookupError, ChildProcessError):
            pass
        os.close(fd)
    shutil.rmtree(sockets, ignore_errors=True)
    shutil.rmtree(scratch, ignore_errors=True)

print("%d contract check(s) failed" % len(failures) if failures else "all contract checks passed")
sys.exit(1 if failures else 0)
PY

#!/bin/sh

# Each terminal must receive the visible SIXEL images in its full redraw.

[ -n "$TMUX_REGRESS_ROOT" ] || exec python3 "$(dirname "$0")/run-regress.py" "$0"

python3 - "$TEST_TMUX" <<'PY'
import fcntl
import os
import re
import select
import struct
import subprocess
import sys
import termios
import time

server = [sys.argv[1], "-Lpopup-sixel", "-f/dev/null"]
sync_end = b"\033[?2026l"
sixel = re.compile(rb"\x1bP[0-9;]*q([^\x1b]*)\x1b\\")
red = b";2;100;0;0"
blue = b";2;0;0;100"
label = b"SIXEL IMAGE (1x1)"


def run(*args: str, check: bool = True) -> str:
    return subprocess.run(server + list(args), capture_output=True, text=True,
                          timeout=5, check=check).stdout.strip()


def attach(session: str, terminal: str) -> tuple[int, int]:
    pid, fd = os.forkpty()
    if pid == 0:
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 640, 384))
        os.environ["TERM"] = terminal
        os.execv(server[0], server + ["attach-session", "-t", session])
    return pid, fd


def read_through(fd: int, marker: bytes, initial: bytes = b"") -> bytes:
    output = bytearray(initial)
    deadline = time.monotonic() + 5
    while marker not in output:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
            raise AssertionError(f"terminal did not receive {marker!r}: {output!r}")
        chunk = os.read(fd, 65536)
        assert chunk, "terminal closed while waiting for a frame"
        output.extend(chunk)
    return bytes(output)


def redraw_frame(fd: int, marker: bytes) -> bytes:
    start = read_through(fd, marker)
    frame = read_through(fd, sync_end, start.split(marker, 1)[1])
    return frame.split(sync_end, 1)[0]


def image_colours(frame: bytes) -> set[bytes]:
    return {colour for image in sixel.findall(frame)
            for colour in (red, blue) if colour in image}


def picture(position: bytes, colour: bytes) -> bytes:
    return position + b"\033P0;1q#0" + colour + b"!8~\033\\"


def terminal_for(pid: int) -> str:
    terminals = dict(line.split() for line in
                     run("list-clients", "-F", "#{client_pid} #{client_tty}").splitlines())
    return terminals[str(pid)]


clients: list[tuple[int, int]] = []
popups: list[subprocess.Popen[bytes]] = []
try:
    run("new-session", "-d", "-s", "sixel", "-x", "80", "-y", "24",
        "printf 'SIXEL_BACKGROUND_READY'; exec sleep 100")
    if run("display-message", "-p", "#{image_support}") != "1":
        print("skipping: tmux was built without --enable-images")
        sys.exit(0)
    run("set-option", "-g", "status", "off")
    run("set-option", "-g", "window-size", "manual")
    run("set-option", "-as", "terminal-features",
        ",xterm-256color:sixel:sync,screen:sync")
    for _ in range(2):
        clients.append(attach("sixel", "xterm-256color"))
        redraw_frame(clients[-1][1], b"SIXEL_BACKGROUND_READY")
    (owner, owner_fd), (other, other_fd) = [(terminal_for(pid), fd) for pid, fd in clients]
    with open(run("display-message", "-p", "#{pane_tty}"), "wb", buffering=0) as pane:
        pane.write(picture(b"\033[3;3H", red) + picture(b"\033[9;20H", blue))
    for _, fd in clients:
        read_through(fd, blue)

    # The blue image is beneath the popup; red is in the same pane, far away.
    popups.append(subprocess.Popen(server + [
        "display-popup", "-c", owner, "-x", "19", "-y", "14", "-w", "20",
        "-h", "8", "printf 'SIXEL_POPUP_READY'; exec sleep 100",
    ], stdout=subprocess.PIPE, stderr=subprocess.PIPE))
    redraw_frame(owner_fd, b"SIXEL_POPUP_READY")
    run("refresh-client", "-t", owner)
    owner_frame = redraw_frame(owner_fd, b"SIXEL_BACKGROUND_READY")
    assert image_colours(owner_frame) == {red}, ("owner redraw", owner_frame)
    run("refresh-client", "-t", other)
    other_frame = redraw_frame(other_fd, b"SIXEL_BACKGROUND_READY")
    assert image_colours(other_frame) == {red, blue}, ("other redraw", other_frame)
    assert b"SIXEL_POPUP_READY" not in other_frame

    run("new-session", "-d", "-s", "fallback", "-x", "80", "-y", "24",
        "printf 'TEXT_BACKGROUND_READY'; exec sleep 100")
    clients.append(attach("fallback", "screen"))
    fallback_pid, fallback_fd = clients[-1]
    redraw_frame(fallback_fd, b"TEXT_BACKGROUND_READY")
    owner = terminal_for(fallback_pid)
    with open(run("display-message", "-p", "-t", "fallback:0.0", "#{pane_tty}"),
              "wb", buffering=0) as pane:
        pane.write(picture(b"\033[9;15H", blue))
    read_through(fallback_fd, label)

    # At x14 the 1x1 image does not touch the popup at x19, but the label does.
    # The uncovered five cells spell SIXEL; the popup's own label still fits.
    popups.append(subprocess.Popen(server + [
        "display-popup", "-c", owner, "-B", "-x", "19", "-y", "14", "-w", "20",
        "-h", "8", "printf 'TEXT_POPUP_READY\\033[2;1H\\033P0;1q#0;2;100;0;0!8~\\033\\134'; exec sleep 100",
    ], stdout=subprocess.PIPE, stderr=subprocess.PIPE))
    redraw_frame(fallback_fd, b"TEXT_POPUP_READY")
    run("refresh-client", "-t", owner)
    fallback_frame = redraw_frame(fallback_fd, b"TEXT_BACKGROUND_READY")
    assert fallback_frame.count(label) == 1, ("only popup's full label", fallback_frame)
    assert b"SIXEL" in fallback_frame.replace(label, b""), (
        "uncovered background label prefix", fallback_frame)
finally:
    run("kill-server", check=False)
    for pid, fd in clients:
        os.close(fd)
        os.waitpid(pid, 0)
    for popup in popups:
        popup.communicate(timeout=5)
PY

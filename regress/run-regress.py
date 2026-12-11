#!/usr/bin/env python3

from __future__ import annotations

import errno
import os
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from types import FrameType


class CleanupError(Exception):
    pass


def connect_error(path: Path) -> int:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
        peer.settimeout(1)
        return peer.connect_ex(str(path))


def stop_listener(binary: str, path: Path, inode: os.stat_result) -> None:
    before = connect_error(path)
    if before in (errno.ENOENT, errno.ECONNREFUSED):
        return
    if before != 0:
        raise CleanupError(f"cannot identify listener on {path}: {os.strerror(before)}")

    command = [binary, "-N", "-S", str(path), "-f/dev/null"]
    query = subprocess.run(command + ["display-message", "-p", "#{pid} #{socket_path}"],
                           capture_output=True, text=True, timeout=5)
    if query.returncode and connect_error(path) in (errno.ENOENT, errno.ECONNREFUSED):
        return
    pid, _, reported_path = query.stdout.strip().partition(" ")
    current = path.lstat()
    if (query.returncode or not pid.isdecimal() or int(pid) <= 1 or
            reported_path != str(path) or
            (current.st_dev, current.st_ino, current.st_uid) !=
            (inode.st_dev, inode.st_ino, inode.st_uid)):
        raise CleanupError(f"could not confirm tmux ownership of {path}")

    result = subprocess.run(command + ["if-shell", "-F", f"#{{==:#{{pid}},{pid}}}",
                                       "kill-server", "display-message -p replaced"],
                            capture_output=True, text=True, timeout=5)
    if result.stdout.strip() or (result.returncode and connect_error(path) == 0):
        raise CleanupError(f"could not stop tmux PID {pid} on {path}")
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        try:
            os.kill(int(pid), 0)
        except ProcessLookupError:
            if connect_error(path) in (errno.ENOENT, errno.ECONNREFUSED):
                return
            break
        time.sleep(0.05)
    raise CleanupError(f"tmux PID {pid} did not exit cleanly on {path}")


def cleanup(binary: str, root: Path) -> None:
    def fail_walk(error: OSError) -> None:
        raise error

    for directory, _, entries in os.walk(root, onerror=fail_walk):
        for name in entries:
            path = Path(directory) / name
            try:
                inode = path.lstat()
            except FileNotFoundError:
                continue
            if stat.S_ISSOCK(inode.st_mode):
                if inode.st_uid != os.getuid():
                    raise CleanupError(f"socket has another owner: {path}")
                stop_listener(binary, path, inode)
    shutil.rmtree(root)


def signal_group(group: int, signum: signal.Signals) -> None:
    try:
        os.killpg(group, signum)
    except ProcessLookupError:
        return


def main() -> int:
    interrupted = 0

    def interrupt(signum: int, _frame: FrameType | None) -> None:
        nonlocal interrupted
        if not interrupted:
            interrupted = signum

    for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, interrupt)

    args = sys.argv[1:]
    flags = [args.pop(0)] if args and args[0] == "-x" else []
    if len(args) != 1:
        print("usage: run-regress.py [-x] test.sh", file=sys.stderr)
        return 2
    script = Path(args[0]).resolve()
    binary = os.path.abspath(os.environ.get("TEST_TMUX") or script.parent.parent / "tmux")
    env = os.environ.copy()
    for key in ("TMUX", "TMUX_PANE", "STY"):
        env.pop(key, None)

    # macOS's usual TMPDIR is too long for some Unix socket names.
    root = Path(tempfile.mkdtemp(prefix="tmux-regress.", dir="/tmp")).resolve()
    env.update(TMUX_TMPDIR=str(root), TMPDIR=str(root),
               TMUX_REGRESS_ROOT=str(root), TEST_TMUX=binary)
    status = 1
    try:
        if not interrupted:
            with subprocess.Popen(["/bin/sh", *flags, script.name], cwd=script.parent,
                                  env=env, start_new_session=True, stdin=subprocess.DEVNULL) as child:
                while not interrupted:
                    try:
                        status = child.wait(timeout=0.1)
                        break
                    except subprocess.TimeoutExpired:
                        continue
                if interrupted:
                    signal_group(child.pid, signal.SIGTERM)
                    try:
                        child.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        signal_group(child.pid, signal.SIGKILL)
                        child.wait()
                    signal_group(child.pid, signal.SIGKILL)
    finally:
        try:
            cleanup(binary, root)
        except (CleanupError, OSError, subprocess.TimeoutExpired) as error:
            print(f"regress: {error}; retained {root}", file=sys.stderr)
            if status == 0:
                status = 1

    return 128 + interrupted if interrupted else status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(main())

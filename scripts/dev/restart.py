"""Restart this checkout's Linux desktop pair from an external terminal."""

import argparse
import os
from pathlib import Path
import select
import signal
import sqlite3
import sys

BIN = Path(__file__).resolve().parents[2] / "zig-out/bin"
GUI = BIN / "verde-gui"
DAEMON = BIN / "verde-daemon"


def executable(proc):
    return os.readlink(proc / "exe").removesuffix(" (deleted)")


def desktop_pair():
    found = {}
    for proc in Path("/proc").iterdir():
        if not proc.name.isdecimal():
            continue
        try:
            if proc.stat().st_uid != os.getuid():
                continue
            path = Path(executable(proc))
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            continue
        if path not in (GUI, DAEMON):
            continue
        if path in found:
            sys.exit(f"Multiple instances of {path}, refusing restart")
        if not path.is_file() or not os.access(path, os.X_OK):
            sys.exit(f"Missing executable {path}")
        # Pin before checking identity again so PID reuse cannot redirect SIGTERM.
        fd = os.pidfd_open(int(proc.name))
        if executable(proc) != str(path):
            sys.exit("Process changed during discovery")
        if any(line.endswith(".service") for line in (proc / "cgroup").read_text().splitlines()):
            sys.exit(f"{path} is service-managed, refusing restart")
        args = (proc / "cmdline").read_bytes().rstrip(b"\0").split(b"\0")[1:]
        if args != ([b"__session-daemon"] if path == DAEMON else []):
            sys.exit(f"Unexpected arguments for {path}, refusing restart")
        found[path] = proc, fd
    if len(found) != 2:
        sys.exit(f"Expected one running desktop pair under {BIN}")
    return found


def active_turns(proc):
    # Use the actual open database, including when XDG_DATA_HOME is customized.
    databases = set()
    for fd in (proc / "fd").iterdir():
        try:
            path = Path(os.readlink(fd))
        except FileNotFoundError:
            continue
        if path.name == "state.sqlite":
            databases.add(path)
    if len(databases) != 1:
        sys.exit("Cannot identify the daemon state database")
    database = databases.pop()
    data_home = Path(os.getenv("XDG_DATA_HOME") or Path.home() / ".local/share")
    if not database.samefile(data_home / "verde/Native/state.sqlite"):
        sys.exit("Daemon state differs from this terminal's desktop profile")
    db = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)
    try:
        return db.execute(
            "SELECT count(*) FROM chat_turns WHERE status IN "
            "('accepted', 'running', 'waiting_approval')"
        ).fetchone()[0]
    finally:
        db.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true", help="show plan without signaling")
    parser.add_argument("--force", action="store_true", help="allow interrupted turns")
    args = parser.parse_args()
    if sys.platform != "linux" or not hasattr(os, "pidfd_open"):
        sys.exit("Requires Linux with pidfd support and Python 3.9+")
    pair = desktop_pair()
    count = active_turns(pair[DAEMON][0])
    print(f"{count} active turn(s). SIGTERM and wait for GUI {pair[GUI][0].name}, "
          f"then daemon {pair[DAEMON][0].name}. Launch {GUI} to start both.", flush=True)
    if count and not args.force:
        print("Wait for turns to finish or pass --force to interrupt them.", file=sys.stderr)
        if not args.dry_run:
            sys.exit(1)
    if args.dry_run:
        return
    if os.getenv("VERDE_SESSIONIZER_SOCKET") or not (os.getenv("DISPLAY") or os.getenv("WAYLAND_DISPLAY")):
        sys.exit("Run from an external graphical terminal")
    # Stop the reconnecting client first. Never escalate a slow shutdown.
    for path in (GUI, DAEMON):
        _, fd = pair[path]
        poll = select.poll()
        poll.register(fd, select.POLLIN)
        try:
            signal.pidfd_send_signal(fd, signal.SIGTERM)
        except ProcessLookupError:
            pass
        if not poll.poll(60000):
            sys.exit(f"Timed out waiting for {path}, stopping without escalation")
    os.execv(GUI, [str(GUI)])


if __name__ == "__main__":
    try:
        main()
    except (OSError, sqlite3.Error) as error:
        sys.exit(f"Restart failed: {error}")

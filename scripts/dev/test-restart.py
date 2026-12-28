"""Exercise restart.py in a temporary checkout with two fake Linux processes."""

import os
from pathlib import Path
import select
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time


def test_restart(root, stuck_daemon=False):
    script = root / "scripts/dev/restart.py"
    script.parent.mkdir(parents=True)
    shutil.copy(Path(__file__).with_name("restart.py"), script)
    gui = root / "zig-out/bin/verde-gui"
    daemon = gui.with_name("verde-daemon")
    gui.parent.mkdir(parents=True)
    for binary in (gui, daemon):
        shutil.copy(sys.executable, binary)
    profile = root / "verde/Native"
    profile.mkdir(parents=True)
    db = sqlite3.connect(profile / "state.sqlite")
    db.executescript("CREATE TABLE chat_turns(status); INSERT INTO chat_turns VALUES ('running');")
    db.close()
    fake = b"""
import signal, sys
db = open("verde/Native/state.sqlite")
def stop(*args):
    with open("events", "a") as log:
        print(sys.executable.split("/")[-1], file=log)
    sys.exit(0)
import os
if os.environ.get("FAKE_IGNORE_TERM") == sys.executable.split("/")[-1]:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
else:
    signal.signal(signal.SIGTERM, stop)
print("ready", flush=True)
signal.pause()
"""
    (root / "__session-daemon").write_bytes(fake)
    (root / "gui.py").write_bytes(fake)
    (root / "__end-with-daemon").write_bytes(fake)
    env = dict(os.environ, DISPLAY=":fake", XDG_DATA_HOME=str(root))
    env.pop("VERDE_SESSIONIZER_SOCKET", None)
    child_env = dict(env, FAKE_IGNORE_TERM="verde-daemon" if stuck_daemon else "")

    def run(*args):
        return subprocess.run([sys.executable, script, *args], cwd=root, env=env, timeout=10)

    children = []
    helper = None
    try:
        with open(root / "gui.py") as source:
            for command in ([gui], [daemon, "__session-daemon"]):
                child = subprocess.Popen(command, cwd=root, stdin=source, stdout=subprocess.PIPE,
                                         env=child_env)
                children.append(child)
                assert select.select([child.stdout], [], [], 5)[0]
                assert child.stdout.readline() == b"ready\n"
        # The daemon's helper is the same program; it is neither counted nor signalled.
        helper = subprocess.Popen([daemon, "__end-with-daemon", str(children[1].pid)], cwd=root,
                                  stdout=subprocess.PIPE, env=child_env)
        assert select.select([helper.stdout], [], [], 5)[0]
        assert helper.stdout.readline() == b"ready\n"
        # Simulate a rebuild while the old GUI is still running.
        gui.unlink()
        gui.write_text("#!/bin/sh\necho relaunch >> events\n")
        gui.chmod(0o755)
        run("--dry-run", "--force").check_returncode()
        assert run().returncode == 1
        assert all(child.poll() is None for child in children)
        if stuck_daemon:
            # A daemon that never exits must not leave the user without a GUI.
            assert run("--force", "--timeout", "1").returncode == 1
            assert children[0].wait(timeout=5) == 0
            assert children[1].poll() is None
            wait_for_lines(root / "events", ["verde-gui", "relaunch"])
            return
        run("--force").check_returncode()
        assert all(child.wait(timeout=5) == 0 for child in children)
        assert (root / "events").read_text().splitlines() == ["verde-gui", "verde-daemon", "relaunch"]
        assert helper.poll() is None
    finally:
        for child in children + ([helper] if helper else []):
            if child.poll() is None:
                child.kill()
            child.wait(timeout=5)
            child.stdout.close()


def wait_for_lines(path, expected):
    # The detached relaunch runs on its own; give it a bounded moment.
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if path.exists() and path.read_text().splitlines() == expected:
            return
        select.select([], [], [], 0.05)
    raise AssertionError(f"{path}: {path.read_text() if path.exists() else '(missing)'}")


if __name__ == "__main__":
    for stuck in (False, True):
        with tempfile.TemporaryDirectory() as directory:
            test_restart(Path(directory), stuck_daemon=stuck)
    print("restart tests passed")

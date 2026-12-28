"""Run with: python3 scripts/release/publish-github-release_test.py"""

import json
import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("publish-github-release.sh")

# A stand-in for gh that keeps one release in a file. "faults" lists what goes
# wrong, each entry once.
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, pathlib, sys, time
store = pathlib.Path(os.environ["FAKE_GH_STATE"])
s = json.loads(store.read_text())
args = sys.argv[1:]
s["calls"].append(args[1])
def end(code, message=""):
    store.write_text(json.dumps(s))
    if message:
        print(message, file=sys.stderr if code else sys.stdout)
    sys.exit(code)
def fault(name):
    if name in s["faults"]:
        s["faults"].remove(name)
        return True
    return False
rel = s["release"]
if args[0] == "api":
    if fault("list"):
        end(1, "HTTP 502")
    if rel is None:
        end(0)
    if "second-draft" in s["faults"] and rel["assets"]:
        end(0, "true\ntrue")
    end(0, "true" if rel["draft"] else "false")
verb = args[1]
if verb == "view":
    if rel is None or fault("view"):
        end(1, "release not found")
    end(0, "\n".join(f"{n} {a[0]} {a[1]}" for n, a in rel["assets"].items()))
if verb == "create":
    assert "--draft" in args and rel is None
    s["release"] = {"draft": True, "assets": {}}
    end(1 if fault("create-timeout") else 0, "")
if verb == "upload":
    path = pathlib.Path(args[3])
    assert rel["draft"], "changed a published release"
    if fault("hang:" + path.name) or "always:" + path.name in s["faults"]:
        rel["assets"][path.name] = [0, "starter"]
        store.write_text(json.dumps(s))
        time.sleep(30)
    if fault("lost:" + path.name):
        end(0)
    rel["assets"][path.name] = [path.stat().st_size, "uploaded"]
    end(0)
if verb == "edit":
    if fault("edit"):
        end(1, "HTTP 502")
    rel["draft"] = False
    end(0)
'''


class PublishTest(unittest.TestCase):
    def publish(self, *faults, release=None):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "bin").mkdir()
            (root / "bin/gh").write_text(FAKE_GH)
            (root / "bin/gh").chmod(0o755)
            (root / "files").mkdir()
            for name, size in (("a.zip", 3), ("b.dmg", 5), ("SHA256SUMS.txt", 7)):
                (root / "files" / name).write_bytes(b"x" * size)
            state = root / "state.json"
            state.write_text(json.dumps({"release": release, "faults": list(faults), "calls": []}))
            env = os.environ | {
                "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
                "FAKE_GH_STATE": str(state),
                "GH_REPO": "owner/repo",
                "RELEASE_RETRY_SECONDS": "0",
                "RELEASE_UPLOAD_TIMEOUT": "2",
            }
            run = subprocess.run(["bash", SCRIPT, "v1", root / "files"], env=env, capture_output=True, text=True)
            return run.returncode, json.loads(state.read_text())

    def assert_complete(self, result):
        code, state = result
        self.assertEqual(code, 0)
        self.assertFalse(state["release"]["draft"])
        self.assertEqual(
            state["release"]["assets"],
            {"a.zip": [3, "uploaded"], "b.dmg": [5, "uploaded"], "SHA256SUMS.txt": [7, "uploaded"]},
        )

    def test_publishes_every_file(self):
        self.assert_complete(self.publish())

    def test_a_stuck_upload_is_cut_off_and_tried_again(self):
        self.assert_complete(self.publish("hang:b.dmg"))

    def test_passing_errors_are_tried_again_without_a_second_draft(self):
        result = self.publish("list", "view", "create-timeout", "edit")
        self.assert_complete(result)
        self.assertEqual(result[1]["calls"].count("create"), 1)

    def test_goes_on_with_the_draft_of_a_failed_run(self):
        result = self.publish("list", release={"draft": True, "assets": {"b.dmg": [0, "starter"]}})
        self.assert_complete(result)
        self.assertNotIn("create", result[1]["calls"])

    def test_stays_a_draft_when_a_file_never_arrives_or_a_second_draft_shows_up(self):
        for fault in ("always:b.dmg", "lost:b.dmg", "second-draft"):
            code, state = self.publish(fault)
            self.assertNotEqual(code, 0)
            self.assertTrue(state["release"]["draft"])
            self.assertNotIn("edit", state["calls"])

    def test_a_published_release_is_only_checked(self):
        whole = {"a.zip": [3, "uploaded"], "b.dmg": [5, "uploaded"], "SHA256SUMS.txt": [7, "uploaded"]}
        self.assertEqual(self.publish(release={"draft": False, "assets": whole})[0], 0)
        code, state = self.publish("list", release={"draft": False, "assets": {"a.zip": [3, "uploaded"]}})
        self.assertNotEqual(code, 0)
        self.assertNotIn("upload", state["calls"])


if __name__ == "__main__":
    unittest.main()

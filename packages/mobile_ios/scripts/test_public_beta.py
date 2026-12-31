"""Tests public_beta.py against a small in-memory App Store Connect. No network, no credentials."""
import base64
import contextlib
import io
import os
import subprocess
import tempfile
import unittest
from unittest import mock

import public_beta
from public_beta import PublicBeta, Refused, Stop


class FakeApple:
    def __init__(self):
        self.builds = {
            "b124": {"version": "124", "processingState": "VALID", "expired": False},
            "b236": {"version": "236", "processingState": "VALID", "expired": False},
        }
        self.internal_state, self.internal_members = "IN_BETA_TESTING", []
        self.states = {"b124": "IN_BETA_TESTING", "b236": "READY_FOR_BETA_SUBMISSION"}
        self.after_submit = "WAITING_FOR_BETA_REVIEW"
        self.groups = [self.group("internal", "Team", True), self.group("public", "Public Beta", False)]
        self.members = ["b124"]
        self.notes = [{"id": "note", "attributes": {"locale": "en-US", "whatsNew": None}}]
        self.writes = []
        self.refuse = {}
        self.lose_answer = False

    @staticmethod
    def group(id, name, internal):
        return {"id": id, "attributes": {"name": name, "isInternalGroup": internal, "publicLinkEnabled": not internal,
                                         "publicLinkId": "secret-link", "publicLinkLimitEnabled": False,
                                         "hasAccessToAllBuilds": internal or None}}

    def __call__(self, method, path, params=None, body=None):
        params = params or {}
        if path.startswith("/v1/betaBuildLocalizations"):
            attributes = body["data"]["attributes"]
            if method == "PATCH" and path == "/v1/betaBuildLocalizations/note":
                self.notes[0]["attributes"].update(attributes)
            elif method == "POST" and not self.notes:
                self.notes = [{"id": "note", "attributes": attributes}]
            else:
                raise AssertionError(f"unexpected {method} to {path}")
            return {}
        if method == "POST":
            self.writes.append(path)
            if path in self.refuse:
                raise self.refuse[path]
            if path == "/v1/betaAppReviewSubmissions":
                self.states[body["data"]["relationships"]["build"]["data"]["id"]] = self.after_submit
            elif path == "/v1/betaGroups/public/relationships/builds":
                self.members += [b["id"] for b in body["data"]]
            else:
                raise AssertionError(f"unexpected write to {path}")
            if self.lose_answer:
                raise Refused(0, ["no answer"])
            return {}
        if method != "GET":
            raise AssertionError(f"unexpected {method}")
        if path == "/v1/apps":
            return {"data": [{"id": "app", "attributes": {"bundleId": "dev.verdeai.app"}}]}
        if path == "/v1/builds":
            return {"data": [{"id": i, "attributes": a} for i, a in self.builds.items()
                             if a["version"] == params["filter[version]"]]}
        if path == "/v1/betaGroups":
            return {"data": self.groups}
        if path == "/v1/betaGroups/internal/builds":
            return {"data": [{"id": i, "attributes": {"version": self.builds[i]["version"]}} for i in self.internal_members]}
        if path == "/v1/betaGroups/public/builds":
            # One build per page, so following pages is tested too.
            at = int(params.get("cursor", 0)) if params else 0
            return self.page(at)
        if path.startswith("/next/"):
            return self.page(int(path.removeprefix("/next/")))
        if path.endswith("/buildBetaDetail"):
            return {"data": {"attributes": {"externalBuildState": self.states[path.split("/")[3]],
                                            "internalBuildState": self.internal_state}}}
        if path.endswith("/betaAppReviewDetail"):
            return {"data": {"attributes": {"contactFirstName": "Private", "contactEmail": "private@example.com"}}}
        if path.endswith("/betaAppLocalizations"):
            return {"data": [{"attributes": {"locale": "en-US", "feedbackEmail": "private@example.com"}}]}
        if path.endswith("/betaBuildLocalizations"):
            return {"data": self.notes}
        if path == "/v1/betaAppReviewSubmissions":
            return {"data": []}
        raise AssertionError(f"unexpected read of {path}")

    def page(self, at):
        links = {"next": f"{public_beta.API}/next/{at + 1}"} if at + 1 < len(self.members) else {}
        return {"data": [{"id": i, "attributes": {"version": self.builds[i]["version"]}} for i in self.members[at:at + 1]],
                "links": links}


SUBMIT = "/v1/betaAppReviewSubmissions"
ASSIGN = "/v1/betaGroups/public/relationships/builds"


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.apple = FakeApple()
        self.said = []

    def run_release(self, build="236"):
        return PublicBeta(build, self.apple, sleep=lambda s: None, say=lambda *a: self.said.append(a)).release()

    def test_submits_then_assigns_and_keeps_the_old_build(self):
        self.assertEqual(self.run_release(), "WAITING_FOR_BETA_REVIEW")
        self.assertEqual(self.apple.writes, [SUBMIT, ASSIGN])
        self.assertEqual(self.apple.members, ["b124", "b236"])

    def test_what_to_test_is_filled_in_but_never_replaced(self):
        with open(public_beta.WHAT_TO_TEST, encoding="utf-8") as f:
            text = f.read().strip()
        self.assertTrue(0 < len(text) <= 4000)
        for notes, expected in ((self.apple.notes, text), ([], text),
                                ([{"id": "note", "attributes": {"locale": "en-US", "whatsNew": "By hand"}}], "By hand")):
            self.apple = FakeApple()
            self.apple.notes = notes
            self.run_release()
            self.assertEqual(self.apple.notes[0]["attributes"]["whatsNew"], expected)

    def test_running_again_changes_nothing(self):
        self.run_release()
        for state in ("WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW", "BETA_APPROVED", "IN_BETA_TESTING"):
            self.apple.states["b236"], self.apple.writes = state, []
            self.assertEqual(self.run_release(), state)
            self.assertEqual(self.apple.writes, [])

    def test_a_build_apple_already_approved_is_only_assigned(self):
        self.apple.states["b236"] = "BETA_APPROVED"
        self.run_release()
        self.assertEqual(self.apple.writes, [ASSIGN])

    def test_finishes_a_run_that_stopped_after_submitting(self):
        self.apple.states["b236"] = "IN_BETA_REVIEW"
        self.run_release()
        self.assertEqual(self.apple.writes, [ASSIGN])

    def test_a_lost_answer_is_not_a_second_submission(self):
        self.apple.lose_answer = True
        self.assertEqual(self.run_release(), "WAITING_FOR_BETA_REVIEW")
        self.assertEqual(self.apple.writes, [SUBMIT, ASSIGN])

    def test_a_refused_submission_stops_before_the_group(self):
        self.apple.refuse[SUBMIT] = Refused(422, ["ANOTHER_BUILD_IN_REVIEW"])
        with self.assertRaisesRegex(Stop, "ANOTHER_BUILD_IN_REVIEW"):
            self.run_release()
        self.assertEqual(self.apple.members, ["b124"])

    def test_a_refused_assignment_is_reported(self):
        self.apple.refuse[ASSIGN] = Refused(403, ["FORBIDDEN"])
        with self.assertRaisesRegex(Stop, "FORBIDDEN"):
            self.run_release()

    def test_states_only_a_person_can_resolve_write_nothing(self):
        for state in ("MISSING_EXPORT_COMPLIANCE", "IN_EXPORT_COMPLIANCE_REVIEW", "BETA_REJECTED", "EXPIRED", "SOMETHING_NEW"):
            self.apple.states["b236"] = state
            with self.subTest(state), self.assertRaisesRegex(Stop, state):
                self.run_release()
        self.assertEqual(self.apple.writes, [])

    def test_expired_build_writes_nothing(self):
        self.apple.builds["b236"]["expired"] = True
        self.assertRaises(Stop, self.run_release)
        self.assertEqual(self.apple.writes, [])

    def test_an_older_build_never_follows_a_newer_one(self):
        self.apple.members = ["b124", "b236"]
        self.apple.builds["b200"] = {"version": "200", "processingState": "VALID", "expired": False}
        self.apple.states["b200"] = "READY_FOR_BETA_SUBMISSION"
        with self.assertRaisesRegex(Stop, "newer build 236"):
            self.run_release("200")
        self.assertEqual(self.apple.writes, [])

    def test_waits_for_processing(self):
        build = self.apple.builds.pop("b236")
        steps = iter([None, "PROCESSING", "VALID"])

        def sleep(_):
            state = next(steps)
            if state:
                self.apple.builds["b236"] = {**build, "processingState": state}
        beta = PublicBeta("236", self.apple, sleep=sleep, say=lambda *a: None)
        self.assertEqual(beta.release(), "WAITING_FOR_BETA_REVIEW")

    def test_failed_or_endless_processing_stops(self):
        for state in ("INVALID", "FAILED", "PROCESSING"):
            self.apple.builds["b236"]["processingState"] = state
            with self.subTest(state):
                self.assertRaises(Stop, self.run_release)
        self.assertEqual(self.apple.writes, [])

    def test_missing_doubled_or_internal_group_stops(self):
        internal_only = [FakeApple.group("internal", "Public Beta", True)]
        for groups in (internal_only, [self.apple.groups[1]] * 2, []):
            self.apple.groups = groups
            self.assertRaises(Stop, self.run_release)
        self.assertEqual(self.apple.writes, [])


class OutputTests(unittest.TestCase):
    def run_main(self, *args):
        out = io.StringIO()
        with mock.patch.object(public_beta, "http", self.apple), contextlib.redirect_stdout(out), contextlib.redirect_stderr(out), \
                mock.patch.object(PublicBeta.__init__, "__defaults__", (self.apple, lambda s: None, print)), \
                mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": self.summary}):
            return public_beta.main(["public_beta.py", *args]), out.getvalue()

    def setUp(self):
        self.apple = FakeApple()
        handle, self.summary = tempfile.mkstemp()
        os.close(handle)
        self.addCleanup(os.unlink, self.summary)

    def test_review_is_not_reported_as_availability(self):
        code, text = self.run_main("release", "236")
        self.assertEqual(code, 0)
        self.assertIn("can't install it yet", text)
        self.apple.states["b236"] = "IN_BETA_TESTING"
        self.assertIn("is available to Public Beta", self.run_main("release", "236")[1])

    def test_status_only_reads_and_prints_nothing_private(self):
        code, text = self.run_main("status", "236")
        self.assertEqual((code, self.apple.writes), (0, []))
        self.assertIn("NOT available", text)
        for private in ("Private", "private@example.com", "secret-link", "Team"):
            self.assertNotIn(private, text)

    def test_status_reports_the_internal_group_on_its_own(self):
        self.assertIn("build 236 is available (IN_BETA_TESTING, in 1 of 1", self.run_main("status", "236")[1])
        self.apple.groups[0]["attributes"]["hasAccessToAllBuilds"] = False
        self.assertIn("build 236 is NOT available (IN_BETA_TESTING, in 0 of 1", self.run_main("status", "236")[1])
        self.apple.internal_members = ["b236"]
        self.assertIn("build 236 is available (IN_BETA_TESTING, in 1 of 1", self.run_main("status", "236")[1])
        self.apple.internal_state = "PROCESSING"
        self.assertIn("build 236 is NOT available (PROCESSING", self.run_main("status", "236")[1])
        self.assertEqual(self.apple.writes, [])

    def test_a_stop_fails_the_job(self):
        self.apple.states["b236"] = "BETA_REJECTED"
        self.assertEqual(self.run_main("release", "236")[0], 1)

    def test_bad_arguments(self):
        for args in (("release",), ("upload", "236"), ("release", "236; true")):
            self.assertEqual(self.run_main(*args)[0], 2)


class TokenTests(unittest.TestCase):
    def test_signature_verifies(self):
        with tempfile.TemporaryDirectory() as folder:
            key, public, signature = (os.path.join(folder, n) for n in ("key", "public", "signature"))
            subprocess.run(["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", key],
                           check=True, capture_output=True)
            subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-out", public], check=True, capture_output=True)
            with open(key) as f, mock.patch.dict(os.environ, {"ASC_KEY_ID": "k", "ASC_ISSUER_ID": "i", "ASC_KEY_P8": f.read()}):
                # Enough rounds to meet r and s values with leading zero bytes and sign bytes.
                for _ in range(300):
                    signed, _, raw = public_beta.make_token().rpartition(".")
                    raw = base64.urlsafe_b64decode(raw + "==")
                    self.assertEqual(len(raw), 64)
                    der = b""
                    for part in (raw[:32], raw[32:]):
                        part = part.lstrip(b"\0")
                        part = b"\0" + part if part[0] & 0x80 else part
                        der += b"\x02" + bytes([len(part)]) + part
                    with open(signature, "wb") as f:
                        f.write(b"\x30" + bytes([len(der)]) + der)
                    subprocess.run(["openssl", "dgst", "-sha256", "-verify", public, "-signature", signature],
                                   input=signed.encode(), check=True, capture_output=True)


if __name__ == "__main__":
    unittest.main()

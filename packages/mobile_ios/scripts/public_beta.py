#!/usr/bin/env python3
"""Gives an uploaded TestFlight build to the existing external "Public Beta" group.

public_beta.py status  <build>  only reads
public_beta.py release <build>  waits for Apple to process the build, submits it for beta review
                                if Apple wants one, and adds it to the group

"What to Test" comes from what_to_test.txt, unless the build already has some.

Safe to run again: every step first reads what Apple already has. It never uploads, creates or
edits groups, testers or links, removes builds, answers export compliance questions, or touches
the App Store. Needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8. CI logs are public, so it prints
no tester or contact details and no raw responses.
"""
import base64
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.appstoreconnect.apple.com"
BUNDLE_ID = "dev.verdeai.app"
GROUP = "Public Beta"
PROCESSING_LIMIT_S = 40 * 60
POLL_S = 30

AVAILABLE = "IN_BETA_TESTING"
IN_REVIEW = ("WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW")
APPROVED = ("BETA_APPROVED", "READY_FOR_BETA_TESTING")
LOCALE = "en-US"
WHAT_TO_TEST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "what_to_test.txt")
GROUP_SETTINGS = ("name", "isInternalGroup", "publicLinkEnabled", "publicLinkId",
                  "publicLinkLimitEnabled", "publicLinkLimit", "feedbackEnabled")


class Stop(Exception):
    """Something a person has to look at; the message is safe to print."""


class Refused(Exception):
    def __init__(self, status, codes):
        super().__init__(f"HTTP {status} {' '.join(codes)}".strip())
        self.status = status


def _b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def _raw_signature(der):
    """OpenSSL's DER signature as the 64 bytes r||s that ES256 tokens use."""
    out, pos = b"", 2
    for _ in range(2):
        size = der[pos + 1]
        out += der[pos + 2:pos + 2 + size].lstrip(b"\0").rjust(32, b"\0")
        pos += 2 + size
    return out


def make_token():
    now = int(time.time())
    header = {"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}
    claims = {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 300, "aud": "appstoreconnect-v1"}
    signed = _b64(json.dumps(header).encode()) + "." + _b64(json.dumps(claims).encode())
    # mkstemp makes the file readable by this user only.
    fd, path = tempfile.mkstemp()
    try:
        with os.fdopen(fd, "w") as f:
            f.write(os.environ["ASC_KEY_P8"].strip() + "\n")
        done = subprocess.run(["openssl", "dgst", "-sha256", "-sign", path], input=signed.encode(), capture_output=True)
    finally:
        os.unlink(path)
    if done.returncode:
        raise Stop("The App Store Connect key could not sign a request.")
    return signed + "." + _b64(_raw_signature(done.stdout))


def http(method, path, params=None, body=None):
    url = API + path + ("?" + urllib.parse.urlencode(params) if params else "")
    # Only reads are repeated here; after a failed write, release() reads what Apple has.
    for attempt in range(4 if method == "GET" else 1):
        if attempt:
            time.sleep(5 * attempt)
        request = urllib.request.Request(
            url, method=method, data=json.dumps(body).encode() if body else None,
            headers={"Authorization": "Bearer " + make_token(), "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                raw = response.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            try:
                codes = [str(x.get("code")) for x in json.load(e).get("errors", [])]
            except ValueError:
                codes = []
            error = Refused(e.code, codes)
            if e.code != 429 and e.code < 500:
                break
        except OSError:
            error = Refused(0, ["no answer"])
    raise error


class PublicBeta:
    def __init__(self, build, call=http, sleep=time.sleep, say=print):
        self.number, self.call, self.sleep, self.say = build, call, sleep, say
        apps = [a for a in call("GET", "/v1/apps", {"filter[bundleId]": BUNDLE_ID})["data"]
                if a["attributes"]["bundleId"] == BUNDLE_ID]
        if len(apps) != 1:
            raise Stop(f"Expected one app with bundle ID {BUNDLE_ID}, found {len(apps)}.")
        self.app = apps[0]["id"]

    def build(self):
        found = self.call("GET", "/v1/builds", {"filter[app]": self.app, "filter[version]": self.number})["data"]
        if len(found) > 1:
            raise Stop(f"Apple has {len(found)} builds numbered {self.number}.")
        return found[0] if found else None

    def group(self):
        groups = [g for g in self.call("GET", "/v1/betaGroups", {"filter[app]": self.app, "limit": "200"})["data"]
                  if g["attributes"]["name"] == GROUP and not g["attributes"]["isInternalGroup"]]
        if len(groups) != 1:
            raise Stop(f"Expected one external group named {GROUP}, found {len(groups)}.")
        return groups[0]["id"], {k: groups[0]["attributes"].get(k) for k in GROUP_SETTINGS}

    def group_builds(self, group):
        found, path, params = {}, f"/v1/betaGroups/{group}/builds", {"limit": "200", "fields[builds]": "version"}
        while path:
            page = self.call("GET", path, params)
            found.update((b["id"], b["attributes"]["version"]) for b in page["data"])
            path, params = page.get("links", {}).get("next", "").removeprefix(API), None
        return found

    def beta_state(self, build):
        details = self.call("GET", f"/v1/builds/{build}/buildBetaDetail")["data"]["attributes"]
        return details["externalBuildState"]

    def internal(self, build):
        """Internal groups are only counted: their names are the team's business."""
        details = self.call("GET", f"/v1/builds/{build}/buildBetaDetail")["data"]["attributes"]
        groups = [g for g in self.call("GET", "/v1/betaGroups", {"filter[app]": self.app, "limit": "200"})["data"]
                  if g["attributes"]["isInternalGroup"]]
        having = [g for g in groups if g["attributes"].get("hasAccessToAllBuilds") or build in self.group_builds(g["id"])]
        state = details.get("internalBuildState")
        return (f"Internal testing: build {self.number} is {'' if state == AVAILABLE and having else 'NOT '}available "
                f"({state}, in {len(having)} of {len(groups)} internal groups).")

    def wait_until_processed(self):
        for waited in range(0, PROCESSING_LIMIT_S + 1, POLL_S):
            build = self.build()
            state = build["attributes"]["processingState"] if build else "not listed yet"
            if state == "VALID":
                return build
            if state in ("FAILED", "INVALID"):
                raise Stop(f"Apple could not process build {self.number} ({state}).")
            self.say(f"Build {self.number} is still processing at Apple ({state}).")
            if waited < PROCESSING_LIMIT_S:
                self.sleep(POLL_S)
        raise Stop(f"Apple had not processed build {self.number} after {PROCESSING_LIMIT_S // 60} minutes.")

    def release(self):
        build = self.wait_until_processed()
        if build["attributes"].get("expired"):
            raise Stop(f"Build {self.number} has expired.")
        group, settings = self.group()
        before = self.group_builds(group)
        newer = [v for v in before.values() if v.isdigit() and int(v) > int(self.number)]
        if newer and build["id"] not in before:
            raise Stop(f"{GROUP} already has newer build {max(newer, key=int)}.")

        state = self.beta_state(build["id"])
        if state == "READY_FOR_BETA_SUBMISSION":
            self.fill_what_to_test(build["id"])
            state = self.submit(build["id"])
        if state not in (AVAILABLE, *IN_REVIEW, *APPROVED):
            raise Stop(f"Apple won't release build {self.number} to external testers ({state}). "
                       "Someone has to look at it in App Store Connect.")
        if build["id"] not in before:
            self.assign(group, build["id"])

        after = self.group_builds(group)
        if build["id"] not in after or not before.keys() <= after.keys():
            raise Stop(f"{GROUP} doesn't list the builds it should.")
        if self.group()[1] != settings:
            raise Stop(f"The settings of {GROUP} changed during this run.")
        return self.beta_state(build["id"])

    def fill_what_to_test(self, build):
        notes = {n["attributes"]["locale"]: n
                 for n in self.call("GET", f"/v1/builds/{build}/betaBuildLocalizations")["data"]}
        if any(n["attributes"].get("whatsNew") for n in notes.values()):
            return
        with open(WHAT_TO_TEST, encoding="utf-8") as f:
            text = {"whatsNew": f.read().strip()}
        if LOCALE in notes:
            note = notes[LOCALE]["id"]
            self.call("PATCH", f"/v1/betaBuildLocalizations/{note}",
                      body={"data": {"type": "betaBuildLocalizations", "id": note, "attributes": text}})
        else:
            self.call("POST", "/v1/betaBuildLocalizations", body={"data": {
                "type": "betaBuildLocalizations", "attributes": {"locale": LOCALE, **text},
                "relationships": {"build": {"data": {"type": "builds", "id": build}}}}})

    def submit(self, build):
        try:
            self.call("POST", "/v1/betaAppReviewSubmissions", body={"data": {
                "type": "betaAppReviewSubmissions",
                "relationships": {"build": {"data": {"type": "builds", "id": build}}}}})
        except Refused as refused:
            # The answer may have been lost after Apple took the submission.
            state = self.beta_state(build)
            if state == "READY_FOR_BETA_SUBMISSION":
                raise Stop(f"Apple refused build {self.number} for beta review ({refused}). If another build "
                           "is still in review, run this again once that review ends.") from None
            return state
        # The state can lag behind an accepted submission for a moment.
        for _ in range(10):
            state = self.beta_state(build)
            if state != "READY_FOR_BETA_SUBMISSION":
                break
            self.sleep(POLL_S / 5)
        return state

    def assign(self, group, build):
        try:
            self.call("POST", f"/v1/betaGroups/{group}/relationships/builds",
                      body={"data": [{"type": "builds", "id": build}]})
        except Refused as refused:
            if build not in self.group_builds(group):
                raise Stop(f"Apple refused to add build {self.number} to {GROUP} ({refused}).") from None

    def status(self):
        build = self.build()
        if not build:
            raise Stop(f"Apple has no build {self.number}.")
        a = build["attributes"]
        group, settings = self.group()
        self.say(f"Build {self.number}: processing {a['processingState']}, expired {a.get('expired')}, "
                 f"uses non-exempt encryption {a.get('usesNonExemptEncryption')}")
        reviews = self.call("GET", "/v1/betaAppReviewSubmissions", {"filter[build]": build["id"]})["data"]
        self.say("Beta review:", ", ".join(f"{r['attributes']['betaReviewState']} (submitted {r['attributes'].get('submittedDate')})"
                                            for r in reviews) or "never submitted")
        notes = self.call("GET", f"/v1/builds/{build['id']}/betaBuildLocalizations")["data"]
        self.say("What to Test filled in:", {n["attributes"]["locale"]: bool(n["attributes"].get("whatsNew")) for n in notes})
        self.say(f"{GROUP}: builds", sorted(self.group_builds(group).values()), "| public link", settings["publicLinkEnabled"],
                 "| link limit", settings["publicLinkLimit"] if settings["publicLinkLimitEnabled"] else "none")
        self.say(self.internal(build["id"]))
        for text in self.call("GET", f"/v1/apps/{self.app}/betaAppLocalizations")["data"]:
            self.say("Test information", text["attributes"]["locale"], "filled in:",
                     {k: bool(text["attributes"].get(k)) for k in ("description", "feedbackEmail", "privacyPolicyUrl")})
        review = self.call("GET", f"/v1/apps/{self.app}/betaAppReviewDetail")["data"]["attributes"]
        self.say("Review contact complete:", all(review.get(k) for k in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail")),
                 "| demo account required", review.get("demoAccountRequired"), "| review notes filled in", bool(review.get("notes")))
        return self.beta_state(build["id"]) if build["id"] in self.group_builds(group) else "NOT_IN_GROUP"


def describe(number, state):
    if state == AVAILABLE:
        return f"Build {number} is available to {GROUP} testers."
    if state in IN_REVIEW:
        return f"Build {number} is waiting for Apple's beta review ({state}). {GROUP} testers can't install it yet."
    return f"Build {number} is NOT available to {GROUP} testers ({state})."


def main(argv):
    if len(argv) != 3 or argv[1] not in ("status", "release") or not argv[2].isdigit():
        print("usage: public_beta.py status|release <build number>", file=sys.stderr)
        return 2
    try:
        line, code = describe(argv[2], getattr(PublicBeta(argv[2]), argv[1])()), 0
    except (Stop, Refused) as problem:
        line, code = f"{GROUP}: stopped. {problem}", 1
    print(line)
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv))

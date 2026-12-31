"""Offline checks for GitHub Actions version publication."""

import base64
import importlib.util
import json
import subprocess
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "version_release", ROOT / ".github/scripts/version_release.py"
)
release = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = release
SPEC.loader.exec_module(release)

BEFORE = "1" * 40
SOURCE = "2" * 40
FORMULA = "3" * 40
FOREIGN = "4" * 40
ANNOTATION = "5" * 40
OLD_VERSION = "0.3.0"
VERSION = "0.10.0"
TAG = "v" + VERSION
OLD_FORMULA = (
    b'class BrewCurlGhd < Formula\n'
    b'  url "https://github.com/ercJuL/homebrew-brew-curl-ghd.git",\n'
    b'      tag:      "v0.3.0",\n'
    b'      revision: "1111111111111111111111111111111111111111"\n'
    b'  version "0.3.0"\n'
    b'  head "https://github.com/ercJuL/homebrew-brew-curl-ghd.git", branch: "main"\n'
    b'end\n'
)
NEW_FORMULA = OLD_FORMULA.replace(b"v0.3.0", b"v0.10.0").replace(
    BEFORE.encode(), SOURCE.encode()
).replace(b'  version "0.3.0"', b'  version "0.10.0"')
CANDIDATE = release.Candidate(SOURCE, VERSION, NEW_FORMULA)
ENV = {"GITHUB_EVENT_NAME": "push", "GITHUB_REPOSITORY": release.REPO,
       "GITHUB_REF": release.MAIN, "GITHUB_SHA": SOURCE}
EVENT = {"repository": {"full_name": release.REPO}, "ref": release.MAIN,
         "before": BEFORE, "after": SOURCE, "created": False, "deleted": False, "forced": False}


def source_blob(version):
    return f'module BrewCurlGhd\n  VERSION = "{version}"\nend\n'.encode()


def candidate(old=OLD_VERSION, new=VERSION, parent=OLD_VERSION, formula=OLD_FORMULA):
    objects = {
        ("rev-parse", "HEAD"): SOURCE.encode() + b"\n",
        ("merge-base", "--is-ancestor", BEFORE, SOURCE): b"",
        ("show", f"{BEFORE}:{release.SOURCE}"): source_blob(old),
        ("show", f"{SOURCE}:{release.SOURCE}"): source_blob(new),
        ("show", f"{SOURCE}^1:{release.SOURCE}"): source_blob(parent),
        ("show", f"{SOURCE}:{release.FORMULA}"): formula,
        ("show", f"{BEFORE}:{release.FORMULA}"): OLD_FORMULA,
    }
    with patch.object(release, "git", side_effect=lambda *args: objects[args]):
        return release.candidate_from_push(EVENT, ENV)


def commit_object(sha):
    return {"type": "commit", "sha": sha}


def release_object(tag=TAG, source=SOURCE, draft=False, prerelease=False):
    return {"tag_name": tag, "target_commitish": source, "draft": draft, "prerelease": prerelease}


class FakeGitHub(release.GitHub):
    """Only implement the GitHub endpoints and compare-and-swap semantics used here."""

    def __init__(self):
        self.head = SOURCE
        self.tags = {"v0.3.0": commit_object(BEFORE)}
        self.released = {"v0.3.0": release_object("v0.3.0", BEFORE)}
        self.formula = None
        self.writes = []
        self.attempts = []
        self.race = None
        self.fail_release_once = False
        self.commit_paths = [(release.FORMULA, "modified")]

    def request(self, method, path, body=None, allowed=()):
        if method == "POST":
            self.attempts.append(path)
        if path == "/graphql":
            assert method == "POST" and "createCommitOnBranch" in body["query"]
            inputs = body["variables"]["input"]
            assert inputs["branch"] == {"repositoryNameWithOwner": release.REPO, "branchName": "main"}
            assert inputs["expectedHeadOid"] == SOURCE
            assert [item["path"] for item in inputs["fileChanges"]["additions"]] == [release.FORMULA]
            if self.race == "stale":
                self.head = FOREIGN
            if self.race == "matching":
                self.apply_formula(NEW_FORMULA)
            if self.head != inputs["expectedHeadOid"]:
                return {"errors": [{"message": "Expected HEAD mismatch"}]}
            self.apply_formula(base64.b64decode(inputs["fileChanges"]["additions"][0]["contents"]))
            return {"data": {"createCommitOnBranch": {"commit": {"oid": FORMULA}}}}

        prefix = f"/repos/{release.REPO}/"
        assert path.startswith(prefix)
        endpoint = path[len(prefix):]
        if (method, endpoint) == ("GET", "git/ref/heads/main"):
            return {"ref": release.MAIN, "object": commit_object(self.head)}
        if method == "GET" and endpoint.startswith("commits/"):
            head = endpoint.split("/")[-1]
            return {"sha": head, "parents": [{"sha": SOURCE if head == FORMULA else BEFORE}],
                    "files": [{"filename": name, "status": status} for name, status in self.commit_paths]}
        if (method, endpoint) == ("GET", f"contents/{release.FORMULA}?ref={FORMULA}"):
            return {"encoding": "base64", "content": base64.b64encode(self.formula).decode()}
        if (method, endpoint) == ("GET", "git/matching-refs/tags/v"):
            return [{"ref": f"refs/tags/{tag}"} for tag in self.tags]
        if (method, endpoint) == ("GET", "releases?per_page=100&page=1"):
            return list(self.released.values())
        if method == "GET" and endpoint.startswith("git/ref/tags/"):
            tag = endpoint.split("/")[-1]
            assert 404 in allowed
            if tag in self.tags:
                return {"ref": f"refs/tags/{tag}", "object": self.tags[tag]}
            return None
        if (method, endpoint) == ("GET", f"git/tags/{ANNOTATION}"):
            return {"sha": ANNOTATION, "object": commit_object(SOURCE)}
        if (method, endpoint) == ("POST", "git/refs"):
            assert body == {"ref": "refs/tags/" + TAG, "sha": SOURCE}
            self.writes.append("tag")
            self.tags[TAG] = commit_object(SOURCE)
            return {}
        if (method, endpoint) == ("POST", "releases"):
            assert self.head == FORMULA and self.tag_exists(CANDIDATE)
            assert {key: body[key] for key in release_object()} == release_object()
            if self.fail_release_once:
                self.fail_release_once = False
                raise release.ReleaseError("Temporary release failure")
            self.writes.append("release")
            self.released[TAG] = release_object()
            return self.released[TAG]
        raise AssertionError((method, endpoint, body))

    def apply_formula(self, formula):
        self.head = FORMULA
        self.formula = formula
        self.writes.append("formula")


class CandidateTests(unittest.TestCase):
    def test_formula_upgrade_preserves_setup_guidance(self):
        formula = (ROOT / release.FORMULA).read_bytes()
        updated = release.update_formula(formula, VERSION, SOURCE)
        for contents in (formula, updated):
            caveats = contents.split(b"  def caveats\n", 1)[1].split(b"    EOS", 1)[0]
            self.assertNotIn(b"installed but not enabled", caveats)
            self.assertIn(b"already selected", caveats)
            self.assertLess(caveats.index(b"brew-curl-ghd status"), caveats.index(b"brew-curl-ghd enable"))
    def test_version_bump_and_only_three_byte_ranges_change(self):
        self.assertEqual(candidate(), CANDIDATE)
        crlf = OLD_FORMULA.replace(b"\n", b"\r\n")
        self.assertEqual(release.update_formula(crlf, VERSION, SOURCE),
                         NEW_FORMULA.replace(b"\n", b"\r\n"))

    def test_enable_current_version_and_generated_formula_commits_are_noops(self):
        self.assertIsNone(candidate(new=OLD_VERSION))
        self.assertIsNone(candidate(old=VERSION, new=VERSION, formula=NEW_FORMULA))

    def test_real_git_source_bump_uses_the_tested_commit(self):
        with tempfile.TemporaryDirectory() as scratch:
            checkout = Path(scratch)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "user.name=Offline Test", "-c", "user.email=test@example.invalid",
                     "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                     "-C", scratch, *args], stderr=subprocess.STDOUT
                )

            git("init", "-q")
            for path, content in ((release.SOURCE, source_blob(OLD_VERSION)), (release.FORMULA, OLD_FORMULA)):
                file = checkout / path
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(content)
            git("add", "--", release.SOURCE, release.FORMULA)
            git("commit", "-qm", "Initial source and Formula")
            before = git("rev-parse", "HEAD").decode().strip()
            (checkout / release.SOURCE).write_bytes(source_blob(VERSION))
            git("commit", "-qam", "Bump VERSION")
            after = git("rev-parse", "HEAD").decode().strip()
            with patch.object(release, "git", side_effect=git):
                result = release.candidate_from_push({**EVENT, "before": before, "after": after},
                                                      {**ENV, "GITHUB_SHA": after})
            self.assertEqual(result, release.Candidate(after, VERSION, NEW_FORMULA.replace(
                SOURCE.encode(), after.encode()
            )))

    def test_wrong_event_ref_repository_or_push_kind_is_noop(self):
        cases = [(EVENT, {**ENV, "GITHUB_EVENT_NAME": "pull_request"}),
                 (EVENT, {**ENV, "GITHUB_REPOSITORY": "elsewhere/tap"}),
                 ({**EVENT, "ref": "refs/tags/v0.10.0"}, ENV)]
        cases += [({**EVENT, flag: True}, ENV) for flag in ("created", "deleted", "forced")]
        with patch.object(release, "git", side_effect=AssertionError("unexpected Git call")):
            for event, env in cases:
                with self.subTest(event=event, env=env):
                    self.assertIsNone(release.candidate_from_push(event, env))

    def test_no_change_does_not_construct_transport_or_need_token(self):
        with tempfile.TemporaryDirectory() as scratch:
            event_path = Path(scratch) / "event.json"
            event_path.write_text(json.dumps(EVENT), encoding="utf-8")
            env = {**ENV, "GITHUB_EVENT_PATH": str(event_path)}
            with patch.dict(release.os.environ, env, clear=True), \
                 patch.object(release, "candidate_from_push", return_value=None), \
                 patch.object(release, "GitHub", side_effect=AssertionError("unexpected API")):
                self.assertEqual(release.main(), 0)

    def test_downgrade_leading_zero_and_prerelease_fail(self):
        for new in ("0.2.0", "0.03.1", "1.0.0-rc.1", "1.0.0+build", "1.0"):
            with self.subTest(new=new), self.assertRaises(release.ReleaseError):
                candidate(new=new)

    def test_invalid_formula_or_mismatched_source_are_rejected(self):
        with self.assertRaises(release.ReleaseError):
            candidate(formula=NEW_FORMULA)
        with self.assertRaises(release.ReleaseError):
            candidate(parent=VERSION)
        with self.assertRaises(release.ReleaseError):
            release.update_formula(OLD_FORMULA.replace(b"v0.3.0", b"v0.2.0"), VERSION, SOURCE)
        with self.assertRaises(release.ReleaseError):
            release.update_formula(OLD_FORMULA + b'  version "0.4.0"\n', VERSION, SOURCE)
        with self.assertRaises(release.ReleaseError):
            release.source_version(source_blob(VERSION) * 2)
        with patch.object(release, "git", return_value=FOREIGN.encode()):
            with self.assertRaises(release.ReleaseError):
                release.candidate_from_push(EVENT, ENV)


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.api = FakeGitHub()

    def test_publish_in_order_and_rerun_has_no_writes(self):
        release.publish(CANDIDATE, self.api)
        self.assertEqual(self.api.writes, ["tag", "formula", "release"])
        self.assertEqual(self.api.formula, NEW_FORMULA)
        self.assertEqual(self.api.tags[TAG], commit_object(SOURCE))
        self.assertEqual(self.api.released[TAG], release_object())
        self.api.attempts.clear()
        release.publish(CANDIDATE, self.api)
        self.assertEqual(self.api.attempts, [])

    def test_resume_after_a_matching_annotated_tag(self):
        self.api.tags[TAG] = {"type": "tag", "sha": ANNOTATION}
        release.publish(CANDIDATE, self.api)
        self.assertEqual(self.api.tags[TAG], {"type": "tag", "sha": ANNOTATION})
        self.assertEqual(self.api.writes, ["formula", "release"])

    def test_resume_after_tag_and_formula_but_release_api_failed(self):
        self.api.fail_release_once = True
        with self.assertRaisesRegex(release.ReleaseError, "Temporary release failure"):
            release.publish(CANDIDATE, self.api)
        self.assertEqual(self.api.writes, ["tag", "formula"])
        release.publish(CANDIDATE, self.api)
        self.assertEqual(self.api.writes, ["tag", "formula", "release"])

    def test_conflicting_tag_release_and_newer_history_do_not_write(self):
        for tags, releases in [({TAG: commit_object(FOREIGN)}, {}),
                               ({"v1.0.0": commit_object(FOREIGN)}, {}),
                               ({}, {TAG: release_object(source=FOREIGN)}),
                               ({}, {TAG: release_object(draft=True)}),
                               ({}, {TAG: release_object(prerelease=True)}),
                               ({}, {"v1.0.0": release_object("v1.0.0")})]:
            with self.subTest(tags=tags, releases=releases):
                api = FakeGitHub()
                api.tags.update(tags)
                api.released.update(releases)
                with self.assertRaises(release.ReleaseError):
                    release.publish(CANDIDATE, api)
                self.assertEqual(api.attempts, [])

    def test_stale_start_or_unrelated_formula_commit_does_not_write(self):
        self.api.head = FOREIGN
        release.publish(CANDIDATE, self.api)
        self.api.head = FORMULA
        self.api.formula = NEW_FORMULA
        self.api.commit_paths.append(("README.md", "modified"))
        release.publish(CANDIDATE, self.api)
        self.assertEqual(self.api.attempts, [])

    def test_main_advance_during_formula_commit_is_atomic(self):
        self.api.race = "stale"
        with self.assertRaisesRegex(release.ReleaseError, "rejected the Formula commit"):
            release.publish(CANDIDATE, self.api)
        self.assertEqual(self.api.writes, ["tag"])
        self.assertEqual(self.api.head, FOREIGN)
        self.assertNotIn(TAG, self.api.released)

    def test_concurrent_matching_formula_commit_is_reused(self):
        self.api.race = "matching"
        release.publish(CANDIDATE, self.api)
        self.assertEqual(self.api.writes, ["tag", "formula", "release"])


class WorkflowTests(unittest.TestCase):
    def test_publication_depends_on_both_platforms_and_trusted_push(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        caller, gate = ci.split("\n  release:\n", 1)
        reusable = (ROOT / ".github/workflows/release.yml").read_text()
        self.assertIn("os: [macos-latest, ubuntu-latest]", caller)
        self.assertIn("python3 test/homebrew_integration.py --offline", caller)
        self.assertIn("python3 test/version_release_test.py", caller)
        self.assertNotIn("contents: write", caller)
        self.assertIn("needs: test", gate)
        self.assertIn("needs.test.result == 'success'", gate)
        self.assertIn("uses: ./.github/workflows/release.yml", gate)
        for workflow in (gate, reusable):
            self.assertIn("github.event_name == 'push'", workflow)
            self.assertIn("github.repository == 'ercJuL/homebrew-brew-curl-ghd'", workflow)
            self.assertIn("github.ref == 'refs/heads/main'", workflow)
            self.assertIn("!github.event.forced", workflow)
            self.assertEqual(workflow.count("contents: write"), 1)
        self.assertIn("on:\n  workflow_call:\n", reusable)
        self.assertIn("ref: ${{ github.sha }}", reusable)
        self.assertIn("persist-credentials: false", reusable)
        self.assertIn("cancel-in-progress: false", reusable)
        self.assertIn("GH_TOKEN: ${{ github.token }}", reusable)
        self.assertIn("run: python3 .github/scripts/version_release.py", reusable)
        self.assertNotIn("pull_request_target", ci + reusable)


if __name__ == "__main__":
    unittest.main()

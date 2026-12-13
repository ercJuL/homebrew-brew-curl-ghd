"""Publish a stable version from the exact source tested by CI."""

import base64
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, Request, build_opener


REPO = "ercJuL/homebrew-brew-curl-ghd"
MAIN = "refs/heads/main"
API = "https://api.github.com"
SOURCE = "libexec/homebrew-compat.rb"
FORMULA = "Formula/brew-curl-ghd.rb"
VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
SOURCE_VERSION = re.compile(rb"^[ \t]*VERSION[ \t]*=[ \t]*([^\r\n]*)", re.M)
FORMULA_PIN = re.compile(
    rb'^  url "https://github\.com/ercJuL/homebrew-brew-curl-ghd\.git",[ \t]*\r?\n'
    rb' +tag:[ \t]*"(?P<tag>[^"\r\n]+)",[ \t]*\r?\n'
    rb' +revision:[ \t]*"(?P<revision>[^"\r\n]+)"[ \t]*\r?\n'
    rb'^  version "(?P<version>[^"\r\n]+)"[ \t]*\r?$',
    re.M,
)


class ReleaseError(RuntimeError):
    pass


def require(condition, message):
    if not condition:
        raise ReleaseError(message)


def oid(value):
    require(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{40}", value)
            and value != "0" * 40, "Expected a nonzero Git commit or object ID")
    return value


def version_key(value):
    require(re.fullmatch(VERSION, value), "Expected a stable X.Y.Z version")
    return tuple(map(int, value.split(".")))


def source_version(contents):
    declarations = SOURCE_VERSION.findall(contents)
    require(len(declarations) == 1, "Expected exactly one source VERSION assignment")
    literal = re.fullmatch(rb'"([0-9.]+)"[ \t]*', declarations[0])
    require(literal, "Expected a literal stable source VERSION")
    return literal[1].decode("ascii")


def update_formula(contents, version, source):
    matches = list(FORMULA_PIN.finditer(contents))
    versions = re.findall(rb"^  version[ \t(]", contents, re.M)
    require(len(matches) == len(versions) == 1, "Expected one stable Formula source pin")
    pin = matches[0]
    old_version = pin["version"].decode("ascii")
    require(pin["tag"] == b"v" + pin["version"], "Formula version and tag disagree")
    oid(pin["revision"].decode("ascii"))
    require(version_key(version) > version_key(old_version), "VERSION must exceed Formula version")

    replacements = {"tag": "v" + version, "revision": source, "version": version}
    # Replace from right to left so the original byte offsets stay valid.
    for field in ("version", "revision", "tag"):
        start, end = pin.span(field)
        contents = contents[:start] + replacements[field].encode("ascii") + contents[end:]
    return contents


@dataclass(frozen=True)
class Candidate:
    source: str
    version: str
    formula: bytes

    @property
    def tag(self):
        return "v" + self.version


def git(*args):
    return subprocess.check_output(["git", *args])


def candidate_from_push(event, env):
    if (env.get("GITHUB_EVENT_NAME") != "push" or env.get("GITHUB_REPOSITORY") != REPO
            or env.get("GITHUB_REF") != MAIN or event.get("ref") != MAIN
            or event.get("repository", {}).get("full_name") != REPO
            or any(event.get(flag) is not False for flag in ("created", "deleted", "forced"))):
        return None

    before, source = oid(event.get("before")), oid(event.get("after"))
    require(source == env.get("GITHUB_SHA") == git("rev-parse", "HEAD").decode().strip(),
            "Checkout does not match the tested push SHA")
    if before == source:
        return None
    git("merge-base", "--is-ancestor", before, source)
    old = source_version(git("show", f"{before}:{SOURCE}"))
    new = source_version(git("show", f"{source}:{SOURCE}"))
    if version_key(new) == version_key(old):
        return None
    require(version_key(new) > version_key(old), "VERSION must increase on the main push")

    parent_version = source_version(git("show", f"{source}^1:{SOURCE}"))
    require(version_key(new) > version_key(parent_version),
            "The tested push tip must contain the VERSION bump")
    formula = git("show", f"{source}:{FORMULA}")
    require(formula == git("show", f"{before}:{FORMULA}"),
            "The VERSION bump must leave Formula updates to CI")
    return Candidate(source, new, update_formula(formula, new, source))


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class GitHub:
    def __init__(self, token):
        self.opener = build_opener(NoRedirect())
        self.headers = {
            "Authorization": "Bearer " + token,
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "Content-Type": "application/json",
        }

    def request(self, method, path, body=None, allowed=()):
        data = None if body is None else json.dumps(body).encode("utf-8")
        req = Request(API + path, data=data, headers=self.headers, method=method)
        try:
            with self.opener.open(req, timeout=30) as response:
                return json.load(response)
        except HTTPError as error:
            error.close()
            if error.code in allowed:
                return None
            raise ReleaseError(f"GitHub {method} {path}: HTTP {error.code}") from None
        except (URLError, TimeoutError, OSError, ValueError):
            raise ReleaseError(f"GitHub {method} {path}: transport or response failure") from None

    def rest(self, method, path, body=None, allowed=()):
        return self.request(method, f"/repos/{REPO}/{path}", body, allowed)

    def main_state(self, candidate):
        ref = self.rest("GET", "git/ref/heads/main")
        require(ref["ref"] == MAIN and ref["object"]["type"] == "commit", "Invalid main ref")
        head = oid(ref["object"]["sha"])
        if head == candidate.source:
            return "source"

        commit = self.rest("GET", f"commits/{head}")
        paths = [(item["filename"], item["status"]) for item in commit["files"]]
        if (commit["sha"] != head or [p["sha"] for p in commit["parents"]] != [candidate.source]
                or paths != [(FORMULA, "modified")]):
            return "stale"
        content = self.rest("GET", f"contents/{FORMULA}?ref={head}")
        require(content["encoding"] == "base64", "Invalid Formula encoding")
        if base64.b64decode(content["content"]) == candidate.formula:
            return "formula"
        return "stale"

    def tag_exists(self, candidate):
        ref_name = f"refs/tags/{candidate.tag}"
        ref = self.rest("GET", f"git/ref/tags/{candidate.tag}", allowed=(404,))
        if ref is None:
            return False
        require(ref["ref"] == ref_name, "Invalid tag ref")
        target = ref["object"]
        seen = set()
        while target["type"] == "tag":
            tag_oid = oid(target["sha"])
            require(tag_oid not in seen and len(seen) < 16, "Invalid annotated tag chain")
            seen.add(tag_oid)
            annotation = self.rest("GET", f"git/tags/{tag_oid}")
            require(annotation["sha"] == tag_oid, "Invalid annotated tag response")
            target = annotation["object"]
        require(target["type"] == "commit" and target["sha"] == candidate.source,
                f"Tag {candidate.tag} points to a different object")
        return True

    def releases(self):
        page = 1
        while True:
            items = self.rest("GET", f"releases?per_page=100&page={page}")
            require(isinstance(items, list), "Invalid releases response")
            yield from items
            if len(items) < 100:
                return
            page += 1

    def verify_history(self, candidate):
        tags = self.rest("GET", "git/matching-refs/tags/v")
        require(isinstance(tags, list), "Invalid tags response")
        key = version_key(candidate.version)
        for item in tags:
            match = re.fullmatch(r"refs/tags/v(" + VERSION + ")", item["ref"])
            if match:
                require(version_key(match[1]) <= key, "A newer stable version tag already exists")

        found = False
        for item in self.releases():
            tag = item["tag_name"]
            if tag == candidate.tag:
                require(not found, f"Multiple releases for {candidate.tag}")
                self.verify_release(candidate, item)
                found = True
            elif not item["draft"] and not item["prerelease"]:
                match = re.fullmatch(r"v(" + VERSION + ")", tag)
                if match:
                    require(version_key(match[1]) < key, "A newer stable release already exists")
        return found

    @staticmethod
    def verify_release(candidate, info):
        require(info["tag_name"] == candidate.tag and info["target_commitish"] == candidate.source
                and info["draft"] is False and info["prerelease"] is False,
                f"Release {candidate.tag} conflicts with the tested source or stable status")

    def create_tag(self, candidate):
        self.rest("POST", "git/refs", {"ref": "refs/tags/" + candidate.tag, "sha": candidate.source},
                  allowed=(409, 422))
        require(self.tag_exists(candidate), f"Could not create tag {candidate.tag}")

    def commit_formula(self, candidate):
        # This comparison and the branch update are a single server-side operation.
        query = """mutation($input: CreateCommitOnBranchInput!) {
          createCommitOnBranch(input: $input) { commit { oid } }
        }"""
        inputs = {
            "branch": {"repositoryNameWithOwner": REPO, "branchName": "main"},
            "message": {"headline": f"Update Formula for {candidate.tag}"},
            "expectedHeadOid": candidate.source,
            "fileChanges": {"additions": [{
                "path": FORMULA, "contents": base64.b64encode(candidate.formula).decode("ascii"),
            }]},
        }
        result = self.request("POST", "/graphql", {"query": query, "variables": {"input": inputs}})
        if result.get("errors"):
            # A racing rerun might have committed the same bytes; validate that commit below.
            require(self.main_state(candidate) == "formula", "GitHub rejected the Formula commit")
            return
        oid(result["data"]["createCommitOnBranch"]["commit"]["oid"])

    def create_release(self, candidate):
        info = self.rest("POST", "releases", {
            "tag_name": candidate.tag,
            "target_commitish": candidate.source,
            "name": candidate.tag,
            "draft": False,
            "prerelease": False,
            "make_latest": "legacy",
            "generate_release_notes": True,
        }, allowed=(409, 422))
        if info is None:
            info = self.rest("GET", f"releases/tags/{candidate.tag}", allowed=(404,))
        require(info is not None, f"Could not create release {candidate.tag}")
        self.verify_release(candidate, info)


def publish(candidate, github):
    state = github.main_state(candidate)
    if state == "stale":
        print("Main moved past the tested source; skipping this publication.")
        return

    released = github.verify_history(candidate)
    tagged = github.tag_exists(candidate)
    if released:
        require(tagged and state == "formula", "Existing release is missing its matching tag or Formula")
        print(f"{candidate.tag} is already published.")
        return

    if not tagged:
        require(state == "source" and github.main_state(candidate) == "source",
                "Main moved or the Formula commit is missing its source tag")
        github.create_tag(candidate)
    if state == "source":
        github.commit_formula(candidate)
    require(github.main_state(candidate) == "formula", "Main no longer has the matching Formula commit")
    require(github.tag_exists(candidate), "The source tag disappeared before release")
    if not github.verify_history(candidate):
        require(github.main_state(candidate) == "formula", "Main moved before the Release was created")
        github.create_release(candidate)
    print(f"Published {candidate.tag} from {candidate.source}.")


def main():
    try:
        event_path = Path(os.environ["GITHUB_EVENT_PATH"])
        event = json.loads(event_path.read_bytes())
        candidate = candidate_from_push(event, os.environ)
        if candidate is None:
            print("No publishable VERSION change.")
        else:
            publish(candidate, GitHub(os.environ["GH_TOKEN"]))
    except (ReleaseError, KeyError, TypeError, ValueError, OSError, subprocess.CalledProcessError) as error:
        # Do not print raw responses or environment data into Actions logs.
        message = str(error) if isinstance(error, ReleaseError) else type(error).__name__
        print(f"Version release stopped: {message}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

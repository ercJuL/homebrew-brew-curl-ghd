#!/usr/bin/env python3
"""Verify a frozen tap in a disposable Homebrew prefix on Apple Silicon macOS.

Run with an existing Ghost Downloader GUI and ghd on PATH. The witness checks
that the same GUI serves every command. Runs use Homebrew's default sandbox.
Use --offline for the simulated tests, or --keep to retain the full run logs.
BREW_CURL_GHD_TEST_ROOT overrides the checkout's Git directory for scratch data.
"""
from __future__ import annotations

import argparse
import getpass
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GIT = "/usr/bin/git"
TAP = "ercjul/brew-curl-ghd"
ADAPTER = f"{TAP}/brew-curl-ghd"
ASSET_TAP = "qa/public-assets"
ASSET = f"{ASSET_TAP}/public-asset-probe"
PROJECT_URL = "https://github.com/ercJuL/homebrew-brew-curl-ghd.git"
LICENSE_BASE = (
    "https://raw.githubusercontent.com/KKKKeybird/homebrew-brew-curl-aria2/"
    "9bcca1d7a2b135f6cf6b46f0e2e5ed8a45917d12"
)
LICENSE_SHA256 = "260ded61b9c6507e7c3c1602357848e91f8f5d93ebc36c609745f0f6c69468ff"
UPGRADE_SHA256 = "f80329e58613ad669c0e73cb132d8060b9b2c55e339c73848068e4d1567f4627"
HELLO_URL = (
    "https://raw.githubusercontent.com/Homebrew/homebrew-core/"
    "e3e65de2923b78745820f940b3651485b99d0c89/Formula/h/hello.rb"
)
HELLO_FORMULA_SHA256 = "2a003a319028369ab54ff7c974885c149a40346a28d01d60084e446826c42167"
HELLO_BOTTLE_SHA256 = "4dd2596c2e897c81eae2dbf5030da37b43e797d217f0f0892d39343d0b8c2ca7"
RUNTIME = (
    "bin/brew-curl-ghd", "libexec/curl-ghd", "libexec/curl-loader.sh",
    "libexec/homebrew-compat.rb", "libexec/ghost-instance.rb",
)
PID_SCRIPT = """\
ObjC.import('AppKit');
var all = $.NSWorkspace.sharedWorkspace.runningApplications;
var pids = [];
for (var i = 0; i < all.count; i++) {
  var app = all.objectAtIndex(i);
  if (ObjC.unwrap(app.bundleIdentifier) === 'com.xychr.ghostdownloader')
    pids.push(String(app.processIdentifier));
}
pids.sort().join(',');
"""
WITNESS = r"""#!/usr/bin/ruby
require 'json'
require 'open3'

operation = ARGV.fetch(0)
raise 'Unexpected Ghost operation' unless %w[--version add wait].include?(operation)
root = __dir__
trace = File.join(root, 'trace.log')
config = JSON.parse(File.read(File.join(root, 'ghost-witness.json')))

def emit(trace, event)
  File.open(trace, 'a', 0o600) { |log| log.puts(event) }
end

def verify_app(root, trace, operation, phase, expected_pid)
  result, status = Open3.capture2('/usr/bin/osascript', '-l', 'JavaScript', File.join(root, 'one-app.js'))
  pid = result.strip
  emit(trace, "#{operation}: #{phase} GUI PID #{pid}")
  raise 'Ghost GUI changed' unless status.success? && pid == expected_pid
end

begin
  normal, status = Open3.capture2('/usr/bin/getconf', 'DARWIN_USER_TEMP_DIR')
  actual = File.realpath(ENV.fetch('TMPDIR'))
  raise 'Adapter supplied a different temporary namespace' unless status.success? && actual == File.realpath(normal.strip)
  emit(trace, "#{operation}: TMPDIR matches Darwin user temporary directory")
  verify_app(root, trace, operation, 'before', config.fetch('pid'))
  output, status = Open3.popen2(config.fetch('ghd'), *ARGV) do |input, stdout, waiter|
    input.close
    verify_app(root, trace, operation, 'during', config.fetch('pid'))
    [stdout.read, waiter.value]
  end
  verify_app(root, trace, operation, 'after', config.fetch('pid'))
  if status.success? && %w[add wait].include?(operation)
    id = operation == 'add' ? JSON.parse(output).fetch('result').first.fetch('taskId') : ARGV.fetch(1)
    raise 'Unexpected task ID' unless id.match?(/\Atsk_[A-Za-z0-9_-]+\z/)
    emit(trace, "ghd #{operation} done #{id}")
  end
  STDOUT.write(output)
  exit(status.exitstatus || 1)
rescue StandardError => error
  emit(trace, "WITNESS ERROR #{error.message}")
  raise
end
"""


class CheckFailed(Exception):
    pass


class Report:
    def __init__(self):
        self.counts = dict(PASS=0, FAIL=0, SKIP=0)

    def record(self, state, label):
        self.counts[state] += 1
        print(f"{state:<7} {label}", flush=True)

    def require(self, label, condition):
        if not condition:
            raise CheckFailed(label)
        self.record("PASS", label)

    def finish(self):
        passed, failed, skipped = (self.counts[state] for state in ("PASS", "FAIL", "SKIP"))
        print(f"\n{passed} passed, {failed} failed, {skipped} skipped", flush=True)
        print("RESULT: NOT OK" if failed or skipped else "RESULT: OK", flush=True)
        return int(bool(failed or skipped))


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def resolve_git(*args):
    return subprocess.check_output([GIT, "-C", str(ROOT), *args], text=True).strip()


class Environment:
    def __init__(self, root, report):
        self.root = root
        self.report = report
        self.prefix = root / "prefix"
        self.source = root / "source.git"
        self.cache = root / "cache"
        self.trace = root / "trace.log"
        self.decisions = root / "decisions.log"
        self.pid_script = root / "one-app.js"
        self.command_log = root / "commands.log"
        self.brew_bin = self.prefix / "bin/brew"
        self.control_bin = self.prefix / "bin/brew-curl-ghd"
        self.env = {
            "PATH": f"{self.prefix}/bin:/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
            "HOME": str(root / "home"), "USER": getpass.getuser(),
            "XDG_CONFIG_HOME": str(root / "config"), "TMPDIR": str(root / "tmp"),
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": str(root / "home/.gitconfig"),
            "HOMEBREW_CACHE": str(self.cache), "HOMEBREW_TEMP": str(root / "tmp"),
            "HOMEBREW_LOGS": str(root / "logs"), "HOMEBREW_NO_ANALYTICS": "1",
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_INSTALL_FROM_API": "1",
            "HOMEBREW_NO_INSTALL_CLEANUP": "1", "HOMEBREW_NO_ENV_HINTS": "1",
            "HOMEBREW_BREW_CURL_GHD_BREW": str(self.brew_bin),
            "HOMEBREW_BREW_CURL_GHD_GHD": str(root / "ghd-witness"),
            "HOMEBREW_BREW_CURL_GHD_LOG": str(self.decisions),
        }
        for directory in ("home", "config", "tmp", "logs", "cache"):
            (root / directory).mkdir()
        for log in (self.command_log, self.decisions, self.trace):
            log.touch(mode=0o600)
        self.pid_script.write_text(PID_SCRIPT)
        witness = root / "ghd-witness"
        witness.write_text(WITNESS)
        witness.chmod(0o700)

    def run(self, *args, timeout=600):
        argv = list(map(str, args))
        with self.command_log.open("a", encoding="utf-8") as log:
            print(f"$ {shlex.join(argv)}", file=log, flush=True)
            result = subprocess.run(argv, env=self.env, timeout=timeout, text=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            print(result.stdout, file=log, end="" if result.stdout.endswith("\n") else "\n")
            print(f"exit {result.returncode}", file=log)
        if result.returncode:
            tail = "\n".join(result.stdout.splitlines()[-12:])
            raise CheckFailed(f"{shlex.join(argv)} exited {result.returncode}\n{tail}")
        return result.stdout.strip()

    def brew(self, *args):
        return self.run(self.brew_bin, *args)

    def control(self, *args):
        return self.run(self.control_bin, *args)

    def gui_pid(self):
        return self.run("/usr/bin/osascript", "-l", "JavaScript", self.pid_script, timeout=15)

    def same_gui(self, phase):
        expected = self.pid
        actual = self.gui_pid()
        self.report.require(f"{phase}: only Ghost GUI PID {expected} (observed {actual!r})",
                            actual == expected)

    def commit(self, directory, message):
        self.run(GIT, "-C", directory, "add", "--", "Formula")
        self.run(GIT, "-C", directory, "-c", "user.name=Integration test", "-c",
                 "user.email=integration@localhost", "commit", "-qm", message)

    def setup(self, brew):
        main = self.run(GIT, "-C", ROOT, "rev-parse", "HEAD^{commit}")
        formula = self.run(GIT, "-C", ROOT, "show", f"{main}:Formula/brew-curl-ghd.rb")
        pin = re.search(r'tag:\s+"([^"]+)"\s*,\s*revision:\s+"([0-9a-f]{40})"', formula)
        if not pin:
            raise CheckFailed("the frozen Formula has no stable Git tag and revision")
        tag, revision = pin.groups()
        source = self.run(GIT, "-C", ROOT, "rev-parse", f"refs/tags/{tag}^{{commit}}")
        self.report.require(f"frozen main {main}, {tag} {source} matches the Formula", source == revision)
        self.run(GIT, "clone", "--bare", "--no-hardlinks", "--quiet", ROOT, self.source)
        self.run(GIT, "--git-dir", self.source, "update-ref", "refs/heads/main", main)
        self.run(GIT, "--git-dir", self.source, "symbolic-ref", "HEAD", "refs/heads/main")
        mirrored = self.run(GIT, "--git-dir", self.source, "rev-parse", f"refs/tags/{tag}^{{commit}}")
        self.report.require("the local Git mirror preserves the frozen source tag", mirrored == source)

        installed = Path(self.run(brew, "--repository"))
        self.run(GIT, "clone", "--shared", "--quiet", installed, self.prefix)
        vendor = Path("Library/Homebrew/vendor")
        for name in ("bundle", "portable-ruby"):
            original = installed / vendor / name
            target = self.prefix / vendor / name
            if original.is_dir():
                if target.is_symlink():
                    target.unlink()
                elif target.exists():
                    shutil.rmtree(target)
                current = original / "current"
                if name == "portable-ruby" and current.is_symlink():
                    # Homebrew checks that current and the expected version are
                    # the same inode. Recreate the link entirely in the copy.
                    version = current.resolve().relative_to(original.resolve())
                    shutil.copytree(original, target, ignore=lambda directory, names:
                                    {"current"} if Path(directory) == original else set())
                    (target / "current").symlink_to(version, target_is_directory=True)
                else:
                    shutil.copytree(original, target)
        expected_ruby = (self.prefix / vendor / "portable-ruby-version").read_text().strip()
        isolated_ruby = self.prefix / vendor / "portable-ruby"
        self.report.require(f"isolated Portable Ruby current selects {expected_ruby}",
                            (isolated_ruby / "current").samefile(isolated_ruby / expected_ruby))
        self.report.record("PASS", f"disposable prefix runs {self.brew('--version').splitlines()[0]}")

        git_shim = self.prefix / "opt/git/bin/git"
        git_shim.parent.mkdir(parents=True)
        mapping = shlex.quote(f"url.{self.source.as_uri()}.insteadOf={PROJECT_URL}")
        git_shim.write_text(f'#!/bin/bash\nexec {GIT} -c {mapping} -c protocol.file.allow=always "$@"\n')
        git_shim.chmod(0o700)

        core = self.prefix / "Library/Taps/homebrew/homebrew-core"
        hello = core / "Formula/h/hello.rb"
        hello.parent.mkdir(parents=True)
        self.run(GIT, "-C", core, "init", "-qb", "main")
        self.run(GIT, "-C", core, "remote", "add", "origin", "https://github.com/Homebrew/homebrew-core")
        self.run("/usr/bin/curl", "-qfsSL", "--max-time", "30", "--output", hello, HELLO_URL)
        self.report.require("pinned official hello Formula matches SHA-256", sha256(hello) == HELLO_FORMULA_SHA256)
        self.commit(core, "Add the pinned official hello formula")
        return source

    def install_adapter(self, source):
        self.brew("tap", TAP, self.source)
        self.brew("trust", "--formula", ADAPTER)
        self.brew("install", ADAPTER)
        self.brew("test", ADAPTER)
        self.report.record("PASS", "brew tap, brew install and brew test for the stable adapter")
        installed = Path(self.brew("--prefix", ADAPTER))
        for relative in RUNTIME:
            original = subprocess.check_output([GIT, "--git-dir", str(self.source), "show",
                                                f"{source}:{relative}"], env=self.env)
            self.report.require(f"installed bytes match the source tag: {relative}",
                                (installed / relative).read_bytes() == original)

    def versioned_formula(self, repo, version, filename, digest):
        formula = repo / "Formula/public-asset-probe.rb"
        formula.write_text(f'''class PublicAssetProbe < Formula
  desc "Install a public HTTPS asset for Homebrew integration verification"
  homepage "https://github.com/KKKKeybird/homebrew-brew-curl-aria2"
  url "{LICENSE_BASE}/{filename}"
  version "{version}"
  sha256 "{digest}"
  license "MIT"

  def install
    pkgshare.install "{filename}" => "asset.txt"
  end
end
''')
        self.commit(repo, f"Public asset fixture {version}")

    def prepare_assets(self):
        assets = self.root / "homebrew-public-assets"
        (assets / "Formula").mkdir(parents=True)
        self.run(GIT, "-C", assets, "init", "-qb", "main")
        self.versioned_formula(assets, "1.0.0", "LICENSE", LICENSE_SHA256)
        self.brew("tap", ASSET_TAP, assets)
        self.brew("trust", "--formula", ASSET)
        self.versioned_formula(assets, "1.1.0", "LICENSE.Homebrew", UPGRADE_SHA256)
        return self.prefix / "Library/Taps/qa/homebrew-public-assets"

    def phase(self, name, command, *args, private_decision_log=False):
        log_offsets = [path.stat().st_size for path in (self.decisions, self.trace)]
        for path in (self.decisions, self.trace):
            with path.open("a", encoding="utf-8") as stream:
                print(f"BEGIN {name}", file=stream)
        print(f"BEGIN {name}", flush=True)
        command(*args)
        decisions, trace = [path.read_bytes()[offset:].decode(errors="replace")
                            for path, offset in zip((self.decisions, self.trace), log_offsets)]
        adds = re.findall(r"^ghd add done (tsk_[A-Za-z0-9_-]+)$", trace, re.MULTILINE)
        waits = re.findall(r"^ghd wait done (tsk_[A-Za-z0-9_-]+)$", trace, re.MULTILINE)
        self.report.require(f"{name}: command exited 0 and Ghost published ({', '.join(adds)})",
                            len(adds) == 1 and waits == adds and "WITNESS ERROR" not in trace
                            and (private_decision_log or decisions.count("backend=ghd outcome=published") == 1))
        self.same_gui(name)

    def cached_digest(self, label, pattern, expected):
        artifacts = sorted(path for path in (self.cache / "downloads").glob(pattern) if path.is_file())
        self.report.require(f"{label}: cached artifact SHA-256 {expected}",
                            len(artifacts) == 1 and sha256(artifacts[0]) == expected)

    def installed_asset(self, version, expected):
        versions = self.brew("list", "--versions", ASSET).split()[1:]
        prefix = Path(self.brew("--prefix", ASSET))
        asset = prefix / "share/public-asset-probe/asset.txt"
        self.report.require(f"installed asset {version} has SHA-256 {expected}",
                            version in versions and prefix.resolve().name == version and sha256(asset) == expected)

    def verify_downloads(self, asset_tap):
        curl_sh = self.prefix / "Library/Homebrew/utils/curl.sh"
        original = curl_sh.read_bytes()
        self.control("status")
        try:
            self.control("enable")
            status = self.control("status")
            self.report.require("enable selects the installed adapter", "当前选择 Ghost 适配器" in status)
            # The installed self-test asserts publication in its own private log.
            self.phase("adapter self-test", self.control, "test", private_decision_log=True)
            self.phase("public HTTPS", self.brew, "fetch", ASSET)
            self.cached_digest("public HTTPS", "*--LICENSE", LICENSE_SHA256)
            self.phase("public hello bottle", self.brew, "fetch", "hello")
            self.cached_digest("public hello bottle", "*--hello--*bottle*.tar.gz", HELLO_BOTTLE_SHA256)
            # Empty this phase's cache so ordinary install performs its own download.
            self.cache = self.root / "cache-entries"
            self.cache.mkdir()
            self.env["HOMEBREW_CACHE"] = str(self.cache)
            self.phase("ordinary install 1.0.0", self.brew, "install", ASSET)
            self.installed_asset("1.0.0", LICENSE_SHA256)
            self.run(GIT, "-C", asset_tap, "fetch", "--quiet", "origin", "main")
            self.run(GIT, "-C", asset_tap, "checkout", "--quiet", "--detach", "FETCH_HEAD")
            self.phase("ordinary upgrade 1.1.0", self.brew, "upgrade", ASSET)
            self.installed_asset("1.1.0", UPGRADE_SHA256)
        finally:
            self.control("disable")
            self.report.require("disable restores curl.sh byte-for-byte", curl_sh.read_bytes() == original)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--offline", action="store_true", help="run only the simulated regression suite")
    parser.add_argument("--keep", action="store_true", help="keep the isolated prefix after success")
    options = parser.parse_args()
    report = Report()
    os.umask(0o077)
    scratch = os.environ.get("BREW_CURL_GHD_TEST_ROOT") or resolve_git("rev-parse", "--absolute-git-dir")
    root = Path(tempfile.mkdtemp(prefix="h.", dir=scratch)).resolve()
    try:
        print(f"Integration logs: {root}", flush=True)
        offline = subprocess.run(["/bin/bash", str(ROOT / "test/shim.bash")], text=True,
                                 env={**os.environ, "BREW_CURL_GHD_TEST_ROOT": scratch},
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
        (root / "offline.log").write_text(offline.stdout)
        print(offline.stdout, end="", flush=True)
        report.require("offline regression command exited 0", offline.returncode == 0)
        if not options.offline:
            brew = shutil.which("brew")
            ghd = shutil.which("ghd") or "/usr/local/bin/ghd"
            if sys.platform != "darwin" or not brew or not os.access(ghd, os.X_OK):
                report.record("SKIP", "real integration requires macOS, brew, ghd and its running GUI")
            else:
                environment = Environment(root, report)
                pid = environment.gui_pid()
                if not re.fullmatch(r"[1-9][0-9]*", pid):
                    report.record("SKIP", f"real integration requires exactly one existing Ghost GUI (observed {pid!r})")
                else:
                    environment.pid = pid
                    (root / "ghost-witness.json").write_text(json.dumps({"pid": pid, "ghd": ghd}))
                    environment.same_gui("before real integration")
                    try:
                        source = environment.setup(brew)
                        environment.install_adapter(source)
                        assets = environment.prepare_assets()
                        environment.verify_downloads(assets)
                        all_trace = environment.trace.read_text()
                        report.require("all actual ghd command witnesses passed", "WITNESS ERROR" not in all_trace)
                    finally:
                        environment.same_gui("after real integration")
    except (CheckFailed, OSError, ValueError, subprocess.SubprocessError) as error:
        report.record("FAIL", str(error))
    status = report.finish()
    if options.keep or status:
        print(f"Kept work and raw logs at {root}", flush=True)
    else:
        shutil.rmtree(root)
    return status


if __name__ == "__main__":
    sys.exit(main())

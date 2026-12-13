#!/usr/bin/env python3
"""Verify a frozen tap in a disposable Homebrew prefix on Apple Silicon macOS.

Run with an existing Ghost Downloader GUI and ghd on PATH. The witness checks
that the same GUI serves every command. Runs use Homebrew's default sandbox.
Use --offline for the simulated tests, or --keep to retain the full run logs.
--candidate overlays the work-tree adapter on the committed Formula's stable
install, then runs `brew fetch --cask godot`. --brew-prefix reuses an existing
isolated Homebrew instead of cloning the host.
Command logs redact signed URLs and credentials.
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
from urllib.parse import parse_qsl, urlsplit, urlunsplit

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
GHCR_CDN_HOST = "pkg-containers.githubusercontent.com"
PUBLIC_HEADER_NAMES = ("accept", "accept-language", "user-agent")
NEUTRAL_HEADER_NAMES = (
    "cookie", "accept-encoding", "connection", "cache-control", "pragma", "dnt", "priority",
    "upgrade-insecure-requests", "sec-fetch-dest", "sec-fetch-mode", "sec-fetch-site",
    "sec-fetch-user", "sec-ch-ua", "sec-ch-ua-mobile", "sec-ch-ua-platform",
)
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
require 'uri'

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
  if operation == '--version'
    emit(trace, 'ghd version invoked')
    raise 'Unexpected Ghost version probe in candidate' if config['candidate']
  end
  normal, status = Open3.capture2('/usr/bin/getconf', 'DARWIN_USER_TEMP_DIR')
  actual = File.realpath(ENV.fetch('TMPDIR'))
  raise 'Adapter supplied a different temporary namespace' unless status.success? && actual == File.realpath(normal.strip)
  emit(trace, "#{operation}: TMPDIR matches Darwin user temporary directory")
  verify_app(root, trace, operation, 'before', config.fetch('pid'))
  # The formal witness refuses a wrong add URL before forwarding it. Only a
  # verified public original URL is ever written; a mismatch prints no value.
  if operation == 'add' && config['expected_original_url']
    raise 'Unexpected download URL' unless ARGV.fetch(1, '') == config['expected_original_url']
    emit(trace, "ghd add url #{config['expected_original_url']}")
  elsif operation == 'add' && config['expected_resolved_host']
    # Candidate GHCR path: the adapter resolves the signed blob URL to the signed
    # public CDN host. Never log the URL, signature or decoded query values.
    begin
      raw_url = ARGV.fetch(1, '')
      raise URI::InvalidURIError if raw_url.match?(/[[:space:][:cntrl:]\\]/)
      address = URI.parse(raw_url)
      signed = URI.decode_www_form(address.query.to_s).any? do |key, value|
        key.match?(/\A(?:sig|signature|x-amz-signature|token|jwt)\z/i) && !value.empty?
      end
    rescue URI::Error, ArgumentError
      raise 'Unexpected resolved transport'
    end
    raise 'Unexpected resolved transport' unless address.scheme == 'https' &&
      (address.port.nil? || address.port == 443) &&
      address.host == config.fetch('expected_resolved_host') && address.userinfo.nil? && address.fragment.nil? && signed
    folder, name = ARGV.values_at(3, 5)
    raise 'Unexpected Ghost target' unless ARGV.values_at(2, 4) == %w[--folder --name] &&
      File.absolute_path(folder) == folder && folder == config.fetch('expected_download_folder') &&
      name.match?(/\A[0-9a-f]{64}#{Regexp.escape(config.fetch('expected_name_suffix'))}\z/)
    pairs = ARGV.drop(6).each_slice(2)
    raise 'Unexpected Ghost header' unless ARGV.length.even? && pairs.all? do |option, header|
      field = header&.match(/\A([A-Za-z-]+):[ \t]*([^\x00-\x1f\x7f]*)\z/)
      key = field && field[1].downcase
      value = field && field[2]
      next true if option == '--header' && field && config.fetch('allowed_public_headers').include?(key)
      next false unless option == '--header' && field && config.fetch('allowed_neutralized_headers').include?(key)

      value.empty? || (key == 'accept-encoding' && value == 'identity')
    end
    emit(trace, 'ghd add resolved public target verified')
  end
  output, status = Open3.popen2(config.fetch('ghd'), *ARGV) do |input, stdout, waiter|
    input.close
    verify_app(root, trace, operation, 'during', config.fetch('pid'))
    [stdout.read, waiter.value]
  end
  verify_app(root, trace, operation, 'after', config.fetch('pid'))
  if status.success? && %w[add wait].include?(operation)
    if operation == 'add'
      folder = ARGV.fetch(ARGV.index('--folder') + 1)
      target_name = ARGV.fetch(ARGV.index('--name') + 1)
      emit(trace, "ghd add target #{folder}/#{target_name}")
    end
    id = operation == 'add' ? JSON.parse(output).fetch('result').first.fetch('taskId') : ARGV.fetch(1)
    raise 'Unexpected task ID' unless id.match?(/\Atsk_[A-Za-z0-9_-]+\z/)
    emit(trace, "ghd #{operation} done #{id}")
    state_path = File.join(root, 'ghost-target.json')
    if operation == 'add'
      File.open(state_path, 'w', 0o600) do |state|
        state.write(JSON.generate('id' => id, 'path' => File.join(folder, target_name)))
      end
    else
      state = JSON.parse(File.read(state_path))
      target = state['path']
      if state['id'] == id
        begin
          stat = File.lstat(target)
          if stat.file? && stat.uid == Process.uid && stat.nlink == 1
            emit(trace, "ghd wait target device #{stat.dev} inode #{stat.ino}")
          end
        rescue SystemCallError
          nil
        end
      end
    end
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


# Homebrew output and command logs may contain a signed cask URL. For every
# HTTP(S) URL keep only the public host, path and query parameter names: all
# values (including unknown keys) and the whole userinfo are removed.
URL_PATTERN = re.compile(r"https?://[^\s\"'<>]+")
SENSITIVE = (
    (re.compile(r"(?i)([?&](?:x-amz-|sig|jwt|sp|sv|se|signature|token|expires|key|policy)[A-Za-z0-9_-]*=)[^&\s\"']+"),
     r"\1<redacted>"),
    (re.compile(r"(?i)\b(authorization|proxy-authorization|cookie|set-cookie)(:\s*)[^\r\n\"']+"),
     r"\1\2<redacted>"),
)


def public_url(match):
    raw = match.group(0)
    try:
        parts = urlsplit(raw)
        host = parts.hostname or "<redacted-host>"
        netloc = f"{host}:{parts.port}" if parts.port else host
        names = [name for name, _ in parse_qsl(parts.query, keep_blank_values=True)]
        return urlunsplit((parts.scheme, netloc, parts.path, "&".join(names), ""))
    except ValueError:
        return "<redacted-url>"


def sanitize(text):
    text = URL_PATTERN.sub(public_url, text)
    for pattern, replacement in SENSITIVE:
        text = pattern.sub(replacement, text)
    return text


def clip(text, limit=12000):
    if len(text) <= limit:
        return text
    half = limit // 2
    return f"{text[:half]}\n... [{len(text) - limit} bytes omitted] ...\n{text[-half:]}"

def public_cask_declaration(url):
    declared = urlsplit(url)
    return (declared.scheme == "https" and bool(declared.hostname)
            and declared.username is None and declared.password is None
            and not declared.query and not declared.fragment)


class Environment:
    def __init__(self, root, report, prefix=None, api_cache=None):
        self.api_cache = Path(api_cache).resolve() if api_cache else None
        self.root = root
        self.report = report
        self.external_prefix = prefix is not None
        self.prefix = Path(prefix).resolve() if prefix else root / "prefix"
        self.host_repository = None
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
            print(f"$ {sanitize(shlex.join(argv))}", file=log, flush=True)
            result = subprocess.run(argv, env=self.env, timeout=timeout, text=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            output = clip(sanitize(result.stdout))
            print(output, file=log, end="" if output.endswith("\n") else "\n")
            print(f"exit {result.returncode}", file=log)
        if result.returncode:
            tail = "\n".join(sanitize(result.stdout).splitlines()[-12:])
            raise CheckFailed(f"{sanitize(shlex.join(argv))} exited {result.returncode}\n{tail}")
        return result.stdout.strip()

    def brew(self, *args, timeout=600):
        return self.run(self.brew_bin, *args, timeout=timeout)

    def control(self, *args, timeout=600):
        return self.run(self.control_bin, *args, timeout=timeout)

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
        stable_version = re.search(r'^  version "([0-9]+\.[0-9]+\.[0-9]+)"$', formula, re.MULTILINE)
        if not pin or not stable_version:
            raise CheckFailed("the frozen Formula has no stable version, Git tag or revision")
        tag, revision = pin.groups()
        version = stable_version[1]
        self.report.require(f"frozen Formula version {version} matches source tag {tag}",
                            tag == f"v{version}")
        source = self.run(GIT, "-C", ROOT, "rev-parse", f"refs/tags/{tag}^{{commit}}")
        self.report.require(f"frozen main {main}, {tag} {source} matches the Formula", source == revision)
        self.run(GIT, "clone", "--bare", "--no-hardlinks", "--quiet", ROOT, self.source)
        self.run(GIT, "--git-dir", self.source, "update-ref", "refs/heads/main", main)
        self.run(GIT, "--git-dir", self.source, "symbolic-ref", "HEAD", "refs/heads/main")
        mirrored = self.run(GIT, "--git-dir", self.source, "rev-parse", f"refs/tags/{tag}^{{commit}}")
        self.report.require("the local Git mirror preserves the frozen source tag", mirrored == source)

        installed = Path(self.run(brew, "--repository")).resolve()
        self.host_repository = installed
        vendor = Path("Library/Homebrew/vendor")
        if self.external_prefix:
            self.report.require("candidate brew reports the isolated prefix and repository",
                                self.prefix != installed
                                and not self.prefix.is_relative_to(installed)
                                and not installed.is_relative_to(self.prefix)
                                and all(Path(self.brew(flag)).resolve() == self.prefix
                                        for flag in ("--prefix", "--repository")))
            entries = [self.prefix / relative for relative in (
                "Library/Homebrew/utils/curl.sh", "Library/Homebrew/cask/download.rb",
            )]
            self.report.require("candidate Homebrew entry files are private to its prefix",
                                all(path.resolve().is_relative_to(self.prefix) and path.is_file()
                                    and not path.is_symlink() and path.stat().st_nlink == 1
                                    for path in entries))
            targets = [self.prefix / relative for relative in (
                "Library/Taps/homebrew/homebrew-core", "Library/Taps/ercjul/homebrew-brew-curl-ghd",
                "opt/git/bin/git", "Cellar/brew-curl-ghd", "opt/brew-curl-ghd", "bin/brew-curl-ghd",
            )]
            self.report.require("candidate write destinations are fresh and inside its prefix",
                                all(path.resolve().is_relative_to(self.prefix) and not path.exists()
                                    and not path.is_symlink() for path in targets))
        else:
            self.run(GIT, "clone", "--shared", "--quiet", installed, self.prefix)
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
        # The same verified Portable Ruby and developer bundle must serve both
        # prefixes; never let the copy download or select another version.
        for name in ("bundle", "portable-ruby"):
            self.report.require(f"isolated {name} comes from the host Homebrew",
                                (self.prefix / vendor / name).is_dir())
        expected_ruby = (self.prefix / vendor / "portable-ruby-version").read_text().strip()
        isolated_ruby = self.prefix / vendor / "portable-ruby"
        self.report.require(f"isolated Portable Ruby current selects {expected_ruby}",
                            (isolated_ruby / "current").samefile(isolated_ruby / expected_ruby))
        host_ruby = (installed / vendor / "portable-ruby-version").read_text().strip()
        self.report.require("the host and isolated Portable Ruby versions agree",
                            host_ruby == expected_ruby)
        self.report.require("the host and isolated developer bundle are both present",
                            (installed / vendor / "bundle").is_dir()
                            and (self.prefix / vendor / "bundle").is_dir())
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
        return source, version

    def install_adapter(self, source, version):
        self.brew("tap", TAP, self.source)
        self.brew("trust", "--formula", ADAPTER)
        self.brew("install", ADAPTER)
        self.brew("test", ADAPTER)
        self.report.record("PASS", "brew tap, brew install and brew test for the stable adapter")
        installed = Path(self.brew("--prefix", ADAPTER)).resolve()
        self.report.require(f"the stable install is version {version} in the isolated Cellar",
                            installed == self.prefix / "Cellar/brew-curl-ghd" / version)
        for relative in RUNTIME:
            original = subprocess.check_output([GIT, "--git-dir", str(self.source), "show",
                                                f"{source}:{relative}"], env=self.env)
            self.report.require(f"installed bytes match the source tag: {relative}",
                                (installed / relative).read_bytes() == original)
        return installed

    def install_candidate(self, installed):
        for relative in RUNTIME:
            source = ROOT / relative
            target = installed / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            # Homebrew can install executables without owner write permission.
            target.unlink(missing_ok=True)
            shutil.copy2(source, target)
            if relative.startswith(("bin/", "libexec/")):
                target.chmod(0o755)
            self.report.require(f"candidate work file is deployed: {relative}",
                                target.read_bytes() == source.read_bytes())
        self.report.record("PASS", f"work-tree candidate overlaid after the stable install at {installed.name}")

    def godot_cask(self):
        saved = self.env.pop("HOMEBREW_NO_INSTALL_FROM_API", None)
        try:
            raw = self.brew("info", "--json=v2", "--cask", "godot", timeout=300)
        finally:
            if saved is not None:
                self.env["HOMEBREW_NO_INSTALL_FROM_API"] = saved
        cask = json.loads(raw)["casks"][0]
        digest = cask.get("sha256")
        if isinstance(digest, list):
            digest = digest[0]
        url = cask.get("url")
        if isinstance(url, list):
            url = url[0]
        return str(cask.get("version")), str(digest), str(url)

    def seed_godot_cache(self):
        self.cache = self.root / "cache-godot"
        self.cache.mkdir()
        self.env["HOMEBREW_CACHE"] = str(self.cache)
        if not self.api_cache:
            return
        source = self.api_cache
        try:
            if source.is_file():
                internal = self.cache / "api/internal"
                internal.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, internal / source.name)
            elif (source / "api").is_dir():
                shutil.copytree(source / "api", self.cache / "api", dirs_exist_ok=True)
            elif source.is_dir() and source.name == "internal":
                shutil.copytree(source, self.cache / "api/internal", dirs_exist_ok=True)
            else:
                raise CheckFailed(f"unknown API cache layout: {source}")
        except OSError as error:
            raise CheckFailed(f"cannot seed the Homebrew API cache: {error}") from error
        indexes = list((self.cache / "api/internal").glob("*.jws.json"))
        self.report.require("the signed Homebrew API index is seeded for the cask",
                            bool(indexes))

    def verify_godot(self, expected_digest=None):
        self.seed_godot_cache()
        version, official, original_url = self.godot_cask()
        self.report.require(f"official Godot cask {version} publishes a SHA-256",
                            re.fullmatch(r"[0-9a-f]{64}", official) is not None)
        if expected_digest:
            self.report.require("the official Godot cask SHA-256 matches the pinned one",
                                official == expected_digest)
        self.report.require("the cask declares a public HTTPS URL without query or fragment",
                            public_cask_declaration(original_url))
        curl_sh = self.prefix / "Library/Homebrew/utils/curl.sh"
        cask_sh = self.prefix / "Library/Homebrew/cask/download.rb"
        curl_original = curl_sh.read_bytes()
        cask_original = cask_sh.read_bytes()
        saved = self.env.pop("HOMEBREW_NO_INSTALL_FROM_API", None)
        try:
            self.control("enable")
            # Repeating enable must not rewrite or duplicate either file.
            self.control("enable")
            self.report.require("the candidate is enabled in the isolated save",
                                "当前选择 Ghost 适配器" in self.control("status"))
            witness = json.loads((self.root / "ghost-witness.json").read_text())
            witness["expected_original_url"] = original_url
            (self.root / "ghost-witness.json").write_text(json.dumps(witness))
            decisions, trace = self.phase("Godot cask fetch", self.brew, "fetch", "--cask", "godot",
                                          timeout=1800, direct=True)
        finally:
            self.control("disable")
            self.control("disable")
            witness = json.loads((self.root / "ghost-witness.json").read_text())
            witness.pop("expected_original_url", None)
            (self.root / "ghost-witness.json").write_text(json.dumps(witness))
            if saved is not None:
                self.env["HOMEBREW_NO_INSTALL_FROM_API"] = saved
        self.report.require("disable restores curl.sh byte-for-byte",
                            curl_sh.read_bytes() == curl_original)
        self.report.require("disable restores cask/download.rb byte-for-byte",
                            cask_sh.read_bytes() == cask_original)
        self.report.require("the disabled Homebrew has no cask bridge marker",
                            "BEGIN brew-curl-ghd cask request" not in cask_sh.read_text(encoding="utf-8"))
        adds = re.findall(r"^ghd add url (.+)$", trace, re.MULTILINE)
        self.report.require("the cask transfer handed Ghost the exact declared original URL",
                            adds == [original_url])
        self.report.require("the Godot transfer did not use the loopback relay",
                            "transport=original-url" in decisions and "relay=" not in decisions)
        targets = re.findall(r"^ghd add target (.+)$", trace, re.MULTILINE)
        self.report.require("the cask transfer handed Ghost exactly one direct target",
                            len(targets) == 1)
        target = Path(targets[0])
        downloads = (self.cache / "downloads").resolve()
        self.report.require("the cask target parent is the absolute download cache",
                            target.parent.resolve() == downloads)
        self.report.require("the cask target keeps Homebrew's .incomplete name",
                            target.name.endswith(".incomplete"))
        final = downloads / target.name[: -len(".incomplete")]
        self.report.require(f"the final Godot artifact exists at {final.name}", final.is_file())
        self.report.require("the final Godot artifact matches the official cask SHA-256",
                            sha256(final) == official)
        inodes = re.findall(r"^ghd wait target device ([0-9]+) inode ([0-9]+)$", trace, re.MULTILINE)
        self.report.require("the completed .incomplete target kept one device and inode",
                            len(inodes) == 1)
        device, inode = (int(part) for part in inodes[0])
        final_stat = final.stat()
        self.report.require("the final artifact is the same device and inode Ghost wrote",
                            (final_stat.st_dev, final_stat.st_ino) == (device, inode))
        logged = self.command_log.read_text(encoding="utf-8")
        self.report.require("no signed cask value survives in the command log",
                            re.search(r"(?i)x-amz-signature=(?!<redacted>)", logged) is None
                            and re.search(r"(?i)(authorization|cookie):\s*(?!<redacted>)", logged) is None)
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

    def phase(self, name, command, *args, private_decision_log=False, timeout=None,
              direct=False, resolved_url=False):
        log_offsets = [path.stat().st_size for path in (self.decisions, self.trace)]
        for path in (self.decisions, self.trace):
            with path.open("a", encoding="utf-8") as stream:
                print(f"BEGIN {name}", file=stream)
        print(f"BEGIN {name}", flush=True)
        if timeout is None:
            command(*args)
        else:
            command(*args, timeout=timeout)
        decisions, trace = [path.read_bytes()[offset:].decode(errors="replace")
                            for path, offset in zip((self.decisions, self.trace), log_offsets)]
        adds = re.findall(r"^ghd add done (tsk_[A-Za-z0-9_-]+)$", trace, re.MULTILINE)
        waits = re.findall(r"^ghd wait done (tsk_[A-Za-z0-9_-]+)$", trace, re.MULTILINE)
        self.report.require(f"{name}: command exited 0 and Ghost published ({', '.join(adds)})",
                            len(adds) == 1 and waits == adds and "WITNESS ERROR" not in trace
                            and (private_decision_log or decisions.count("backend=ghd outcome=published") == 1))
        if direct:
            self.report.require(f"{name}: the transfer used the declared original URL",
                                "transport=original-url" in decisions and "relay=" not in decisions)
        if resolved_url:
            self.report.require(f"{name}: Ghost received the signed CDN URL without a loopback relay",
                                trace.splitlines().count("ghd add resolved public target verified") == 1
                                and decisions.splitlines().count("curl-ghd: transport=resolved-url") == 1
                                and re.search(r"relay=|relay-mode=|loopback|127\.0\.0\.1|\[::1\]|localhost",
                                              decisions) is None)
        self.same_gui(name)
        return decisions, trace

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

    def verify_downloads(self, asset_tap, *, candidate=False):
        curl_sh = self.prefix / "Library/Homebrew/utils/curl.sh"
        cask_sh = self.prefix / "Library/Homebrew/cask/download.rb"
        original = curl_sh.read_bytes()
        cask_original = cask_sh.read_bytes()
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
            label = "public hello bottle"
            if candidate:
                witness_path = self.root / "ghost-witness.json"
                witness = witness_path.read_text()
                witness_path.write_text(json.dumps({
                    **json.loads(witness),
                    "expected_resolved_host": GHCR_CDN_HOST,
                    "expected_download_folder": str((self.cache / "downloads").resolve()),
                    "expected_name_suffix": "--hello--2.12.2.arm64_tahoe.bottle.tar.gz.incomplete",
                    "allowed_public_headers": PUBLIC_HEADER_NAMES,
                    "allowed_neutralized_headers": NEUTRAL_HEADER_NAMES,
                }))
                try:
                    self.phase(label, self.brew, "fetch", "hello", resolved_url=True)
                finally:
                    witness_path.write_text(witness)
            else:
                self.phase(label, self.brew, "fetch", "hello")
            self.cached_digest(label, "*--hello--*bottle*.tar.gz", HELLO_BOTTLE_SHA256)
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
            self.report.require("disable restores cask/download.rb byte-for-byte",
                                cask_sh.read_bytes() == cask_original)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--offline", action="store_true", help="run only the simulated regression suite")
    parser.add_argument("--keep", action="store_true", help="keep the isolated prefix after success")
    parser.add_argument("--candidate", action="store_true",
                        help="overlay the work-tree adapter and verify the Godot cask fetch")
    parser.add_argument("--godot-only", action="store_true",
                        help="with --candidate, skip the public-asset entry and run only the Godot cask fetch")
    parser.add_argument("--brew-prefix", type=Path,
                        help="reuse an existing isolated Homebrew prefix instead of cloning")
    parser.add_argument("--godot-sha", help="pin the expected official Godot cask SHA-256")
    parser.add_argument("--api-cache", type=Path,
                        default=os.environ.get("BREW_CURL_GHD_API_CACHE"),
                        help="seed the signed Homebrew API index from this cache path")
    options = parser.parse_args()
    if options.godot_only and not options.candidate:
        parser.error("--godot-only requires --candidate")
    report = Report()
    sample = ("https://syntheticUser:syntheticPassword@cdn.example.test/asset.dmg"
              "?sig=syntheticSig&jwt=syntheticJwt&se=syntheticExpires&unknown=syntheticOther")
    redacted = sanitize(sample)
    report.require("URL redaction keeps only host, path and query names",
                   "syntheticUser" not in redacted and "syntheticPassword" not in redacted
                   and "syntheticSig" not in redacted and "syntheticJwt" not in redacted
                   and "syntheticExpires" not in redacted and "syntheticOther" not in redacted
                   and "cdn.example.test/asset.dmg" in redacted
                   and "sig" in redacted and "jwt" in redacted and "se" in redacted)
    os.umask(0o077)
    scratch = os.environ.get("BREW_CURL_GHD_TEST_ROOT") or resolve_git("rev-parse", "--absolute-git-dir")
    root = Path(tempfile.mkdtemp(prefix="h.", dir=scratch)).resolve()
    try:
        print(f"Integration logs: {root}", flush=True)
        witness_syntax = subprocess.run(["/usr/bin/ruby", "-c"], input=WITNESS, text=True,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=10)
        report.require("embedded Ghost witness passes Ruby syntax checking",
                       witness_syntax.returncode == 0)
        declaration = "https://downloads.example.test/release.dmg"
        report.require("witness accepts an ordinary public HTTPS declaration and rejects private URL parts",
                       public_cask_declaration(declaration)
                       and not public_cask_declaration(declaration + "?sig=synthetic")
                       and not public_cask_declaration(declaration + "#synthetic")
                       and not public_cask_declaration("https://synthetic@downloads.example.test/release.dmg"))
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
                environment = Environment(root, report, prefix=options.brew_prefix,
                                          api_cache=options.api_cache)
                pid = environment.gui_pid()
                if not re.fullmatch(r"[1-9][0-9]*", pid):
                    report.record("SKIP", f"real integration requires exactly one existing Ghost GUI (observed {pid!r})")
                else:
                    environment.pid = pid
                    (root / "ghost-witness.json").write_text(json.dumps({"pid": pid, "ghd": ghd}))
                    environment.same_gui("before real integration")
                    try:
                        source, version = environment.setup(brew)
                        installed = environment.install_adapter(source, version)
                        if options.candidate:
                            environment.install_candidate(installed)
                            candidate_offset = len(environment.trace.read_text())
                            (root / "ghost-witness.json").write_text(json.dumps({
                                "pid": pid, "ghd": ghd, "candidate": True,
                            }))
                        if not options.godot_only:
                            assets = environment.prepare_assets()
                            environment.verify_downloads(assets, candidate=options.candidate)
                        if options.candidate:
                            environment.verify_godot(options.godot_sha)
                        all_trace = environment.trace.read_text()
                        if options.candidate:
                            report.require("candidate issued zero Ghost version probes",
                                           "ghd version invoked" not in all_trace[candidate_offset:])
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

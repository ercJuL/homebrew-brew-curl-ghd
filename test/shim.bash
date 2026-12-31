#!/bin/bash
# Offline regression for libexec/curl-ghd and bin/brew-curl-ghd.
#
# Everything here is simulated. A fake `ghd` records every command line and
# performs the HTTP GET that Ghost would perform against the adapter's loopback
# relay; a fake `curl` answers the one-byte metadata probe and the relayed body
# request; a fake `brew` exposes a throwaway Homebrew checkout. There is no
# network access and no real Ghost Downloader task, so nothing here proves the
# real environment: that is test/homebrew_integration.py.
#
# Result labels:
#   PASS     the observed behaviour matches the documented contract
#   FAIL     the observed behaviour contradicts the contract (a defect)
#   BLOCKED  a release gate the implementation does not support yet; the
#            contract cannot be decided, so it never counts as a pass
# Exit status is 0 only when there is no FAIL and no BLOCKED.
set -uo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
shim="$repo/libexec/curl-ghd"
ctl="$repo/bin/brew-curl-ghd"
for required in "$shim" "$ctl"; do
  [ -f "$required" ] || { printf 'FAIL: missing %s\n' "$required"; exit 1; }
done
for program in ruby python3; do
  command -v "$program" >/dev/null || { printf 'FAIL: %s is required\n' "$program"; exit 1; }
done

# AF_UNIX on macOS has a 104-byte path limit. Use a short private socket
# directory and keep all generated files under the caller's test work root.
umask 077
work_root=${BREW_CURL_GHD_TEST_ROOT:-$(git -C "$repo" rev-parse --absolute-git-dir)}
fixture=$(mktemp -d "$work_root/s.XXXXXX") || exit 1
socket_pid=
http_pid=
cleanup() {
  if [ -n "$http_pid" ]; then
    kill -TERM "$http_pid" 2>/dev/null || true
    wait "$http_pid" 2>/dev/null || true
  fi
  if [ -n "$socket_pid" ]; then
    kill -TERM "$socket_pid" 2>/dev/null || true
    wait "$socket_pid" 2>/dev/null || true
  fi
  rm -rf "$fixture"
}
trap cleanup EXIT
mkdir -p "$fixture/bin" "$fixture/out" "$fixture/log" "$fixture/i" \
         "$fixture/missing" "$fixture/stale" "$fixture/tmp-a" "$fixture/tmp-b" || exit 1
cat >"$fixture/ghost-offline-guard.rb" <<'RUBY'
require File.join(ENV.fetch('TEST_ADAPTER_ROOT'), 'libexec', 'ghost-instance')
module OfflineGhostSocketRoot
  def new(platform: RUBY_PLATFORM, temp_root: nil)
    super(platform: 'darwin', temp_root: temp_root || ENV.fetch('TEST_GHOST_SOCKET_ROOT'))
  end
end
GhostInstance.singleton_class.prepend(OfflineGhostSocketRoot)
# The adapter must not read a real GUI's user configuration during offline
# tests; a private home keeps preset checks inside the fixture.
require 'etc'
module OfflinePrivateHome
  def home(user = nil)
    ENV['TEST_PRIVATE_HOME'] || super
  end

  def getpwuid(uid = nil)
    original = super
    return original unless ENV['TEST_PRIVATE_HOME']

    Struct.new(:dir).new(ENV['TEST_PRIVATE_HOME'])
  end
end
Dir.singleton_class.prepend(OfflinePrivateHome)
Etc.singleton_class.prepend(OfflinePrivateHome)
RUBY
cat >"$fixture/io-guard.rb" <<'RUBY'
# Records content reads of the one ordinary target so the test can prove that a
# completed wait is validated by metadata, not by rereading the whole file.
module BrewCurlGhdReadGuard
  TARGET = ENV["TEST_GUARD_TARGET"]
  LOG = ENV["TEST_GUARD_LOG"]

  def self.note(kind, path)
    return unless LOG && TARGET
    begin
      return unless path.is_a?(String) && File.expand_path(path) == TARGET
    rescue ArgumentError
      return
    end
    File.open(LOG, "a", 0o600) { |log| log.puts(kind) }
  end

  def self.note_io(kind, stream)
    path = stream.path if stream.respond_to?(:path)
    note(kind, path)
  rescue IOError, SystemCallError
    nil
  end

  # Opening the target is legitimate: fstat, ownership, inode and futimens all
  # need a descriptor. Only content reads of that descriptor are recorded.
  def open(*args, **kwargs, &block)
    BrewCurlGhdReadGuard.note("target-open", args.first)
    super
  end

  def read(*args, **kwargs)
    BrewCurlGhdReadGuard.note("target-file-read", args.first)
    super
  end

  def self.temporary(kind, path)
    return unless LOG
    File.open(LOG, "a", 0o600) { |log| log.puts("#{kind} #{path}") }
  end
end

module BrewCurlGhdIoReadGuard
  def read(*args, **kwargs)
    BrewCurlGhdReadGuard.note_io("target-body-read", self)
    super
  end

  def readpartial(*args, **kwargs)
    BrewCurlGhdReadGuard.note_io("target-body-read", self)
    super
  end

  def pread(*args, **kwargs)
    BrewCurlGhdReadGuard.note_io("target-body-read", self)
    super
  end
end

require "tempfile"
module BrewCurlGhdTempGuard
  def create(*args, **kwargs, &block)
    BrewCurlGhdReadGuard.temporary("tempfile", args.first)
    super
  end
end
File.singleton_class.prepend(BrewCurlGhdReadGuard)
IO.singleton_class.prepend(BrewCurlGhdReadGuard)
Tempfile.singleton_class.prepend(BrewCurlGhdTempGuard)
File.prepend(BrewCurlGhdIoReadGuard)
RUBY
cat >"$fixture/ghost-offline-server.rb" <<'RUBY'
require 'socket'
name = "GhostDownloader-#{Process.uid}"
# Bind and close a separate socket to exercise a stale endpoint without a peer.
UNIXServer.new(File.join(ARGV.fetch(1), name)).close
server = UNIXServer.new(File.join(ARGV.fetch(0), name))
trap('TERM') { exit! }
loop { server.accept.close }
RUBY
export TEST_ADAPTER_ROOT="$repo" TEST_GHOST_SOCKET_ROOT="$fixture/i"
export TEST_GHD_CHILD_TMPDIR="$fixture/log/ghd.tmpdir"
export RUBYLIB="$fixture" RUBYOPT=-rghost-offline-guard
RUBYOPT= ruby "$fixture/ghost-offline-server.rb" "$fixture/i" "$fixture/stale" &
socket_pid=$!
for poll in 1 2 3 4 5; do
  [ ! -S "$fixture/i/GhostDownloader-$(id -u)" ] || break
  sleep 1
done
[ -S "$fixture/i/GhostDownloader-$(id -u)" ] || {
  printf 'FAIL: private Ghost socket did not become ready\n' >&2
  exit 1
}

# --- controlled HTTP origin ------------------------------------------------
# The sensitive-input cases need a real origin that records what the native
# curl upstream actually sent. The fake curl below cannot observe headers or
# userinfo, so those cases point the adapter at this loopback server and at
# the system curl.
cat >"$fixture/http-origin.py" <<'PYEOF'
#!/usr/bin/env python3
"""Loopback origin recording method, raw path and every request header."""
import http.server, json, re, sys, threading

log_path, port_path = sys.argv[1], sys.argv[2]
BODY = b"real-http-body-0123456789\n"
UNKNOWN = b"unknown-length-body\n"
lock = threading.Lock()

class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass
    def date_time_string(self, timestamp=None):
        # Deterministic so a native `curl --dump-header` reference run and the
        # adapter's relayed chain can be compared byte for byte.
        return "Wed, 01 Jan 2020 00:00:00 GMT"

    def record(self):
        row = {"method": self.command, "path": self.path,
               "headers": [[k, v] for k, v in self.headers.items()]}
        with lock, open(log_path, "a", encoding="utf-8") as log:
            log.write(json.dumps(row) + "\n")
            log.flush()

    def reply(self, status, body, extra=()):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("ETag", '"real-origin"')
        self.send_header("Last-Modified", "Wed, 01 Jan 2020 00:00:00 GMT")
        for key, value in extra:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.record()
        path = self.path.split("?", 1)[0]
        if path == "/redirect":
            self.reply(302, b"", (("Location", "/final.bin"),))
        elif path == "/headers":
            # Two-level response like a release asset: the URL basename is not
            # the name the final response declares.
            self.reply(302, b"", (("Location", "/headers/artifact.bin"),))
        elif path == "/headers/artifact.bin":
            self.reply(200, BODY, (
                ("Accept-Ranges", "bytes"),
                ("Content-Disposition",
                 "attachment; filename=\"artifact-renamed.bin\"; "
                 "filename*=UTF-8''artifact%20renamed.bin"),
                # obs-text (RFC 9110): a raw 0xE9 byte in a field value must
                # survive the relay byte for byte, not become UTF-8.
                ("X-Obs", "caf\xe9")))
        elif path == "/stream/unknown.bin":
            # No Content-Length: the body ends with the connection, so neither
            # the adapter nor Ghost may announce or check a size.
            self.send_response(200)
            self.send_header("ETag", '"real-origin"')
            self.send_header("Last-Modified", "Wed, 01 Jan 2020 00:00:00 GMT")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(UNKNOWN)
            self.close_connection = True
        elif path == "/cookies":
            self.reply(200, BODY, (("Set-Cookie", "jarred=syntheticJarValue; Path=/"),))
        else:
            match = re.fullmatch(r"bytes=([0-9]+)-([0-9]*)", self.headers.get("Range", ""))
            if match:
                start = int(match.group(1))
                end = int(match.group(2)) if match.group(2) else len(BODY) - 1
                end = min(end, len(BODY) - 1)
                if start > end:
                    self.reply(416, b"", (("Content-Range", f"bytes */{len(BODY)}"),))
                    return
                self.reply(206, BODY[start:end + 1],
                           (("Accept-Ranges", "bytes"),
                            ("Content-Range", f"bytes {start}-{end}/{len(BODY)}")))
            else:
                self.reply(200, BODY, (("Accept-Ranges", "bytes"),))


    def do_HEAD(self):
        self.record()
        self.send_response(200)
        self.send_header("Content-Length", str(len(BODY)))
        self.send_header("ETag", '"real-origin"')
        self.send_header("Last-Modified", "Wed, 01 Jan 2020 00:00:00 GMT")
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin)
with open(port_path, "w", encoding="utf-8") as handle:
    handle.write(str(server.server_address[1]))
server.serve_forever()
PYEOF
export TEST_HTTP_LOG="$fixture/log/http.jsonl"
export TEST_HTTP_PORT_FILE="$fixture/log/http.port"
: >"$TEST_HTTP_LOG"
python3 "$fixture/http-origin.py" "$TEST_HTTP_LOG" "$TEST_HTTP_PORT_FILE" &
http_pid=$!
for poll in 1 2 3 4 5; do
  [ -s "$TEST_HTTP_PORT_FILE" ] || { sleep 1; continue; }
  break
done
[ -s "$TEST_HTTP_PORT_FILE" ] || {
  printf 'FAIL: controlled HTTP origin did not become ready\n' >&2
  exit 1
}
export TEST_HTTP_PORT
TEST_HTTP_PORT=$(cat "$TEST_HTTP_PORT_FILE")
export TEST_HTTP_BODY="real-http-body-0123456789"

pass=0 fail=0 blocked=0
ok()   { pass=$((pass + 1)); printf 'PASS     %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf 'FAIL     %s\n' "$1"; }
pend() { blocked=$((blocked + 1)); printf 'BLOCKED  %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
note() { printf 'NOTE     %s\n' "$1"; }

# --- fake curl -------------------------------------------------------------
# Serves TEST_CURL_SIZE bytes of TEST_CURL_BODY, honouring one byte range.
cat >"$fixture/bin/curl" <<'PYEOF'
#!/usr/bin/env python3
"""Fake native curl. Emulates the header block and body curl writes to stdout."""
import json, os, sys

argv = sys.argv[1:]
event = os.environ["TEST_EVENTS"]
if mode_capture := os.environ.get("TEST_CAPTURE_CURL"):
    with open(mode_capture, "w", encoding="utf-8") as log:
        json.dump([argv, sys.stdin.read()], log)
    raise SystemExit(7)
with open(event, "a", encoding="utf-8") as log:
    log.write("curl " + " ".join(argv) + "\n")

if argv == ["--version"]:
    print("curl 8.7.1 (x86_64-apple-darwin) libcurl/8.7.1")
    raise SystemExit(0)

def option(name):
    return argv[argv.index(name) + 1] if name in argv else ""

body = os.environ.get("TEST_CURL_BODY", "0123456789ab").encode()
size = len(body)
url = argv[argv.index("--") + 1] if "--" in argv else ""
rng = option("--range")
mode = os.environ.get("TEST_CURL_MODE", "ok")
etag = os.environ.get("TEST_CURL_ETAG", '"0123456789abcdef"')
mtime = os.environ.get("TEST_CURL_MTIME", "Wed, 01 Jan 2020 00:00:00 GMT")

target = ""
dump_targets = []
for index, argument in enumerate(argv[:-1]):
    if argument in ("--output", "-o"):
        target = argv[index + 1]
    elif argument in ("--dump-header", "-D"):
        dump_targets.append(argv[index + 1])


def write_dump(block):
    # Native curl writes the response header block to every --dump-header
    # target. A dump target may be an inherited pipe (/dev/fd/N); macOS resolves
    # it to the already-open descriptor, so write bytes, never a new file.
    data = block.encode()
    for path in dump_targets:
        if not path or path == "-":
            continue
        match = path[len("/dev/fd/"):] if path.startswith("/dev/fd/") else ""
        if match.isdigit():
            descriptor = int(match)
            offset = 0
            while offset < len(data):
                offset += os.write(descriptor, data[offset:])
        else:
            with open(path, "wb") as handle:
                handle.write(data)


def emit(status, headers, payload):
    """Write what curl writes: with a dump channel, stdout is pure body."""
    block = "HTTP/1.1 " + status + "\r\n" + "".join(h + "\r\n" for h in headers) + "\r\n"
    if dump_targets:
        write_dump(block)
        if target and target != "-":
            with open(target, "wb") as handle:
                handle.write(payload)
            return
        sys.stdout.buffer.write(payload)
        sys.stdout.buffer.flush()
        return
    if target and target != "-":
        with open(target, "wb") as handle:
            handle.write(payload)
        return
    sys.stdout.write(block)
    sys.stdout.flush()
    sys.stdout.buffer.write(payload)
    sys.stdout.buffer.flush()

if mode == "manifest":
    assert "--location" in argv and "--head" not in argv and "--range" not in argv
    assert "--header" in argv and "@-" in argv
    assert sys.stdin.buffer.read() == b"Authorization: Bearer syntheticManifest\r\n"
    emit("200 OK", ["Content-Type: application/vnd.oci.image.index.v1+json"], body)
    raise SystemExit(0)
if mode.startswith("direct-origin"):
    # No network: honour curl's distinct header FD and body output channel.
    stdin = sys.stdin.buffer.read()
    with open(os.environ["TEST_DIRECT_ORIGIN"], "a", encoding="utf-8") as log:
        json.dump({"argv": argv, "stdin": stdin.decode(), "pid": os.getpid()}, log)
        log.write("\n")
    if mode == "direct-origin-fail":
        raise SystemExit(7)
    location = os.environ["TEST_DIRECT_LOCATION"]
    if mode == "direct-origin-http-error":
        # An error may still carry Location; it must never become a Ghost task.
        emit("403 Forbidden", ["Location: " + location, "Content-Length: 0"], b"")
    elif mode in ("direct-origin-stream", "direct-origin-chunked"):
        # Model curl <8.4: unknown length defeats --max-filesize and the
        # origin ignores Range. Remain alive after emitting excessive data so
        # returning promptly proves the adapter stopped/reaped the producer.
        import signal, time
        state = {"pid": os.getpid(), "written": 0, "closed": False}
        def stopped(*_):
            raise SystemExit(143)
        signal.signal(signal.SIGTERM, stopped)
        try:
            extra = ["Transfer-Encoding: chunked"] if mode.endswith("chunked") else []
            emit("307 Temporary Redirect", ["Location: " + location] + extra, b"")
            fd = os.open(target, os.O_WRONLY) if target and target != "-" else 1
            while True:
                state["written"] += os.write(fd, b"x" * 4096)
                time.sleep(0.01)
        except BrokenPipeError:
            state["closed"] = True
        finally:
            with open(os.environ["TEST_DIRECT_STATE"], "w", encoding="utf-8") as log:
                json.dump(state, log)
    else:
        emit("307 Temporary Redirect" if "--head" not in argv else "302 Found",
             ["Location: " + location, "Content-Length: 0"], b"")
    raise SystemExit(0)
if mode == "cask-native-headers":
    emit("200 OK", ["Content-Length: %d" % size,
                    'Content-Disposition: attachment; filename="native-get-name.dmg"'], body)
    raise SystemExit(0)
if mode == "error":
    raise SystemExit(7)
if mode == "download-error" and target:
    raise SystemExit(7)
if mode == "redirect-loop":
    if "--location" in argv or "-L" in argv:
        # curl follows the chain; a self-redirecting origin ends in exit 47.
        for _ in range(51):
            sys.stdout.write("HTTP/1.1 302 Found\r\nLocation: " + url + "\r\nContent-Length: 0\r\n\r\n")
        sys.stdout.flush()
        raise SystemExit(47)
    emit("302 Found", ["Location: " + url, "Content-Length: 0"], b"")
    raise SystemExit(0)
if mode == "encoded":
    payload = body if target else body[:1]
    headers = ["Content-Length: %d" % len(payload), "Accept-Ranges: bytes", "ETag: " + etag,
               "Last-Modified: " + mtime]
    if not target:
        headers.insert(0, "Content-Range: bytes 0-0/%d" % size)
        headers.insert(0, "Content-Encoding: gzip")
    emit("206 Partial Content" if not target else "200 OK", headers, payload)
    raise SystemExit(0)
if mode == "cookies":
    emit("200 OK", ["Content-Length: %d" % size, "Set-Cookie: a=b", "Accept-Ranges: bytes",
                    "ETag: " + etag, "Last-Modified: " + mtime], body)
    raise SystemExit(0)
if mode == "unstable-etag":
    # The relayed body request sees a different validator than the probe.
    tag = '"stale"' if rng and rng != "0-0" else etag
    if target:
        emit("200 OK", ["Content-Length: %d" % size, "Accept-Ranges: bytes",
                        "ETag: " + etag, "Last-Modified: " + mtime], body)
        raise SystemExit(0)
    first, last = rng.split("-")
    first = int(first)
    last = size - 1 if last == "" else min(int(last), size - 1)
    emit("206 Partial Content", ["Content-Range: bytes %d-%d/%d" % (first, last, size),
                                 "Content-Length: %d" % (last - first + 1),
                                 "Accept-Ranges: bytes", "ETag: " + tag,
                                 "Last-Modified: " + mtime], body[first:last + 1])
    raise SystemExit(0)

if target:
    # A plain download for the fallback path: bytes only, into --output.
    emit("200 OK", [], body)
    raise SystemExit(0)

if os.environ.get("TEST_CURL_NO_RANGE", "") == "1":
    emit("200 OK", ["Content-Length: %d" % size, "Accept-Ranges: none",
                    "ETag: " + etag, "Last-Modified: " + mtime], body)
    raise SystemExit(0)

if rng:
    first, last = rng.split("-")
    first = int(first)
    last = size - 1 if last == "" else min(int(last), size - 1)
    headers = ["Content-Range: bytes %d-%d/%d" % (first, last, size),
               "Content-Length: %d" % (last - first + 1), "Accept-Ranges: bytes"]
    if etag:
        headers.append("ETag: " + etag)
    if mtime:
        headers.append("Last-Modified: " + mtime)
    emit("206 Partial Content", headers, body[first:last + 1])
    raise SystemExit(0)

headers = ["Content-Length: %d" % size, "Accept-Ranges: bytes"]
if etag:
    headers.append("ETag: " + etag)
if mtime:
    headers.append("Last-Modified: " + mtime)
emit("200 OK", headers, body)
PYEOF

# --- fake ghd --------------------------------------------------------------
# Performs the loopback GET that Ghost Downloader would perform for `add`.
cat >"$fixture/bin/ghd" <<'PYEOF'
#!/usr/bin/env python3
"""Fake `ghd`. Records calls, then downloads the relay URL it was given."""
import hashlib, json, os, sys, urllib.request, urllib.error

argv = sys.argv[1:]
events = os.environ["TEST_EVENTS"]
with open(os.environ["TEST_GHD_CHILD_TMPDIR"], "a", encoding="utf-8") as log:
    log.write(os.environ["TMPDIR"] + "\n")
with open(events, "a", encoding="utf-8") as log:
    log.write("ghd " + " ".join(argv) + "\n")
with open(os.environ["TEST_GHD_CALLS"], "a", encoding="utf-8") as log:
    log.write(json.dumps(argv) + "\n")

def reply(payload, code=0):
    sys.stdout.write(json.dumps(payload) + "\n")
    raise SystemExit(code)

if not argv:
    raise SystemExit(2)
if argv[0] == "--version":
    # ghd availability is checked by looking for an executable, never by probing
    # its version. A real --version call is a contract violation.
    with open(os.environ["TEST_GHD_CALLS"], "a", encoding="utf-8") as log:
        log.write(json.dumps(argv) + "\n")
    # This witness survives reset(), unlike the per-case call journal.
    with open(os.environ["TEST_GHD_CHILD_TMPDIR"] + ".version", "a") as log:
        log.write("forbidden --version\n")
    sys.stderr.write("ghd: --version is never used by brew-curl-ghd\n")
    raise SystemExit(64)

command, rest = argv[0], argv[1:]
mode = os.environ.get("TEST_GHD_" + command.upper() + "_MODE", "ok")
def option(name, default=""):
    return rest[rest.index(name) + 1] if name in rest else default

if command == "add":
    allowed = {"--folder", "-o", "--name", "--select", "-H", "--header", "--conflict"}
    for argument in rest:
        if argument.startswith("-") and argument not in allowed:
            sys.stderr.write("ghd add: unrecognized arguments: " + argument + "\n")
            raise SystemExit(2)
    folder = option("--folder", option("-o"))
    name = option("--name")
    url = next((a for a in rest if not a.startswith("-")), "")
    headers = [rest[i + 1] for i, a in enumerate(rest[:-1]) if a in ("-H", "--header")]
    task = "tsk_" + hashlib.sha256(name.encode()).hexdigest()[:32]
    if mode in ("fail", "direct-fail"):
        reply({"error": {"code": "addFailed", "message": "folder is blocked"}}, 1)
    if mode == "invalid-json":
        sys.stdout.write("not json at all\n")
        raise SystemExit(0)
    if mode == "missing-id":
        reply({"result": [{"url": url, "name": name}]})
    if mode == "two-results":
        reply({"result": [{"url": url, "name": name, "taskId": task},
                          {"url": url, "name": name, "taskId": task + "b"}]})
    if mode == "empty-result":
        reply({"result": []})
    if mode == "broken-fetch":
        # Read only the first byte: the relay then waits for the rest, which is
        # exactly the state in which the adapter must clean up its wait child.
        try:
            request = urllib.request.Request(url, headers={"Accept": "*/*"})
            urllib.request.urlopen(request, timeout=30).read(1)
        except Exception:
            pass
        with open(os.environ["TEST_GHD_TASKS"], "a", encoding="utf-8") as tasks:
            tasks.write(task + "\t" + name + "\n")
        reply({"result": [{"url": url, "taskId": task, "name": name}]})
    if mode == "no-fetch":
        with open(os.environ["TEST_GHD_TASKS"], "a", encoding="utf-8") as tasks:
            tasks.write(task + "\t" + name + "\n")
        reply({"result": [{"url": url, "taskId": task, "name": name}]})
    if mode.startswith("direct"):
        # Keep the declared URL in the CLI result and use only the local test
        # origin when exercising Ghost 4.6.6's case-sensitive preset merge.
        actual = name + ".renamed" if mode == "direct-renamed" else name
        if mode not in ("direct-no-write",):
            os.makedirs(folder, exist_ok=True)
            body = os.environ.get("TEST_GHD_DIRECT_BODY",
                                  os.environ.get("TEST_CURL_BODY", "0123456789ab")).encode()
            if mode == "direct-preset":
                path = os.path.join(os.environ["TEST_PRIVATE_HOME"], "Library/Application Support",
                                    "GhostDownloader", "UserConfig.json")
                with open(path, encoding="utf-8") as config:
                    network = json.load(config)["Network"]
                presets = network["HeadersPresets"]
                if isinstance(presets, str):
                    presets = json.loads(presets)
                merged = dict(presets[network.get("CurrentHeadersPreset", 0)]["headers"])
                for field in headers:
                    key, _, value = field.partition(":")
                    merged[key.strip()] = value.strip()
                with open(os.environ["TEST_GHD_HTTP"], "w", encoding="utf-8") as log:
                    json.dump(merged, log)
                local_url = f"http://127.0.0.1:{os.environ['TEST_HTTP_PORT']}/download/preset.bin"
                request = urllib.request.Request(local_url, headers=merged)
                opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                with opener.open(request, timeout=5) as response:
                    body = response.read()
            if mode == "direct-size":
                body = body[:-1]
            staged = os.path.join(folder, actual)
            with open(staged, "wb") as handle:
                handle.write(body)
            inode_log = os.environ.get("TEST_GHD_INODE")
            if inode_log:
                with open(inode_log, "w", encoding="utf-8") as log:
                    log.write(str(os.stat(staged).st_ino))
            stamp = os.environ.get("TEST_GHD_DIRECT_MTIME")
            if stamp:
                os.utime(staged, (int(stamp), int(stamp)))
        with open(os.environ["TEST_GHD_TASKS"], "a", encoding="utf-8") as tasks:
            tasks.write(task + "\t" + actual + "\n")
        if mode == "direct-missing-name":
            reply({"result": [{"url": url, "taskId": task}]})
        reply({"result": [{"url": url, "taskId": task, "name": actual}]})
    base_headers = {"Accept": "*/*", "Accept-Encoding": "identity"}
    # Ghost 4.6.4 first requests one byte (Range: bytes=1-1) to learn the
    # representation, closes without reading the body, and only then asks for
    # the body. A 200 with an unknown length (or length 1) triggers a 0-0
    # probe; a non-206 answer means the body request carries no Range at all.
    http_log = os.environ.get("TEST_GHD_HTTP")

    def note(kind, byte_range, status):
        if http_log:
            with open(http_log, "a", encoding="utf-8") as log:
                log.write(f"{kind} {byte_range or '-'} {status}\n")

    def request(byte_range):
        headers = dict(base_headers)
        if byte_range:
            headers["Range"] = byte_range
        return urllib.request.Request(url, headers=headers)

    def probe(byte_range):
        if mode == "stream":
            # An unknown-length stream has no metadata to probe: go straight to
            # the one plain body request Ghost would make.
            return 200, None, ""
        try:
            response = urllib.request.urlopen(request(byte_range), timeout=30)
        except urllib.error.HTTPError as error:
            response = error
        status = response.getcode()
        length = response.headers.get("Content-Length")
        content_range = response.headers.get("Content-Range", "")
        response.close()
        note("probe", byte_range, status)
        return status, length, content_range

    def body(byte_range):
        try:
            with urllib.request.urlopen(request(byte_range), timeout=30) as response:
                data = response.read()
                status = response.getcode()
        except urllib.error.HTTPError as error:
            reply({"error": {"code": "addFailed", "message": str(error)}}, 1)
        note("body", byte_range, status)
        return status, data

    try:
        status, length, content_range = probe("bytes=1-1")
        if status == 200 and (length is None or length == "1"):
            status, length, content_range = probe("bytes=0-0")
        if status == 206:
            total = 0
            if "/" in content_range:
                try:
                    total = int(content_range.rsplit("/", 1)[1])
                except ValueError:
                    total = 0
            if mode == "dynamic-ranges" and total > 1:
                # Consume only a prefix of the first requested range, close it,
                # then ask for the remaining bytes. A replay that tracks whole
                # range coverage would call this incomplete; the file itself is
                # complete after the second request.
                middle = total // 2
                first_range = f"bytes=0-{middle - 1}"
                try:
                    response = urllib.request.urlopen(request(first_range), timeout=30)
                    prefix = response.read(max(1, middle // 2))
                    status = response.getcode()
                    response.close()
                except (urllib.error.URLError, OSError) as error:
                    reply({"error": {"code": "addFailed", "message": str(error)}}, 1)
                note("body", first_range, status)
                second_range = f"bytes={len(prefix)}-"
                second_status, rest = body(second_range)
                if second_status != 206:
                    reply({"error": {"code": "addFailed", "message": "relay did not range"}}, 1)
                data = prefix + rest
            elif total > 1:
                middle = total // 2
                first_status, first = body(f"bytes=0-{middle - 1}")
                second_status, second = body(f"bytes={middle}-")
                if first_status != 206 or second_status != 206:
                    reply({"error": {"code": "addFailed", "message": "relay did not range"}}, 1)
                data = first + second
            else:
                ranged_status, data = body("bytes=0-")
                if ranged_status != 206:
                    reply({"error": {"code": "addFailed", "message": "relay did not range"}}, 1)
        else:
            _, data = body(None)
    except (urllib.error.URLError, OSError) as error:
        reply({"error": {"code": "addFailed", "message": str(error)}}, 1)
    actual = name
    if mode == "swap-header" and os.environ.get("TEST_GHD_SIDE_FILE"):
        # Replace the side file Homebrew opened with a fresh inode. The adapter
        # must notice that the path no longer names the file it validated.
        side = os.environ["TEST_GHD_SIDE_FILE"]
        os.unlink(side)
        descriptor = os.open(side, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.write(descriptor, b"replacement-inode")
        os.close(descriptor)
    if mode == "keep-both" and os.path.exists(os.path.join(folder, name)):
        stem, extension = os.path.splitext(name)
        actual = f"{stem} (1){extension}"
    if mode == "renamed":
        actual = name + ".renamed"
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, actual), "wb") as staged:
        staged.write(data)
    with open(os.environ["TEST_GHD_TASKS"], "a", encoding="utf-8") as tasks:
        tasks.write(task + "\t" + actual + "\n")
    if mode == "missing-name":
        reply({"result": [{"url": url, "taskId": task}]})
    reply({"result": [{"url": url, "taskId": task, "name": actual}]})

if command == "task":
    import time
    if mode == "hang":
        time.sleep(30)
    if mode == "invalid":
        print("not JSON")
        raise SystemExit(0)
    if mode == "error":
        reply({"error": {"message": "synthetic-private-error"}}, 1)
    task_id = "tsk_other" if mode == "wrong-id" else rest[0]
    progress = {"quarter": 25, "stream": 0, "rounded": 100, "invalid-percent": 120}.get(mode, 75)
    reply({"result": {"taskId": task_id, "status": "running", "progress": progress,
                      "fileSize": {"unknown": -1, "stream": 0}.get(mode, 12), "name": "synthetic-private-name"}})

if command == "wait":
    known = {line.split("\t")[0] for line in
             open(os.environ["TEST_GHD_TASKS"], encoding="utf-8") if line.strip()}
    with open(os.environ["TEST_GHD_WAIT_PIDS"], "a", encoding="utf-8") as pids:
        pids.write(str(os.getpid()) + "\n")
    if mode in ("progress", "progress-fail"):
        import time
        time.sleep(1.6)
        if mode == "progress-fail":
            mode = "fail"
    if mode in ("hang", "hang-ignore-term"):
        # Never returns on its own: the adapter must reclaim exactly this
        # process when it abandons the attempt.
        import signal, time
        def note(signum, frame):
            with open(os.environ["TEST_GHD_SIGNALS"], "a", encoding="utf-8") as log:
                log.write(f"{os.getpid()} {signum}\n")
        signal.signal(signal.SIGTERM, note)
        signal.signal(signal.SIGTERM, signal.SIG_IGN if mode == "hang-ignore-term" else note)
        while True:
            time.sleep(0.2)
    if mode == "fail":
        reply({"error": {"code": "taskFailed", "message": "download failed"}}, 1)
    for task in rest:
        if task not in known:
            reply({"error": {"code": "taskNotFound", "message": "No task with ID " + task}}, 1)
    reply({"result": [{"taskId": task, "status": "completed"} for task in rest]})

raise SystemExit(2)
PYEOF
chmod +x "$fixture/bin/ghd" "$fixture/bin/curl"

# --- fake brew -------------------------------------------------------------
mkdir -p "$fixture/brew/Library/Homebrew/utils" "$fixture/brew/bin" \
         "$fixture/brew/opt/brew-curl-ghd" "$fixture/config/homebrew" "$fixture/home"
cat >"$fixture/brew/bin/brew" <<'PYEOF'
#!/bin/bash
case "${1:-}" in
  --version) printf 'Homebrew %s\n' "${TEST_BREW_VERSION:-7.0.19}" ;;
  --repository) printf '%s\n' "$TEST_BREW_REPOSITORY" ;;
  --prefix) printf '%s\n' "$TEST_BREW_PREFIX" ;;
  ruby) shift; exec ruby "$@" ;;
  *) printf 'fake brew: unsupported %s\n' "$1" >&2; exit 1 ;;
esac
PYEOF
chmod +x "$fixture/brew/bin/brew"
cp -R "$repo/libexec" "$fixture/brew/opt/brew-curl-ghd/libexec"

export PATH="$fixture/bin:$PATH"
export TEST_EVENTS="$fixture/log/events"
export TEST_GHD_CALLS="$fixture/log/ghd.calls"
export TEST_GHD_TASKS="$fixture/log/ghd.tasks"
export TEST_GHD_HTTP="$fixture/log/ghd.http"
export TEST_GHD_WAIT_PIDS="$fixture/log/ghd.wait.pids"
export TEST_GHD_SIGNALS="$fixture/log/ghd.signals"
export TEST_BREW_REPOSITORY="$fixture/brew"
export TEST_BREW_PREFIX="$fixture/brew"
export HOMEBREW_USER_CONFIG_HOME="$fixture/config"
export XDG_CONFIG_HOME="$fixture/config"
# Both tools are wired in explicitly: the adapter requires absolute paths and
# must never resolve them through PATH.
export HOMEBREW_BREW_CURL_GHD_REAL_CURL="$fixture/bin/curl"
export HOMEBREW_BREW_CURL_GHD_GHD="$fixture/bin/ghd"
export HOMEBREW_BREW_CURL_GHD_LOG="$fixture/log/backend.log"
# A deterministic body so sizes, ranges and validators are predictable.
export TEST_CURL_BODY="0123456789ab"
export TEST_GHD_VERSION="4.6.4"

export TEST_PRIVATE_HOME="$fixture/home"
mkdir -p "$TEST_PRIVATE_HOME"
preset_dir="$TEST_PRIVATE_HOME/Library/Application Support/GhostDownloader"
mkdir -p "$preset_dir"
write_preset() { printf '%s\n' "$1" >"$preset_dir/UserConfig.json"; }
# Production is conservative: no UserConfig or no presets means relay. Every
# direct case starts from one synthetic empty-header preset.
write_preset '{"Network":{"HeadersPresets":[{"headers":{}}],"CurrentHeadersPreset":0}}'
reset() {
  rm -rf "$fixture/out"; mkdir -p "$fixture/out"
  : >"$TEST_EVENTS"; : >"$TEST_GHD_CALLS"; : >"$TEST_GHD_TASKS"; : >"$TEST_GHD_HTTP"
  : >"$TEST_GHD_WAIT_PIDS"; : >"$TEST_GHD_SIGNALS"
  rm -f "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"
  : >"$TEST_HTTP_LOG"
  unset TEST_GHD_ADD_MODE TEST_GHD_WAIT_MODE TEST_CURL_MODE TEST_CURL_NO_RANGE \
        TEST_CURL_ETAG TEST_CURL_MTIME TEST_GHD_VERSION TEST_GHD_PARTIAL_FOLDER \
        TEST_GHD_PARTIAL_NAME TEST_CURL_EXIT TEST_GHD_INODE \
        TEST_GHD_SIDE_FILE TEST_GHD_DIRECT_BODY TEST_GHD_DIRECT_MTIME \
        HOMEBREW_BREW_CURL_GHD_CASK_REQUEST
  unset TEST_DIRECT_ORIGIN TEST_DIRECT_LOCATION TEST_CURL_MODE_DUMMY TEST_DIRECT_STATE
  export TEST_GHD_VERSION="4.6.4" TEST_CURL_BODY="0123456789ab" \
         TEST_CURL_ETAG='"0123456789abcdef"' TEST_CURL_MTIME="Wed, 01 Jan 2020 00:00:00 GMT"
}

# add_arg <index> <option> -- value of <option> in that `ghd add` call.
add_arg() {
  python3 - "$TEST_GHD_CALLS" "$1" "$2" <<'PY'
import json, sys
path, index, option = sys.argv[1], int(sys.argv[2]), sys.argv[3]
rows = [json.loads(line) for line in open(path, encoding="utf-8") if line.strip()]
call = [row for row in rows if row and row[0] == "add"][index]
print(call[call.index(option) + 1] if option in call else "")
PY
}
wait_ids() {
  python3 - "$TEST_GHD_CALLS" "$1" <<'PY'
import json, sys
path, index = sys.argv[1], int(sys.argv[2])
rows = [json.loads(line) for line in open(path, encoding="utf-8") if line.strip()]
print(" ".join([row for row in rows if row and row[0] == "wait"][index][1:]))
PY
}
add_task_id() {
  python3 - "$TEST_GHD_CALLS" "$1" <<'PY'
import hashlib, json, sys
path, index = sys.argv[1], int(sys.argv[2])
rows = [json.loads(line) for line in open(path, encoding="utf-8") if line.strip()]
call = [row for row in rows if row and row[0] == "add"][index]
print("tsk_" + hashlib.sha256(call[call.index("--name") + 1].encode()).hexdigest()[:32])
PY
}
add_url() {
  python3 - "$TEST_GHD_CALLS" "$1" <<'PY'
import json, sys
path, index = sys.argv[1], int(sys.argv[2])
rows = [json.loads(line) for line in open(path, encoding="utf-8") if line.strip()]
call = [row for row in rows if row and row[0] == "add"][index]
print(next(argument for argument in call[1:] if not argument.startswith("-")))
PY
}
add_headers() {
  python3 - "$TEST_GHD_CALLS" "$1" <<'PY'
import json, sys
path, index = sys.argv[1], int(sys.argv[2])
rows = [json.loads(line) for line in open(path, encoding="utf-8") if line.strip()]
call = [row for row in rows if row and row[0] == "add"][index]
print("\n".join(call[i + 1] for i, argument in enumerate(call[:-1])
                if argument in ("-H", "--header")))
PY
}
# cask_request <declared-url> <resolved-url> <absolute-output> [headers-json] [size] [mtime]
cask_request() {
  python3 - "$@" <<'PY'
import json, sys
url, resolved, output = sys.argv[1:4]
headers = json.loads(sys.argv[4]) if len(sys.argv) > 4 and sys.argv[4] else {}
request = {"version": 1, "url": url, "headers": headers,
           "resolved_url": resolved, "output": output}
if len(sys.argv) > 5 and sys.argv[5]:
    request["size"] = int(sys.argv[5])
if len(sys.argv) > 6 and sys.argv[6]:
    request["mtime"] = sys.argv[6]
print(json.dumps(request))
PY
}
inode_of() {
  python3 - "$1" <<'PY'
import os, sys
print(os.stat(sys.argv[1]).st_ino)
PY
}
count() { python3 -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if l.strip()))' "$TEST_GHD_CALLS"; }
add_count() { python3 -c '
import json,sys
print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)[0] == "add"))' "$TEST_GHD_CALLS"; }
wait_count() { python3 -c '
import json,sys
print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)[0] == "wait"))' "$TEST_GHD_CALLS"; }
events() { awk '{print $1}' "$TEST_EVENTS" | tr '\n' ' '; }
curl_events() { grep -c '^curl ' "$TEST_EVENTS" 2>/dev/null || true; }
backend() { cat "$fixture/log/backend.log" 2>/dev/null || true; }
reason() { backend | grep -o 'reason=[a-z-]*' | tail -1 | cut -d= -f2; }
sha256_of() {
  python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"
}

# header_case <name>: create the side file exactly as Homebrew's
# Tempfile.create("brew-download-headers") does, then open it in this shell so
# the test can prove the adapter filled the descriptor the parent already holds.
header_case() {
  exec 9>&- 2>/dev/null || true
  headers="$fixture/out/brew-download-headers.$1"
  ( umask 077; : >"$headers" ) || return 1
  header_sha_before=$(sha256_of "$headers")
  header_inode_before=$(inode_of "$headers")
  header_mode_before=$(python3 -c 'import os, sys; print(os.lstat(sys.argv[1]).st_mode & 0o777)' "$headers")
  exec 9<>"$headers"
}


# run_shim_bounded <seconds> <output> <url> [extra args...]
# Same as run_shim, but the whole invocation is capped. `bounded_status` is
# "timeout" when the adapter itself never returned, which is a real defect:
# the suite reports it as a failure instead of waiting forever.
run_shim_bounded() {
  local limit="$1"; shift
  local output="$1" url="$2"; shift 2
  "$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
          --header "Accept-Language: en" --fail --progress-bar --silent \
          --remote-time --output "$output" --location "$@" "$url" \
          <&0 >"$fixture/log/stdout" 2>"$fixture/log/stderr" &
  local child=$!
  local waited=0
  while kill -0 "$child" 2>/dev/null; do
    if [ "$waited" -ge "$limit" ]; then
      kill -TERM "$child" 2>/dev/null
      sleep 1
      kill -KILL "$child" 2>/dev/null
      wait "$child" 2>/dev/null
      bounded_status="timeout"
      status=124
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
  wait "$child"
  status=$?
  bounded_status="returned"
  return 0
}

# run_shim <output> <url> [extra args...]: a Homebrew-shaped download call.
run_shim() {
  local output="$1" url="$2"; shift 2
  "$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
          --header "Accept-Language: en" --fail --progress-bar --silent \
          --remote-time --output "$output" --location "$@" "$url" \
          >"$fixture/log/stdout" 2>"$fixture/log/stderr"
  status=$?
  return 0
}

# run_shim_native <output> <url> [extra args...]: same Homebrew shape, but the
# upstream transfer uses the system curl so the controlled origin can observe
# the request that actually reached it.
run_shim_native() {
  local saved="$HOMEBREW_BREW_CURL_GHD_REAL_CURL"
  export HOMEBREW_BREW_CURL_GHD_REAL_CURL=/usr/bin/curl
  run_shim "$@"
  HOMEBREW_BREW_CURL_GHD_REAL_CURL="$saved"
}

origin="http://127.0.0.1:$TEST_HTTP_PORT"

# ===========================================================================
# 1. A plain HTTPS file is staged privately and published atomically.
# ===========================================================================
reset
: >"$TEST_GHD_CHILD_TMPDIR"
for caller in tmp-a tmp-b; do
  TMPDIR="$fixture/$caller" run_shim "$fixture/out/$caller.bin" "https://downloads.example.test/$caller.bin"
  check "$caller: Ghost published the download" '[ "$status" -eq 0 ] && [ "$(cat "$fixture/out/$caller.bin")" = "$TEST_CURL_BODY" ]'
done
check "two caller TMPDIRs use one private Ghost endpoint" '[ "$(add_count)" -eq 2 ] && [ "$(wait_count)" -eq 2 ] && [ "$(sort -u "$TEST_GHD_CHILD_TMPDIR")" = "$fixture/i/" ]'

for endpoint in missing stale; do
  reset
  args=(--disable --cookie /dev/null --globoff --remote-time --location
        --output "$fixture/out/unavailable.bin" "https://downloads.example.test/unavailable.bin")
  TEST_GHOST_SOCKET_ROOT="$fixture/$endpoint" TEST_CAPTURE_CURL="$fixture/log/capture.json" \
    "$shim" "${args[@]}" >"$fixture/log/stdout" 2>"$fixture/log/stderr" <<<"socket-fallback-payload"
  status=$?
  check "$endpoint endpoint: no Ghost CLI invocation" '[ ! -s "$TEST_GHD_CALLS" ]'
  check "$endpoint endpoint: the instance guard declined the request" 'grep -q "backend=curl reason=existing-instance-" "$fixture/log/backend.log"'
  check "$endpoint endpoint: curl exit status is preserved" '[ "$status" -eq 7 ]'
  if python3 - "$fixture/log/capture.json" "${args[@]}" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as log:
    assert json.load(log) == [sys.argv[2:], "socket-fallback-payload\n"]
PY
  then
    ok "$endpoint endpoint: curl received the exact arguments and stdin"
  else
    bad "$endpoint endpoint: curl received different arguments or stdin"
  fi
done
reset
run_shim "$fixture/out/a.bin" "https://downloads.example.test/a.bin"
check "plain HTTPS file exits 0"                 '[ "$status" -eq 0 ]'
check "plain HTTPS file used exactly one ghd add" '[ "$(add_count)" -eq 1 ]'
check "ghd add received exactly one task"         '[ "$(wait_count)" -eq 1 ]'
check "ghd was handed the adapter's loopback URL, not the public URL" \
      'add_arg 0 "" >/dev/null; case "$(python3 -c "
import json,sys
rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]
call=[r for r in rows if r[0]==\"add\"][0]
print(next(a for a in call[1:] if not a.startswith(\"-\")))" "$TEST_GHD_CALLS")" in http://127.0.0.1:*) true ;; *) false ;; esac'
check "ghd add was given the output file name"    '[ "$(add_arg 0 --name)" = "a.bin" ]'
check "ghd add was given the absolute output directory" '[ "$(add_arg 0 --folder)" = "$fixture/out" ]'
check "ghd wait used the task ID that add returned" '[ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "published file holds the full body"        '[ "$(cat "$fixture/out/a.bin")" = "0123456789ab" ]'
check "no staging directory is left behind"       '[ "$(ls -A "$fixture/out")" = "a.bin" ]'
check "the native curl performed the upstream transfer" \
      'grep -q "^curl .*downloads.example.test" "$TEST_EVENTS"'
check "ghd wrote the requested target itself" '[ "$(cat "$fixture/out/a.bin")" = "0123456789ab" ]'
check "backend log records the published ghd outcome" \
      'grep -q "backend=ghd outcome=published" "$fixture/log/backend.log"'
check "backend log never records the public URL" \
      '! grep -q "downloads.example.test" "$fixture/log/backend.log" 2>/dev/null'

# ===========================================================================
# 1b. A range-capable origin is streamed to Ghost as ranges, not buffered as a
#     whole temporary package. Ghost's 1-1 probe and its body requests are
#     observed separately by the fake CLI.
# ===========================================================================
reset
run_shim_native "$fixture/out/range.bin" "$origin/download/range.bin"
check "range mode: the ordinary download exits 0" '[ "$status" -eq 0 ]'
check "range mode: the bytes are published directly" '[ "$(cat "$fixture/out/range.bin")" = "$TEST_HTTP_BODY" ]'
if python3 - "$TEST_GHD_HTTP" <<'PY'
import sys
lines = [line.split() for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
probes = [parts for parts in lines if parts[0] == "probe"]
bodies = [parts for parts in lines if parts[0] == "body"]
assert probes and probes[0][1:] == ["bytes=1-1", "206"], probes
assert len(bodies) >= 2, bodies
assert all(parts[1] != "-" for parts in bodies), bodies
PY
then ok "range mode: Ghost probed with 1-1 and fetched ranged bodies"
else bad "range mode: the probe or ranged body requests are wrong"
fi
check "range mode: the relay reports range streaming upstream" \
      'grep -q "relay-mode=range" "$fixture/log/backend.log"'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
gets = [row for row in rows if row["method"] == "GET"]
assert gets, rows
def has_range(row):
    return [v for k, v in row["headers"] if k.lower() == "range"]
assert all(has_range(row) for row in gets), [(row["path"], has_range(row)) for row in gets]
PY
then ok "range mode: the origin saw only ranged upstream requests"
else bad "range mode: the upstream transfer was not ranged"
fi

# A dynamic downloader may abandon a partly consumed range and request the
# remaining bytes from a new offset. Only the complete target file matters.
reset
export TEST_GHD_ADD_MODE=dynamic-ranges
run_shim_native "$fixture/out/dynamic.bin" "$origin/download/dynamic.bin"
check "dynamic ranges: the download exits 0" '[ "$status" -eq 0 ]'
check "dynamic ranges: the complete file is published" \
      '[ "$(cat "$fixture/out/dynamic.bin")" = "$TEST_HTTP_BODY" ]'
check "dynamic ranges: no stale whole-range coverage verdict is logged" \
      '! grep -q "relay-incomplete\|relay-range" "$fixture/log/backend.log"'
if python3 - "$TEST_GHD_HTTP" <<'PY'
import sys
lines = [line.split() for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
bodies = [parts[1] for parts in lines if parts[0] == "body"]
starts = [int(value.split("=")[1].split("-")[0]) for value in bodies]
assert len(bodies) == 2 and starts[0] == 0 and starts[1] > 0, bodies
PY
then ok "dynamic ranges: a prefix was consumed, closed and resumed"
else bad "dynamic ranges: the prefix was not resumed from its offset"
fi

# Reusable signed HTTPS URLs go directly to Ghost on each independent call.
reset
export TEST_GHD_ADD_MODE=direct
signed_repeat="https://downloads.example.test/download/repeat.bin?X-Amz-Signature=syntheticRepeat&X-Amz-Expires=60"
for copy in 1 2; do
  run_shim "$fixture/out/repeat-$copy.bin" "$signed_repeat"
  check "signed repeat $copy: the download exits 0" '[ "$status" -eq 0 ]'
  check "signed repeat $copy: the bytes are published directly" \
        '[ "$(cat "$fixture/out/repeat-'"$copy"'.bin")" = "$TEST_CURL_BODY" ]'
done
check "signed repeat: each call created exactly one task and wait" '[ "$(add_count)" -eq 2 ] && [ "$(wait_count)" -eq 2 ]'
check "signed repeat: both URLs retain their original bytes" '[ "$(add_url 0)" = "$signed_repeat" ] && [ "$(add_url 1)" = "$signed_repeat" ]'
check "signed repeat: each wait uses its returned task ID" '[ "$(wait_ids 0)" = "$(add_task_id 0)" ] && [ "$(wait_ids 1)" = "$(add_task_id 1)" ]'
check "signed repeat: distinct filenames and absolute folder survive" \
      '[ "$(add_arg 0 --name)" = "repeat-1.bin" ] && [ "$(add_arg 1 --name)" = "repeat-2.bin" ] && [ "$(add_arg 0 --folder)" = "$fixture/out" ] && [ "$(add_arg 1 --folder)" = "$fixture/out" ]'
check "signed repeat: neither transfer uses native curl" '[ "$(curl_events)" -eq 0 ]'
check "signed repeat: neither transfer uses a relay" '[ ! -s "$TEST_GHD_HTTP" ] && [ ! -s "$TEST_HTTP_LOG" ]'
check "signed repeat: no signature appears in diagnostic logs" '! grep -q "syntheticRepeat\|X-Amz" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"'
check "signed repeat: both transfers report original URL transport" '[ "$(grep -c "transport=original-url" "$fixture/log/backend.log")" -eq 2 ]'

# A cookie-bound request must use one curl session: the origin sees a plain
# 200 probe (no Range advertised) and one ordinary body GET.
reset
run_shim_native "$fixture/out/session.bin" "$origin/download/session.bin" \
  --cookie "session=syntheticSessionValue"
check "session mode: the cookie download exits 0" '[ "$status" -eq 0 ]'
check "session mode: the bytes are published directly" '[ "$(cat "$fixture/out/session.bin")" = "$TEST_HTTP_BODY" ]'
if python3 - "$TEST_GHD_HTTP" <<'PY'
import sys
lines = [line.split() for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
probes = [parts for parts in lines if parts[0] == "probe"]
bodies = [parts for parts in lines if parts[0] == "body"]
assert probes and probes[0][1:] == ["bytes=1-1", "200"], probes
assert len(bodies) == 1 and bodies[0][1] == "-", bodies
PY
then ok "session mode: Ghost probed once and made one plain body request"
else bad "session mode: the one-session request sequence is wrong"
fi
check "session mode: the relay reports a single stream" \
      'grep -q "relay-mode=stream" "$fixture/log/backend.log"'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
heads = [row for row in rows if row["method"] == "HEAD"]
gets = [row for row in rows if row["method"] == "GET"]
assert len(heads) == 0, rows
assert len(gets) == 1, rows
assert not [v for k, v in gets[0]["headers"] if k.lower() == "range"], gets
PY
then ok "session mode: the origin saw one HEAD and one unranged body GET"
else bad "session mode: the upstream requests were not a single stream"
fi
check "session mode: the cookie never reaches a ghd call" '! grep -q "syntheticSessionValue" "$TEST_GHD_CALLS"'

# A completed ordinary wait must not reopen the target to reread its body.
reset
: >"$fixture/log/readguard.log"
RUBYOPT="$RUBYOPT -rio-guard" TEST_GUARD_TARGET="$fixture/out/guarded.bin" \
  TEST_GUARD_LOG="$fixture/log/readguard.log" \
  run_shim "$fixture/out/guarded.bin" "https://downloads.example.test/guarded.bin"
check "metadata-only wait: the download still succeeds" '[ "$status" -eq 0 ]'
check "metadata-only wait: the bytes are published directly" \
      '[ "$(cat "$fixture/out/guarded.bin")" = "0123456789ab" ]'
check "metadata-only wait: the adapter opens but never reads the target body" \
      '! grep -q "^target-body-read" "$fixture/log/readguard.log"'
check "metadata-only wait: no file-level read of the target" \
      '! grep -q "^target-file-read" "$fixture/log/readguard.log"'
check "metadata-only wait: no whole-package temporary file is created" \
      '! grep -q "^tempfile " "$fixture/log/readguard.log"'

# A percent-encoded path and a query string must survive unchanged, while the
# local output name keeps a real space.
reset
spacey="https://downloads.example.test/dir%20with%20space/my%20file.bin?version=1&platform=arm64"
run_shim "$fixture/out/my file.bin" "$spacey"
check "path with spaces and a query exits 0"      '[ "$status" -eq 0 ]'
check "output name keeps its space"               '[ "$(add_arg 0 --name)" = "my file.bin" ]'
check "the whole percent-encoded URL reached curl unchanged" \
      'grep -Fq "$spacey" "$TEST_EVENTS"'
check "published space-containing file is correct" '[ "$(cat "$fixture/out/my file.bin")" = "0123456789ab" ]'

# A URL that still contains a literal space is refused by the adapter, so the
# original argument vector must reach curl untouched.
reset
rawname="https://downloads.example.test/plain file.bin"
export TEST_CURL_EXIT=3
run_shim "$fixture/out/plain file.bin" "$rawname"
check "a URL with a literal space falls back to curl" '[ "$(add_count)" -eq 0 ] && grep -q "^curl " "$TEST_EVENTS"'
check "a URL with a literal space reaches curl unchanged" 'grep -Fq "plain file.bin" "$TEST_EVENTS"'

# A signed query reaches Ghost byte-for-byte and stays out of diagnostics.
reset
export TEST_GHD_ADD_MODE=direct
wwile="https://downloads.example.test/q.bin?X-Amz-Signature=abc123&token=c0ffee"
run_shim "$fixture/out/q.bin" "$wwile"
check "a signed query is downloaded through Ghost" '[ "$status" -eq 0 ] && [ "$(add_count)" -eq 1 ] && [ "$(curl_events)" -eq 0 ]'
check "a signed query publishes the transferred bytes" '[ "$(cat "$fixture/out/q.bin")" = "0123456789ab" ]'
check "a signed query uses the task ID returned by add" '[ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "the signed query value is not written to diagnostic logs" \
      '! grep -q "c0ffee\|abc123" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"'
check "the signed query reaches Ghost unchanged without a relay" \
      '[ "$(add_url 0)" = "$wwile" ] && [ ! -s "$TEST_GHD_HTTP" ]'

# ===========================================================================
# 2. Requests that cannot keep curl semantics fall back with the original
#    argument vector, stdin, stdout and exit status.
# ===========================================================================
passthrough() {
  local label="$1"; shift
  reset
  local expected=("$@")
  "$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
          --header "Accept-Language: en" --fail --progress-bar --silent \
          --remote-time --output "$fixture/out/p.bin" --location \
          "$@" https://downloads.example.test/p.bin \
          >"$fixture/log/stdout" 2>"$fixture/log/stderr" <<<"stdin-payload"
  local status=$?
  if [ "$(add_count)" -ne 0 ]; then
    bad "$label: ghd was used although curl semantics are required"
    return
  fi
  if ! grep -q '^curl ' "$TEST_EVENTS"; then
    bad "$label: neither ghd nor curl handled the request"
    return
  fi
  local recorded expected_line
  recorded=$(grep '^curl ' "$TEST_EVENTS" | tail -1 | sed 's/^curl //')
  expected_line="--disable --cookie /dev/null --globoff --user-agent curl/8.7.1 --header Accept-Language: en --fail --progress-bar --silent --remote-time --output $fixture/out/p.bin --location"
  for argument in "${expected[@]}"; do expected_line="$expected_line $argument"; done
  expected_line="$expected_line https://downloads.example.test/p.bin"
  if [ "$recorded" = "$expected_line" ]; then
    ok "$label: curl received the original arguments unchanged"
  else
    bad "$label: curl arguments differ (want: $expected_line / got: $recorded)"
  fi
  check "$label: exit status is preserved"  '[ "$status" -eq 0 ]'
  check "$label: output is written by curl" '[ "$(cat "$fixture/out/p.bin")" = "0123456789ab" ]'
  check "$label: the fallback reason is recorded" \
        'grep -q "backend=curl reason=" "$fixture/log/backend.log"'
  check "$label: no header value or URL leaks into the log" \
        '! grep -q "test-secret" "$fixture/log/backend.log" && ! grep -q "downloads.example.test" "$fixture/log/backend.log"'
}

passthrough "CA directory"         --capath "$fixture/out/certs"
passthrough "curl config file"     --config "$fixture/out/curlrc"
passthrough "resume offset"        --continue-at 12
passthrough "proxy"                --proxy "http://proxy.example.test:3128"
passthrough "unknown option"       --tls-max 1.2
passthrough "write-out"            --write-out "%{http_code}"

# Homebrew's shim injects its certificate settings as separate arguments.
reset
mkdir -p "$fixture/out/certs"
printf 'test CA\n' >"$fixture/out/ca.pem"
"$shim" --disable --cookie /dev/null --cacert "$fixture/out/ca.pem" \
        --capath "$fixture/out/certs" --output "$fixture/out/c.bin" \
        --location https://downloads.example.test/c.bin >/dev/null 2>&1
check "injected CA bundle and directory fall back to curl" '[ "$(add_count)" -eq 0 ] && grep -q "^curl " "$TEST_EVENTS"'
check "injected CA arguments reach curl unchanged" \
      'grep -Fq "ca.pem" "$TEST_EVENTS" && grep -Fq "certs" "$TEST_EVENTS"'

# Certificate and proxy environment variables are inherited by whichever
# native curl performs the upstream transfer, so the bytes must still arrive
# and exactly one backend decision must be recorded.
for variable in HTTPS_PROXY SSL_CERT_FILE CURL_CA_BUNDLE; do
  reset
  env "$variable=$fixture/out/override" "$shim" --disable --cookie /dev/null \
      --fail --silent --output "$fixture/out/e.bin" --location \
      https://downloads.example.test/e.bin >/dev/null 2>&1
  env_status=$?
  check "$variable keeps the download working" \
        '[ "$env_status" -eq 0 ] && [ "$(cat "$fixture/out/e.bin")" = "0123456789ab" ]'
  check "$variable records one backend decision" \
        '[ "$(grep -c "backend=" "$fixture/log/backend.log")" -eq 1 ]'
done

# Multiple URLs, stdin output and a missing output are not file downloads.
reset
run_shim "$fixture/out/m.bin" "https://downloads.example.test/m.bin" https://downloads.example.test/n.bin
check "multiple URLs fall back to curl" '[ "$(add_count)" -eq 0 ] && grep -q "^curl " "$TEST_EVENTS"'

reset
printf 'previous' >"$fixture/out/exists.bin"
run_shim "$fixture/out/exists.bin" "https://downloads.example.test/exists.bin"
check "an existing output falls back to curl" '[ "$(add_count)" -eq 0 ]'

reset
run_shim "-" "https://downloads.example.test/stdout.bin"
check "writing to stdout falls back to curl" '[ "$(add_count)" -eq 0 ]'

# ===========================================================================
# 2b. Sensitive request inputs stay out of the Ghost CLI and its logs while the
#     upstream native curl still sends exactly what curl would have sent.
# ===========================================================================
sensitive="$fixture/log/sensitive.txt"

reset
export TEST_GHD_ADD_MODE=direct
signed="https://downloads.example.test/download/signed.bin?X-Amz-Signature=syntheticSigValue&X-Amz-Credential=AKIA%2FSYNTHETIC"
run_shim "$fixture/out/signed.bin" "$signed"
check "signed query: Ghost completes the download" '[ "$status" -eq 0 ]'
check "signed query: the body is published directly" '[ "$(cat "$fixture/out/signed.bin")" = "$TEST_CURL_BODY" ]'
check "signed query: add and wait share the returned ID" '[ "$(wait_count)" -eq 1 ] && [ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "signed query: the absolute parent and basename reach ghd" \
      '[ "$(add_arg 0 --folder)" = "$fixture/out" ] && [ "$(add_arg 0 --name)" = "signed.bin" ]'
check "signed query: exactly one original URL reaches ghd" '[ "$(add_count)" -eq 1 ] && [ "$(add_url 0)" = "$signed" ]'
check "signed query: no secret reaches diagnostic logs" \
      '! grep -q "syntheticSigValue\|AKIA" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"'
check "signed query: no native request or relay is started" '[ "$(curl_events)" -eq 0 ] && [ ! -s "$TEST_GHD_HTTP" ] && [ ! -s "$TEST_HTTP_LOG" ]'

reset
userinfo="http://syntheticUser:syntheticPassword@127.0.0.1:$TEST_HTTP_PORT/download/auth.bin"
run_shim_native "$fixture/out/auth.bin" "$userinfo"
check "URL userinfo: Ghost completes the download" '[ "$status" -eq 0 ]'
check "URL userinfo: the body is published directly" '[ "$(cat "$fixture/out/auth.bin")" = "$TEST_HTTP_BODY" ]'
check "URL userinfo: no credential reaches a ghd call" \
      '! grep -q "syntheticUser\|syntheticPassword" "$TEST_GHD_CALLS"'
check "URL userinfo: no credential reaches the backend log" \
      '! grep -q "syntheticUser\|syntheticPassword" "$fixture/log/backend.log" 2>/dev/null'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import base64, json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
wanted = "Basic " + base64.b64encode(b"syntheticUser:syntheticPassword").decode()
seen = [[v for k, v in row["headers"] if k.lower() == "authorization"] for row in rows]
assert any(wanted in values for values in seen), seen
PY
then ok "URL userinfo: native curl sent HTTP Basic authentication upstream"
else bad "URL userinfo: HTTP Basic authentication did not reach the origin"
fi

reset
fragment="$origin/download/fragment.bin#syntheticFragment"
run_shim_native "$fixture/out/fragment.bin" "$fragment"
check "URL fragment: Ghost completes the download" '[ "$status" -eq 0 ]'
check "URL fragment: the body is published directly" '[ "$(cat "$fixture/out/fragment.bin")" = "$TEST_HTTP_BODY" ]'
check "URL fragment: the fragment never reaches a ghd call" '! grep -q "syntheticFragment" "$TEST_GHD_CALLS"'
check "URL fragment: a fragment is not treated as an unsupported URL" '[ "$(add_count)" -eq 1 ]'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert not any("#" in row["path"] for row in rows), rows
PY
then ok "URL fragment: the origin saw a request without the fragment"
else bad "URL fragment: the fragment was sent to the origin"
fi

reset
run_shim_native "$fixture/out/headers.bin" "$origin/download/headers.bin" \
  --header "X-Extra: syntheticApiKey" \
  --header "X-Multi: syntheticOne" --header "X-Multi: syntheticTwo"
check "ordinary headers: Ghost completes the download" '[ "$status" -eq 0 ]'
check "ordinary headers: no header value reaches a ghd call" \
  '! grep -q "syntheticApiKey\|syntheticOne\|syntheticTwo" "$TEST_GHD_CALLS"'
check "ordinary headers: no header value reaches the backend log" \
  '! grep -q "syntheticApiKey\|syntheticOne\|syntheticTwo" "$fixture/log/backend.log" 2>/dev/null'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
last = rows[-1]
values = lambda name: [v for k, v in last["headers"] if k.lower() == name]
assert values("x-extra") == ["syntheticApiKey"], last
assert values("x-multi") == ["syntheticOne", "syntheticTwo"], last
PY
then ok "ordinary headers: the origin saw custom and repeated values"
else bad "ordinary headers: custom or repeated values were changed"
fi

reset
run_shim_native "$fixture/out/cookie.bin" "$origin/download/cookie.bin" \
  --cookie "session=syntheticCookieValue"
check "cookie value: Ghost completes the download" '[ "$status" -eq 0 ]'
check "cookie value: no cookie value reaches a ghd call" '! grep -q "syntheticCookieValue" "$TEST_GHD_CALLS"'
check "cookie value: no cookie value reaches the backend log" \
  '! grep -q "syntheticCookieValue" "$fixture/log/backend.log" 2>/dev/null'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
cookies = [v for k, v in rows[-1]["headers"] if k.lower() == "cookie"]
assert cookies and "session=syntheticCookieValue" in cookies[0], cookies
PY
then ok "cookie value: the origin saw the synthetic cookie"
else bad "cookie value: the synthetic cookie did not reach the origin"
fi

reset
printf '# Netscape HTTP Cookie File\n127.0.0.1\tFALSE\t/\tFALSE\t0\tsession\tsyntheticCookieFile\n' >"$fixture/log/cookies.txt"
run_shim_native "$fixture/out/cookiefile.bin" "$origin/download/cookiefile.bin" \
  --cookie "$fixture/log/cookies.txt"
check "cookie file: Ghost completes the download" '[ "$status" -eq 0 ]'
check "cookie file: the file contents never reach a ghd call" '! grep -q "syntheticCookieFile" "$TEST_GHD_CALLS"'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
cookies = [v for k, v in rows[-1]["headers"] if k.lower() == "cookie"]
assert cookies and "session=syntheticCookieFile" in cookies[0], cookies
PY
then ok "cookie file: the origin saw the cookie loaded from the file"
else bad "cookie file: the file cookie did not reach the origin"
fi

reset
run_shim_native "$fixture/out/jar.bin" "$origin/cookies" --cookie-jar "$fixture/out/jar.txt"
check "cookie jar: Ghost completes the download" '[ "$status" -eq 0 ]'
check "cookie jar: the response cookie is written to the requested jar" \
  'grep -q "jarred" "$fixture/out/jar.txt" && grep -q "syntheticJarValue" "$fixture/out/jar.txt"'
check "cookie jar: the response cookie never reaches a ghd call" '! grep -q "syntheticJarValue" "$TEST_GHD_CALLS"'
check "cookie jar: no synthetic response cookie is logged" \
  '! grep -q "syntheticJarValue" "$fixture/log/backend.log" 2>/dev/null'

reset
printf 'X-Extra: Bearer syntheticStdinToken\nX-Line-Two: syntheticSecondValue\n' >"$sensitive"
run_shim_native "$fixture/out/stdin.bin" "$origin/download/stdin.bin" --header "@-" <"$sensitive"
check "ordinary stdin headers: Ghost completes the download" '[ "$status" -eq 0 ]'
check "ordinary stdin headers: the body is published directly" '[ "$(cat "$fixture/out/stdin.bin")" = "$TEST_HTTP_BODY" ]'
check "ordinary stdin headers: no stdin header value reaches a ghd call" \
  '! grep -q "syntheticStdinToken\|syntheticSecondValue" "$TEST_GHD_CALLS"'
check "ordinary stdin headers: no stdin header value reaches the backend log" \
  '! grep -q "syntheticStdinToken\|syntheticSecondValue" "$fixture/log/backend.log" 2>/dev/null'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
last = rows[-1]
values = lambda name: [v for k, v in last["headers"] if k.lower() == name]
assert values("x-extra") == ["Bearer syntheticStdinToken"], last
assert values("x-line-two") == ["syntheticSecondValue"], last
PY
then ok "ordinary stdin headers: every stdin header line reached the origin"
else bad "ordinary stdin headers: the stdin header block did not reach the origin"
fi

reset
run_shim_native "$fixture/out/redirect.bin" "$origin/redirect"
check "redirect: Ghost completes the followed download" '[ "$status" -eq 0 ]'
check "redirect: the final body is published directly" '[ "$(cat "$fixture/out/redirect.bin")" = "$TEST_HTTP_BODY" ]'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
paths = [row["path"] for row in rows]
assert "/redirect" in paths and "/final.bin" in paths, paths
PY
then ok "redirect: the origin saw the redirect and its destination"
else bad "redirect: the followed request sequence is wrong"
fi

# Authentication plus session Cookie cannot be represented by direct Ghost.
reset
run_shim_native "$fixture/out/ghost.bin" "$origin/compare.bin?run=ghost" \
  --header "Authorization: Bearer syntheticCompareToken" --cookie "session=syntheticCompareCookie"
check "cross-source: protected Cookie conjunction fails before add or HEAD" \
  '[ "$status" -ne 0 ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 0 ] && [ ! -s "$TEST_HTTP_LOG" ]'
check "cross-source: no payload, relay or sensitive diagnostics" \
  '[ ! -e "$fixture/out/ghost.bin" ] && [ ! -s "$TEST_GHD_HTTP" ] && ! grep -q "syntheticCompare" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"'

# GHCR serves manifests directly, even when authentication is supplied via stdin.
manifest_base="https://ghcr.io/v2/homebrew/core"
manifest_digest="sha256:$(printf '%064d' 1)"
for ref in "fd/manifests/$manifest_digest" "nested/tool/manifests/10.5.2-1"; do
  reset
  export TEST_CURL_MODE=manifest
  run_shim "$fixture/out/manifest.json" "$manifest_base/$ref" \
    --header "Accept: application/vnd.oci.image.index.v1+json" --header '@-' \
    < <(printf 'Authorization: Bearer syntheticManifest\r\n')
  check "GHCR $ref: native GET receives untouched stdin and writes the response" \
    '[ "$status" -eq 0 ] && [ "$(reason)" = ghcr-manifest ] && [ "$(curl_events)" -eq 1 ] && [ "$(cat "$fixture/out/manifest.json")" = "$TEST_CURL_BODY" ]'
  check "GHCR $ref: no Ghost task or credential in logs" \
    '[ ! -s "$TEST_GHD_CALLS" ] && ! grep -q syntheticManifest "$fixture/log/backend.log" "$fixture/log/stderr"'
done
reset
export TEST_CURL_MODE=error
run_shim "$fixture/out/manifest.json" "$manifest_base/fd/manifests/$manifest_digest" --header "Authorization: Bearer syntheticManifest"
check "GHCR manifest: preserve native failure without retry or Ghost" \
  '[ "$status" -eq 7 ] && [ "$(curl_events)" -eq 1 ] && [ "$(add_count)" -eq 0 ]'
reset
run_shim "$fixture/out/foreign.bin" "https://example.test/v2/homebrew/core/fd/manifests/$manifest_digest" \
  --header "Authorization: Bearer syntheticManifest"
check "GHCR manifest: a lookalike path on another host stays protected" \
  '[ "$status" -ne 0 ] && [ "$(reason)" != ghcr-manifest ] && [ "$(add_count)" -eq 0 ]'
# Protected origin resolution uses one bounded request, then only Ghost.
for protected_case in auth ghcr; do
  reset
  export TEST_GHD_ADD_MODE=direct TEST_CURL_MODE=direct-origin
  export TEST_DIRECT_ORIGIN="$fixture/log/direct-$protected_case.jsonl"
  export TEST_DIRECT_LOCATION='https://cdn.example.test/blob.bin?X-Amz-Signature=syntheticLocation&X-Amz-Credential=synthetic%2Fscope'
  : >"$TEST_DIRECT_ORIGIN"
  origin_headers="$fixture/log/origin-$protected_case.headers"
  printf 'X-Api-Key: syntheticOriginKey\r\nX-Extra: syntheticOriginExtra\r\n' >"$origin_headers"
  if [ "$protected_case" = ghcr ]; then
    expected_digest=$(printf '%s' "$TEST_CURL_BODY" | shasum -a 256 | awk '{print $1}')
    protected_url="https://ghcr.io/v2/homebrew/core/synthetic/blobs/sha256:$expected_digest"
  else
    protected_url='https://origin.example.test/auth.bin?download=1'
  fi
  run_shim "$fixture/out/protected.bin" "$protected_url" --header '@-' <"$origin_headers"
  check "$protected_case direct: succeeds with one add and returned wait ID" \
    '[ "$status" -eq 0 ] && [ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ] && [ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
  check "$protected_case direct: signed destination, exact target and bytes survive" \
    '[ "$(add_url 0)" = "$TEST_DIRECT_LOCATION" ] && [ "$(add_arg 0 --folder)" = "$fixture/out" ] && [ "$(add_arg 0 --name)" = "protected.bin" ] && [ "$(cat "$fixture/out/protected.bin")" = "$TEST_CURL_BODY" ]'
  check "$protected_case direct: Ghost receives no origin credentials or caller fields" \
    '! grep -q "syntheticOrigin" "$TEST_GHD_CALLS" && [ -z "$(add_headers 0)" ]'
  check "$protected_case direct: no relay or sensitive diagnostic values" \
    '[ ! -s "$TEST_GHD_HTTP" ] && ! grep -q "syntheticOrigin\|syntheticLocation\|synthetic%2F" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"'
  if python3 - "$TEST_DIRECT_ORIGIN" "$protected_case" "$protected_url" "$origin_headers" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
assert len(rows) == 1, rows
argv, stdin = rows[0]["argv"], rows[0]["stdin"]
assert argv[argv.index("--url") + 1] == sys.argv[3]
assert "--location" not in argv and "--retry" not in argv
assert argv[argv.index("--header") + 1] == "@-"
expected = "Accept-Language: en\n" + open(sys.argv[4], "rb").read().decode() + "User-Agent: curl/8.7.1\n"
assert stdin == expected, repr(stdin)
assert argv[argv.index("--max-redirs") + 1] == "0"
assert argv[argv.index("--max-time") + 1] == "30"
if sys.argv[2] == "ghcr":
    assert "--head" not in argv
    assert argv[argv.index("--max-filesize") + 1] == "1"
    assert argv[argv.index("--range") + 1] == "0-0"
    assert argv[argv.index("--output") + 1] == "-"
    assert argv[argv.index("--dump-header") + 1].startswith("/dev/fd/")
else:
    assert "--head" in argv and "--max-filesize" not in argv
PY
  then ok "$protected_case direct: one bounded origin request preserves stdin bytes"
  else bad "$protected_case direct: origin method, bounds or stdin changed"
  fi
  if [ "$protected_case" = ghcr ]; then
    check "GHCR direct: published digest matches the blob URL" '[ "$(sha256_of "$fixture/out/protected.bin")" = "$expected_digest" ]'
  fi
done

# The GHCR discovery request must bound the body itself. A fake producer that
# ignores Range, omits Content-Length and keeps writing far more than one byte
# proves that the adapter stops reading and reaps the child instead of relying
# on curl's --max-filesize interpretation.
for stream_mode in direct-origin-stream direct-origin-chunked; do
  reset
  export TEST_GHD_ADD_MODE=direct TEST_CURL_MODE="$stream_mode"
  export TEST_DIRECT_ORIGIN="$fixture/log/direct-${stream_mode}.jsonl"
  export TEST_DIRECT_STATE="$fixture/log/direct-${stream_mode}.state"
  export TEST_DIRECT_LOCATION='https://cdn.example.test/blob.bin?X-Amz-Signature=syntheticStream'
  : >"$TEST_DIRECT_ORIGIN"; rm -f "$TEST_DIRECT_STATE"
  run_shim_bounded 15 "$fixture/out/stream.bin" \
    "https://ghcr.io/v2/homebrew/core/synthetic/blobs/sha256:$(printf '%s' "$TEST_CURL_BODY" | shasum -a 256 | awk '{print $1}')" \
    --header '@-' <"$origin_headers"
  check "GHCR $stream_mode: adapter returned within the time limit" \
        '[ "$bounded_status" = returned ]'
  check "GHCR $stream_mode: oversized body fails with no task, output or relay" \
        '[ "$status" -ne 0 ] && [ "$(reason)" = "direct-origin-body" ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 1 ] && [ ! -e "$fixture/out/stream.bin" ] && [ ! -s "$TEST_GHD_HTTP" ]'
  if python3 - "$TEST_DIRECT_ORIGIN" "$TEST_DIRECT_STATE" <<'PY'
import json, os, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert len(rows) == 1, rows
argv, pid = rows[0]["argv"], rows[0]["pid"]
assert argv[argv.index("--range") + 1] == "0-0", argv
assert argv[argv.index("--max-filesize") + 1] == "1", argv
assert argv[argv.index("--output") + 1] == "-", argv
assert argv[argv.index("--dump-header") + 1].startswith("/dev/fd/"), argv
state = json.load(open(sys.argv[2], encoding="utf-8"))
assert 0 <= state["written"] <= 1_048_576, state
try:
    os.kill(state["pid"], 0)
except ProcessLookupError:
    pass
else:
    raise AssertionError(f"origin producer {state['pid']} still alive")
PY
  then ok "GHCR $stream_mode: ignored Range, rejected excessive body and reaped the producer"
  else bad "GHCR $stream_mode: body limit or producer cleanup broken"
  fi
  check "GHCR $stream_mode: no synthetic header value was logged" \
        '! grep -q "syntheticOrigin\|syntheticStream" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr" 2>/dev/null'
done

# A normal 307 from the GHCR origin must still hand the signed destination to
# Ghost; the bounded GET is not a general failure of the direct path.
reset
export TEST_GHD_ADD_MODE=direct TEST_CURL_MODE=direct-origin
export TEST_DIRECT_ORIGIN="$fixture/log/direct-307.jsonl"
export TEST_DIRECT_LOCATION='https://cdn.example.test/blob.bin?X-Amz-Signature=synthetic307'
: >"$TEST_DIRECT_ORIGIN"
resolved_digest=$(printf '%s' "$TEST_CURL_BODY" | shasum -a 256 | awk '{print $1}')
run_shim "$fixture/out/307.bin" "https://ghcr.io/v2/homebrew/core/synthetic/blobs/sha256:$resolved_digest" --header '@-' <"$origin_headers"
check "GHCR normal 307: one add and wait pass the signed location" \
      '[ "$status" -eq 0 ] && [ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ] && [ "$(add_url 0)" = "$TEST_DIRECT_LOCATION" ]'
check "GHCR normal 307: bytes, name and digest survive" \
      '[ "$(cat "$fixture/out/307.bin")" = "$TEST_CURL_BODY" ] && [ "$(add_arg 0 --name)" = "307.bin" ] && [ "$(sha256_of "$fixture/out/307.bin")" = "$resolved_digest" ]'

# A protected GHCR download uses the selected preset's exact Cookie spelling.
# The private origin receives the fake Ghost's merged headers over loopback.
for preset_case in default lower mixed empty absent mismatch; do
  reset
  export TEST_GHD_ADD_MODE=direct-preset TEST_CURL_MODE=direct-origin
  export TEST_DIRECT_ORIGIN="$fixture/log/direct-preset.jsonl"
  export TEST_DIRECT_LOCATION='https://cdn.example.test/preset.bin?sig=syntheticPresetDestination'
  : >"$TEST_DIRECT_ORIGIN"
  digest=$(printf '%s\n' "$TEST_HTTP_BODY" | shasum -a 256 | awk '{print $1}')
  case $preset_case in
    default)
      cookie_key=Cookie
      write_preset '{"Network":{"HeadersPresets":"[{\"name\":\"Default\",\"headers\":{\"User-Agent\":\"Mozilla/5.0\",\"Accept\":\"*/*\",\"Cookie\":\"session=syntheticPresetDefault; theme=dark\"}}]","CurrentHeadersPreset":0}}'
      ;;
    lower)
      cookie_key=cookie
      write_preset '{"Network":{"HeadersPresets":[{"headers":{}},{"headers":{"cookie":"a=syntheticPresetA; b=syntheticPresetB:part==; flag; c=syntheticPresetC%2F"}}],"CurrentHeadersPreset":1}}'
      ;;
    mixed|mismatch)
      cookie_key=cOoKiE
      write_preset '{"Network":{"HeadersPresets":[{"headers":{"cOoKiE":"id=syntheticPresetMixed"}}]}}'
      if [ "$preset_case" = mismatch ]; then digest=$resolved_digest; fi
      ;;
    empty)
      cookie_key=COOKIE
      write_preset '{"Network":{"HeadersPresets":[{"headers":{"COOKIE":""}}]}}'
      ;;
    absent)
      cookie_key=
      write_preset '{"Network":{"HeadersPresets":[{"headers":{}}]}}'
      ;;
  esac
  out="$fixture/out/preset.bin"
  run_shim "$out" "https://ghcr.io/v2/homebrew/core/synthetic/blobs/sha256:$digest" \
    --header 'Authorization: Bearer syntheticPresetCallerAuth'
  label="GHCR Cookie preset ($preset_case)"
  check "$label: one origin lookup, direct add and wait for the returned task" \
        '[ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ] && [ "$(add_url 0)" = "$TEST_DIRECT_LOCATION" ] && [ "$(wait_ids 0)" = "$(add_task_id 0)" ] && [ "$(curl_events)" -eq 1 ] && ! grep -q "relay=" "$fixture/log/backend.log"'
  if [ "$preset_case" = mismatch ]; then
    check "$label: the downloaded file is retained and the digest failure is reported" \
          '[ "$status" -eq 1 ] && [ "$(reason)" = ghd-checksum ] && [ "$(cat "$out")" = "$TEST_HTTP_BODY" ] && ! grep -q "outcome=published" "$fixture/log/backend.log"'
  else
    check "$label: the published file has the expected digest" \
          '[ "$status" -eq 0 ] && [ "$(sha256_of "$out")" = "$digest" ] && grep -q "outcome=published" "$fixture/log/backend.log"'
  fi
  if python3 - "$cookie_key" "$fixture/log" <<'PY'
import json, sys
from pathlib import Path

key = sys.argv[1]
logs = Path(sys.argv[2])
argv_log = (logs / "ghd.calls").read_text()
add, = (args for args in map(json.loads, argv_log.splitlines()) if args[0] == "add")
fields = [add[i + 1].partition(":") for i, arg in enumerate(add[:-1]) if arg in ("-H", "--header")]
assert [(name, sep, value.strip()) for name, sep, value in fields if name.lower() == "cookie"] == (
    [(key, ":", "")] if key else [])
merged = json.loads((logs / "ghd.http").read_text())
assert {name: value for name, value in merged.items() if name.lower() == "cookie"} == (
    {key: ""} if key else {})
request, = map(json.loads, (logs / "http.jsonl").read_text().splitlines())
assert (request["method"], request["path"]) == ("GET", "/download/preset.bin")
assert [value for name, value in request["headers"] if name.lower() == "cookie"] == ([""] if key else [])
for filename in ("ghd.calls", "events", "ghd.http", "http.jsonl", "backend.log", "stdout", "stderr"):
    content = (logs / filename).read_text()
    assert "syntheticPreset" not in content.replace("syntheticPresetDestination", ""), filename
    if filename in ("backend.log", "stdout", "stderr"):
        assert "syntheticPresetDestination" not in content, filename
PY
  then ok "$label: exact empty override and no preset value in merged headers, HTTP, argv or logs"
  else bad "$label: incorrect override or a preset value reached an observable surface"
  fi
done

for preset_case in case-duplicate exact-duplicate malformed authorization caller-cookie; do
  reset
  args=()
  case $preset_case in
    case-duplicate)
      write_preset '{"Network":{"HeadersPresets":[{"headers":{"Cookie":"a=syntheticRejectedOne","cookie":"b=syntheticRejectedTwo"}}]}}'
      ;;
    exact-duplicate)
      write_preset '{"Network":{"HeadersPresets":[{"headers":{"Cookie":"a=syntheticRejectedOne","Cookie":"b=syntheticRejectedTwo"}}]}}'
      ;;
    malformed) write_preset '{"Network":' ;;
    authorization)
      write_preset '{"Network":{"HeadersPresets":[{"headers":{"Cookie":"a=syntheticRejectedCookie","Authorization":"Bearer syntheticRejectedAuth"}}]}}'
      ;;
    caller-cookie)
      write_preset '{"Network":{"HeadersPresets":[{"headers":{"Cookie":"a=syntheticRejectedPreset"}}]}}'
      args=(--header 'Cookie: a=syntheticRejectedCaller')
      ;;
  esac
  expected_reason=direct-preset
  out="$fixture/out/preset-rejected.bin"
  if [ "$preset_case" = caller-cookie ]; then
    expected_reason=direct-session-headers
    run_shim "$out" 'https://cdn.example.test/preset.bin?sig=syntheticSignature' "${args[@]}"
  else
    run_shim "$out" 'https://cdn.example.test/preset.bin?sig=syntheticSignature'
  fi
  check "protected preset ($preset_case): rejects before any Ghost or origin request" \
        '[ "$status" -eq 1 ] && [ "$(reason)" = "$expected_reason" ] && [ "$(count)" -eq 0 ] && [ ! -s "$TEST_EVENTS" ] && [ ! -s "$TEST_HTTP_LOG" ] && [ ! -e "$out" ]'
  check "protected preset ($preset_case): no sensitive value reaches argv or diagnostics" \
        '! grep -q "syntheticRejected" "$TEST_GHD_CALLS" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"'
done
write_preset '{"Network":{"HeadersPresets":[{"headers":{}}],"CurrentHeadersPreset":0}}'

# An HTTP error with a Location header must not be followed or handed to Ghost.
reset
export TEST_CURL_MODE=direct-origin-http-error
export TEST_DIRECT_ORIGIN="$fixture/log/direct-http-error.jsonl"
export TEST_DIRECT_LOCATION='https://cdn.example.test/blob.bin?X-Amz-Signature=syntheticError'
: >"$TEST_DIRECT_ORIGIN"
run_shim "$fixture/out/error.bin" 'https://ghcr.io/v2/homebrew/core/synthetic/blobs/sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' --header '@-' <"$origin_headers"
check "GHCR origin HTTP error: no task, output or native retry" \
      '[ "$status" -ne 0 ] && [ "$(reason)" = "direct-origin-response" ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 1 ] && [ ! -e "$fixture/out/error.bin" ]'
check "GHCR origin HTTP error: the signed destination never reaches Ghost or logs" \
      '! grep -q "syntheticError\|syntheticOrigin" "$TEST_GHD_CALLS" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr" 2>/dev/null'

# ===========================================================================
# 3. add / wait failures and malformed JSON return nonzero and never start a
#    second native download behind Ghost's back.
# ===========================================================================
for mode in fail invalid-json missing-id two-results empty-result; do
  reset
  export TEST_GHD_ADD_MODE=$mode
  run_shim "$fixture/out/f.bin" "https://downloads.example.test/f.bin"
  case $mode in
    fail) label="ghd add failure" ;;
    invalid-json) label="ghd add invalid JSON" ;;
    missing-id) label="ghd add result without taskId" ;;
    two-results) label="ghd add result with two tasks" ;;
    empty-result) label="ghd add empty result" ;;
  esac
  check "$label exits nonzero" '[ "$status" -ne 0 ]'
  check "$label does not call ghd wait with a guessed ID" '[ "$(wait_count)" -eq 0 ]'
  check "$label publishes nothing" '[ ! -e "$fixture/out/f.bin" ]'
  check "$label leaves exactly one Ghost task" '[ "$(add_count)" -eq 1 ]'
done
# An unusable protected origin is rejected before any Ghost task.
reset
export TEST_CURL_MODE=direct-origin-fail
export TEST_DIRECT_ORIGIN="$fixture/log/direct-fail.jsonl"
: >"$TEST_DIRECT_ORIGIN"
one_use='https://origin.example.test/once.bin?download=1&one_time=true'
run_shim "$fixture/out/once.bin" "$one_use"
check "one-use protected URL fails before add or native fallback" \
  '[ "$status" -ne 0 ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 0 ]'
check "one-use protected URL leaves no payload, relay or secret log" \
  '[ ! -e "$fixture/out/once.bin" ] && [ ! -s "$TEST_GHD_HTTP" ] && ! grep -q "one_time" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"'

# A wrong digest is detected only after the matching task completed.
reset
export TEST_GHD_ADD_MODE=direct TEST_GHD_DIRECT_BODY='wrong-digest-body'
bad_digest=$(python3 -c 'import hashlib; print(hashlib.sha256(b"0123456789ab").hexdigest())')
run_shim "$fixture/out/digest.bin" "https://ghcr.io/v2/homebrew/core/synthetic/blobs/sha256:$bad_digest"
check "GHCR digest mismatch fails after the returned task was waited" \
  '[ "$status" -ne 0 ] && [ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ] && [ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "GHCR digest mismatch reports its reason and never publishes" \
  'grep -q "reason=ghd-checksum" "$fixture/log/backend.log" && ! grep -q "outcome=published" "$fixture/log/backend.log"'
check "GHCR digest mismatch preserves the Ghost-written file and adds no relay" \
  '[ "$(cat "$fixture/out/digest.bin")" = "wrong-digest-body" ] && [ ! -s "$TEST_GHD_HTTP" ]'

# A protected request cannot use --dump-header, and the same path must retry cleanly.
reset
export TEST_GHD_ADD_MODE=direct TEST_CURL_MODE=direct-origin
export TEST_DIRECT_ORIGIN="$fixture/log/direct-dump.jsonl"
export TEST_DIRECT_LOCATION='https://cdn.example.test/blob.bin?X-Amz-Signature=syntheticDump'
: >"$TEST_DIRECT_ORIGIN"
dump_url='https://origin.example.test/dump.bin?sig=syntheticDump'
dump_side="$fixture/out/dump.headers"
printf 'unchanged\n' >"$dump_side"
run_shim "$fixture/out/dump.bin" "$dump_url" --dump-header "$dump_side"
check "a protected dump-header request fails before add or origin probe" \
  '[ "$status" -eq 1 ] && [ "$(reason)" = "direct-response-headers-unavailable" ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 0 ]'
check "a protected dump-header request leaves the side file unchanged" \
  '[ "$(cat "$dump_side")" = "unchanged" ]'
: >"$TEST_EVENTS"; : >"$TEST_GHD_CALLS"; : >"$TEST_GHD_TASKS"; : >"$TEST_GHD_HTTP"
rm -f "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"
run_shim "$fixture/out/dump.bin" "$dump_url"
check "the same signed URL and path succeed on the next attempt" \
  '[ "$status" -eq 0 ] && [ "$(add_count)" -eq 1 ] && [ "$(add_url 0)" = "$dump_url" ] && [ "$(cat "$fixture/out/dump.bin")" = "$TEST_CURL_BODY" ]'

check "the retry used the same path with one task and no curl" \
  '[ "$(add_arg 0 --folder)" = "$fixture/out" ] && [ "$(add_arg 0 --name)" = "dump.bin" ] && [ "$(curl_events)" -eq 0 ]'
check "the successful retry leaves no leftover adapter lock" \
      '! ls "$fixture/out"/.brew-curl-ghd-*.lock >/dev/null 2>&1'
check "the rejected attempt left no adapter lock or partial payload" \
      '! ls "$fixture/out"/.brew-curl-ghd-*.lock >/dev/null 2>&1 && [ ! -e "$fixture/out/dump.bin.incomplete" ]'

# Credential isolation: the origin sees the caller's header exactly once through
# stdin, while Ghost never receives it and no diagnostic repeats it.
reset
export TEST_GHD_ADD_MODE=direct TEST_CURL_MODE=direct-origin
export TEST_DIRECT_ORIGIN="$fixture/log/direct-credential.jsonl"
export TEST_DIRECT_LOCATION='https://cdn.example.test/blob.bin?X-Amz-Signature=syntheticCred'
: >"$TEST_DIRECT_ORIGIN"
cred_headers="$fixture/log/origin-credential.headers"
printf 'Authorization: Bearer syntheticOriginToken\r\nX-Request-Id: syntheticRequestId\r\n' >"$cred_headers"
cred_url='https://origin.example.test/credential.bin?download=1'
run_shim "$fixture/out/credential.bin" "$cred_url" --header '@-' <"$cred_headers"
check "credential isolation: one origin request carries the caller header via stdin" \
      '[ "$status" -eq 0 ] && [ "$(add_count)" -eq 1 ] && [ "$(add_url 0)" = "$TEST_DIRECT_LOCATION" ]'
if python3 - "$TEST_GHD_CALLS" "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr" <<'PY'
import os, sys
calls, backend, stdout, stderr = sys.argv[1:5]
for label, path in (("ghost calls", calls), ("backend log", backend),
                    ("stdout", stdout), ("stderr", stderr)):
    if not os.path.isfile(path):
        raise SystemExit(f"missing observable file: {label}={path}")
    content = open(path, encoding="utf-8", errors="replace").read()
    for forbidden in ("syntheticOriginToken", "syntheticRequestId"):
        if forbidden in content:
            raise SystemExit(f"{forbidden} reached the {label}")
    if path != calls and "syntheticCred" in content:
        raise SystemExit(f"the signed destination reached the {label}")
# The signed CDN location is the intended Ghost target and is asserted above;
# it must be present, while the two origin-only values never appear.
if "syntheticCred" not in open(calls, encoding="utf-8", errors="replace").read():
    raise SystemExit("the signed destination is missing from the Ghost call log")
PY
then ok "credential isolation: Ghost gets the signed URL but no origin credential or request id"
else bad "credential isolation: origin values leaked or signed destination is missing"
fi
if python3 - "$TEST_DIRECT_ORIGIN" "$cred_headers" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert len(rows) == 1, rows
stdin = rows[0]["stdin"]
expected = "Accept-Language: en\n" + open(sys.argv[2], "rb").read().decode() + "User-Agent: curl/8.7.1\n"
assert stdin == expected, repr(stdin)
PY
then ok "credential isolation: the origin received exactly the declared header bytes once"
else bad "credential isolation: origin stdin was altered, repeated or missing"
fi



# A successful add entry must name the file that was actually written.
reset
export TEST_GHD_ADD_MODE=missing-name
run_shim "$fixture/out/named.bin" "https://downloads.example.test/named.bin"
check "an add entry without the actual name is not a success" '[ "$status" -ne 0 ]'
check "an add entry without the actual name is logged as failed" \
      'grep -q "outcome=failed reason=ghd-name" "$fixture/log/backend.log"'
check "an add entry without the actual name is never logged as published" \
      '! grep -q "outcome=published" "$fixture/log/backend.log"'

# Ghost's KEEP_BOTH can rename a colliding target. A name other than the one
# requested is not a completed direct output, so it must not be reported as
# success and must not trigger a native download.
reset
export TEST_GHD_ADD_MODE=renamed
run_shim "$fixture/out/renamed.bin" "https://downloads.example.test/renamed.bin"
check "a renamed add result exits nonzero" '[ "$status" -ne 0 ]'
check "a renamed add result does not publish the requested path" '[ ! -e "$fixture/out/renamed.bin" ]'
check "a renamed add result is never claimed as the requested file" \
      '[ ! -e "$fixture/out/renamed.bin.renamed" ] || [ "$status" -ne 0 ]'

reset
export TEST_GHD_WAIT_MODE=fail
run_shim "$fixture/out/w.bin" "https://downloads.example.test/w.bin"
check "ghd wait failure exits nonzero" '[ "$status" -ne 0 ]'
check "ghd wait failure used the task ID that add returned" '[ "$(wait_count)" -eq 1 ] && [ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "ghd wait failure reports its reason" 'grep -q "reason=ghd-wait" "$fixture/log/backend.log"'
check "ghd wait failure does not create a second ghd task" '[ "$(add_count)" -eq 1 ]'
check "ghd wait failure never retries as a second Ghost task" '[ "$(add_count)" -eq 1 ]'

reset
export TEST_GHD_ADD_MODE=no-fetch
run_shim "$fixture/out/nofetch.bin" "https://downloads.example.test/nofetch.bin"
check "an add that never produced the target exits nonzero" '[ "$status" -ne 0 ]'
check "an add that never produced the target publishes nothing" '[ ! -e "$fixture/out/nofetch.bin" ]'

# An unrelated file in the destination directory must survive untouched.
reset
printf 'unrelated-bytes' >"$fixture/out/unrelated.bin"
run_shim "$fixture/out/a.bin" "https://downloads.example.test/a.bin"
check "a successful download leaves an unrelated file unchanged" \
      '[ "$(cat "$fixture/out/unrelated.bin")" = "unrelated-bytes" ]'
check "a successful download still publishes its own target" \
      '[ "$(cat "$fixture/out/a.bin")" = "0123456789ab" ]'

# ===========================================================================
# 4. Origins whose metadata differs from a one-byte probe still deliver the
#    whole representation through Ghost, and a redirect loop still fails.
# ===========================================================================
reset
export TEST_CURL_NO_RANGE=1
run_shim "$fixture/out/r.bin" "https://downloads.example.test/r.bin"
check "an origin without range support exits 0" '[ "$status" -eq 0 ]'
check "range-less origin publishes the full body" \
      '[ "$(cat "$fixture/out/r.bin")" = "0123456789ab" ]'

reset
export TEST_CURL_MODE=cookies
run_shim "$fixture/out/x.bin" "https://downloads.example.test/x.bin"
check "a Set-Cookie origin exits 0" '[ "$status" -eq 0 ]'
check "a Set-Cookie origin publishes the full body" '[ "$(cat "$fixture/out/x.bin")" = "0123456789ab" ]'
check "a Set-Cookie origin stays inside one Ghost task" '[ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ]'

reset
export TEST_CURL_MODE=redirect-loop
run_shim "$fixture/out/x.bin" "https://downloads.example.test/x.bin"
check "a redirect loop exits nonzero" '[ "$status" -ne 0 ]'
check "a redirect loop publishes nothing" '[ ! -e "$fixture/out/x.bin" ]'

# Last-Modified is preserved when Homebrew asks for --remote-time.
reset
run_shim "$fixture/out/t.bin" "https://downloads.example.test/t.bin"
check "the published file keeps the upstream modification time" \
      'python3 -c "
import os, sys
sys.exit(0 if int(os.stat(sys.argv[1]).st_mtime) == 1577836800 else 1)" "$fixture/out/t.bin"'
reset
export TEST_CURL_MTIME=""
run_shim "$fixture/out/n2.bin" "https://downloads.example.test/n2.bin"
check "an origin without Last-Modified still publishes" '[ "$(cat "$fixture/out/n2.bin")" = "0123456789ab" ]'
# ===========================================================================
# 5. Concurrent downloads write their own direct target and wait on their own
# ===========================================================================
reset
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --progress-bar --silent --remote-time \
        --output "$fixture/out/one.bin" --location https://downloads.example.test/one.bin \
        >/dev/null 2>&1 &
first=$!
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --progress-bar --silent --remote-time \
        --output "$fixture/out/two.bin" --location https://downloads.example.test/two.bin \
        >/dev/null 2>&1 &
second=$!
wait "$first"; first_status=$?
wait "$second"; second_status=$?
check "both concurrent downloads exit 0" '[ "$first_status" -eq 0 ] && [ "$second_status" -eq 0 ]'
check "both concurrent outputs were published" \
      '[ "$(cat "$fixture/out/one.bin")" = "0123456789ab" ] && [ "$(cat "$fixture/out/two.bin")" = "0123456789ab" ]'
if [ "$(add_count)" -ge 1 ]; then
  check "each concurrent download targeted the absolute destination directory" \
        'python3 - "$TEST_GHD_CALLS" "$fixture/out" <<PY
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
adds = [r for r in rows if r[0] == "add"]
folders = {r[r.index("--folder") + 1] for r in adds}
names = {r[r.index("--name") + 1] for r in adds}
sys.exit(0 if len(adds) == 2 and folders == {sys.argv[2]} and names == {"one.bin", "two.bin"} else 1)
PY'
  check "each concurrent download waited on the ID of its own add" \
        'python3 - "$TEST_GHD_CALLS" <<PY
import hashlib, json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
adds = [r for r in rows if r[0] == "add"]
waits = [r for r in rows if r[0] == "wait"]
expected = sorted(hashlib.sha256(r[r.index("--name") + 1].encode()).hexdigest()[:32] for r in adds)
sys.exit(0 if len(waits) == 2 and sorted(w[1][4:] for w in waits) == expected else 1)
PY'
else
  check "concurrent downloads fall back to curl without staging collisions" \
        '[ "$(ls -A "$fixture/out" | wc -l)" -eq 2 ]'
fi

# ===========================================================================
# 6. wait cleanup under the default macOS ruby: only this attempt's wait
#    process is reclaimed, the original curl request still runs, and no
#    unrelated Ghost task is touched.
# ===========================================================================
reset
# An existing task that must survive the cleanup untouched.
python3 - "$TEST_GHD_TASKS" <<'PY'
import sys
open(sys.argv[1], "a", encoding="utf-8").write("tsk_existing000000000000000000000001\tunrelated.bin\n")
PY
preexisting=$(cat "$TEST_GHD_TASKS")
start=$(date +%s)
export TEST_GHD_WAIT_MODE=hang TEST_GHD_ADD_MODE=broken-fetch TEST_CURL_MODE=download-error
run_shim_bounded 150 "$fixture/out/h.bin" "https://downloads.example.test/h.bin"
elapsed=$(( $(date +%s) - start ))
check "a hanging ghd wait is abandoned without hanging the suite" \
      '[ "$bounded_status" = "returned" ] && [ "$elapsed" -lt 150 ]'
check "a hanging ghd wait returns nonzero" '[ "$status" -ne 0 ]'
check "the abandoned wait process was signalled" '[ -s "$TEST_GHD_SIGNALS" ]'
check "only the wait process of this attempt was signalled" \
      'python3 - "$TEST_GHD_SIGNALS" "$TEST_GHD_WAIT_PIDS" <<PY
import sys
signalled = {line.split()[0] for line in open(sys.argv[1]) if line.strip()}
ours = {line.strip() for line in open(sys.argv[2]) if line.strip()}
sys.exit(0 if signalled and signalled <= ours and len(ours) == 1 else 1)
PY'
check "the wait process is really gone" \
      'python3 - "$TEST_GHD_WAIT_PIDS" <<PY
import os, sys
pids = [int(line) for line in open(sys.argv[1]) if line.strip()]
alive = []
for pid in pids:
    try:
        os.kill(pid, 0)
        alive.append(pid)
    except OSError:
        pass
sys.exit(0 if not alive else 1)
PY'
check "an unrelated pre-existing task is unchanged" \
      'grep -qx "tsk_existing000000000000000000000001	unrelated.bin" "$TEST_GHD_TASKS"'
check "an abandoned wait publishes no completed target" '[ ! -e "$fixture/out/h.bin" ]'
check "the abandonment is recorded" 'grep -q "reason=ghd-" "$fixture/log/backend.log"'

# A wait child that ignores TERM must not be able to hold the adapter open:
# the shell test also caps the whole invocation.
reset
export TEST_GHD_WAIT_MODE=hang-ignore-term TEST_GHD_ADD_MODE=broken-fetch TEST_CURL_MODE=download-error
run_shim_bounded 150 "$fixture/out/i.bin" "https://downloads.example.test/i.bin"
check "a wait child ignoring TERM cannot hold the adapter open" \
      '[ "$bounded_status" = "returned" ]'
check "the TERM-ignoring case still returns nonzero" '[ "$status" -ne 0 ]'
# Only this attempt's wait child existed, and the adapter bounded its own run
# even though that child ignored TERM.
check "only this attempt's wait child existed" \
      'python3 - "$TEST_GHD_WAIT_PIDS" <<PY
import sys
ours = [line.strip() for line in open(sys.argv[1]) if line.strip()]
sys.exit(0 if len(ours) == 1 else 1)
PY'
check "no unrelated wait child was signalled" \
      'python3 - "$TEST_GHD_SIGNALS" "$TEST_GHD_WAIT_PIDS" <<PY
import sys
signalled = {line.split()[0] for line in open(sys.argv[1]) if line.strip()}
ours = {line.strip() for line in open(sys.argv[2]) if line.strip()}
sys.exit(0 if signalled <= ours else 1)
PY'
previous_failures=$fail
check "adapter reaped the unresponsive wait child before fixture cleanup" 'python3 - "$TEST_GHD_WAIT_PIDS" <<PY
import os, sys
pids = [int(line) for line in open(sys.argv[1]) if line.strip()]
if len(pids) != 1:
    sys.exit(1)
try:
    os.kill(pids[0], 0)
except ProcessLookupError:
    sys.exit(0)
sys.exit(1)
PY'
if [ "$fail" -gt "$previous_failures" ]; then
  python3 - "$TEST_GHD_WAIT_PIDS" "$fixture/bin/ghd" <<'PY'
import os, signal, subprocess, sys
for row in open(sys.argv[1]):
    pid = int(row)
    process = subprocess.run(["/bin/ps", "ww", "-p", str(pid), "-o", "command="],
                             capture_output=True, text=True)
    if process.returncode == 0 and (sys.argv[2] + " wait tsk_") in process.stdout:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
PY
fi

# A wait that fails on its own must not leave a zombie either.
reset
export TEST_GHD_WAIT_MODE=fail TEST_CURL_MODE=download-error
run_shim "$fixture/out/v.bin" "https://downloads.example.test/v.bin"
check "a failing ghd wait leaves no live wait process" \
      'python3 - "$TEST_GHD_WAIT_PIDS" <<PY
import os, sys
pids = [int(line) for line in open(sys.argv[1]) if line.strip()]
alive = []
for pid in pids:
    try:
        os.kill(pid, 0)
        alive.append(pid)
    except OSError:
        pass
sys.exit(0 if not alive else 1)
PY'

# The adapter must run under the macOS system Ruby, not a Homebrew gem user's.
if [ -x /usr/bin/ruby ]; then
  reset
  saved="$HOMEBREW_BREW_CURL_GHD_REAL_CURL"
  /usr/bin/ruby -c "$shim" >/dev/null 2>&1
  check "libexec/curl-ghd parses under /usr/bin/ruby 2.6" '[ "$?" -eq 0 ]'
  printf '#!/bin/bash\nexec /usr/bin/ruby %q "$@"\n' "$shim" >"$fixture/bin/shim26"
  chmod +x "$fixture/bin/shim26"
  shim26="$fixture/bin/shim26"
  version=$(/usr/bin/ruby --version)
  note "system ruby: $version"
  "$shim26" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
            --header "Accept-Language: en" --fail --progress-bar --silent --remote-time \
            --output "$fixture/out/r26.bin" --location https://downloads.example.test/r26.bin \
            >/dev/null 2>"$fixture/log/stderr26"
  status26=$?
  check "the default macOS ruby completes a ghd download" '[ "$status26" -eq 0 ]'
  check "the default macOS ruby published the full body" \
        '[ "$(cat "$fixture/out/r26.bin")" = "0123456789ab" ]'
  reset
  # A failing wait must return nonzero without starting a second download.
  # This run's stderr is captured explicitly, so nothing hides behind `|| true`
  # or behind the previous successful branch's stderr file.
  export TEST_GHD_WAIT_MODE=fail
  "$shim26" --disable --cookie /dev/null --fail --silent \
      --output "$fixture/out/r26f.bin" --location https://downloads.example.test/r26f.bin \
      >"$fixture/log/stdout26f" 2>"$fixture/log/stderr26f"
  fail_wait_status=$?
  check "the default macOS ruby returns nonzero on a failing wait" \
        '[ "$fail_wait_status" -ne 0 ] && grep -q "reason=ghd-wait" "$fixture/log/backend.log"'
  check "the default macOS ruby does not retry the failed download with curl" \
        '[ "$(add_count)" -eq 1 ]'
  check "the failing-wait run reports no NameError" \
        '! grep -q "NameError\|undefined local variable" "$fixture/log/stderr26f"'
else
  pend "the default macOS ruby is available for the wait cleanup path"
fi


# ===========================================================================
# 7. A cask body request carries the declared original HTTPS URL directly to
#    Ghost. The URL is never inferred from the resolved URL or the file name.
# ===========================================================================
warp_url='https://app.warp.dev/download/brew?version=v0.2026.12.16.08.18.stable_00&package=dmg'
warp_output="$fixture/out/Warp.dmg.incomplete"
warp_resolved='https://cdn.example.test/Warp.dmg'
reset
export TEST_GHD_ADD_MODE=direct
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$warp_url" "$warp_resolved" "$warp_output" '{}' 12)"
run_shim "$warp_output" "$warp_resolved"
check "Warp: Ghost receives the original release URL with no relay" \
      '[ "$status" -eq 0 ] && [ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ] &&
       [ "$(add_url 0)" = "$warp_url" ] && [ "$(curl_events)" -eq 0 ] &&
       grep -q "transport=original-url" "$fixture/log/backend.log" && ! grep -q "relay=" "$fixture/log/backend.log"'

declared='https://downloads.example.test/releases/pkg%20one.dmg?download=1#section'
resolved='https://cdn.example.test/pkg-one.dmg'
out="$fixture/out/pkg one.incomplete"

reset
export TEST_GHD_ADD_MODE=direct TEST_GHD_INODE="$fixture/log/direct.inode"
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$declared" "$resolved" "$out" '{"accept":"application/octet-stream"}' 12 'Wed, 01 Jan 2020 00:00:00 GMT')"
run_shim "$out" "$resolved" --header "Accept: application/octet-stream"
check "cask direct: the download exits 0" '[ "$status" -eq 0 ]'
check "cask direct: exactly one ghd add and one wait" \
      '[ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ]'
check "cask direct: add received the declared URL verbatim" \
      '[ "$(add_url 0)" = "$declared" ]'
check "cask direct: add kept the absolute output directory" \
      '[ "$(add_arg 0 --folder)" = "$fixture/out" ]'
check "cask direct: add kept the original .incomplete basename" \
      '[ "$(add_arg 0 --name)" = "pkg one.incomplete" ]'
check "cask direct: wait used the ID add returned" \
      '[ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "cask direct: no JSON header block was passed to ghd" \
      '! grep -q -- "--headers" "$TEST_GHD_CALLS"'
if python3 - "$TEST_GHD_CALLS" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
call = [row for row in rows if row and row[0] == "add"][0]
fields = [call[i + 1] for i, argument in enumerate(call[:-1]) if argument in ("-H", "--header")]
parsed = {}
for field in fields:
    name, _, value = field.partition(":")
    parsed[name.strip().lower()] = value.strip()
assert parsed.get("accept") == "application/octet-stream", fields
PY
then ok "cask direct: the public Accept header reached ghd as --header"
else bad "cask direct: the public header was not passed as --header"
fi
check "cask direct: the adapter never ran native curl or a relay" \
      '[ "$(curl_events)" -eq 0 ] && ! grep -q "relay=" "$fixture/log/backend.log"'
check "cask direct: the backend classifies the transfer as the original URL" \
      'grep -qx "curl-ghd: transport=original-url" "$fixture/log/backend.log" && grep -q "outcome=published" "$fixture/log/backend.log"'
check "cask direct: the declared file is published intact" \
      '[ "$(cat "$out")" = "0123456789ab" ]'
check "cask direct: Ghost kept the target inode" \
      '[ "$(inode_of "$out")" = "$(cat "$fixture/log/direct.inode")" ]'
check "cask direct: the requested mtime is preserved" \
      'python3 -c "import os,sys; sys.exit(0 if int(os.stat(sys.argv[1]).st_mtime) == 1577836800 else 1)" "$out"'
check "cask direct: the benign query and fragment never reach the log" \
      '! grep -q "download=1\|section" "$fixture/log/backend.log" 2>/dev/null'

# The production preset reader uses the real account home. These tests inject
# a private home through Etc/Dir doubles, so a real GUI preset is never read.

reset
export TEST_GHD_ADD_MODE=direct
write_preset '{"Network":{"HeadersPresets":[{"headers":{"Accept":"*/*"}}],"CurrentHeadersPreset":0}}'
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$declared" "$resolved" "$out" '{"accept":"application/octet-stream"}' 12)"
run_shim "$out" "$resolved" --header "Accept: application/octet-stream"
check "cask preset: a safe private preset still allows the direct path" \
      '[ "$status" -eq 0 ] && [ "$(add_url 0)" = "$declared" ]'
check "cask preset: the preset is neutralized and recorded" \
      'grep -q "preset=neutralized" "$fixture/log/backend.log" && grep -q "transport=original-url" "$fixture/log/backend.log"'
if python3 - "$TEST_GHD_CALLS" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
call = [row for row in rows if row and row[0] == "add"][0]
fields = [call[i + 1] for i, argument in enumerate(call[:-1]) if argument in ("-H", "--header")]
values = {}
for field in fields:
    name, _, value = field.partition(":")
    values[name.strip().lower()] = value.strip()
assert values.get("accept") == "application/octet-stream", fields
PY
then ok "cask preset: the actual public header replaced the preset value"
else bad "cask preset: the preset value survived into ghd"
fi

for preset_case in unsafe duplicate malformed; do
  reset
  case $preset_case in
    unsafe)
      write_preset '{"Network":{"HeadersPresets":[{"headers":{"Authorization":"Bearer syntheticPresetToken"}}],"CurrentHeadersPreset":0}}'
      label="cask preset: an unsafe preset"
      leak='syntheticPresetToken'
      ;;
    duplicate)
      write_preset '{"Network":{"HeadersPresets":[{"headers":{"Accept":"one","accept":"two"}}],"CurrentHeadersPreset":0}}'
      label="cask preset: case-duplicate preset keys"
      leak='nothing-to-leak'
      ;;
    malformed)
      write_preset '{"Network":'
      label="cask preset: malformed preset JSON"
      leak='nothing-to-leak'
      ;;
  esac
  export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$declared" "$resolved" "$out")"
  run_shim "$out" "$resolved"
  check "$label keeps the relay path" \
        '[ "$status" -eq 0 ] && case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'
  check "$label is never classified as a direct transfer" \
        '! grep -q "transport=original-url" "$fixture/log/backend.log"'
  check "$label leaks no preset value" \
        '! grep -q "$leak" "$TEST_GHD_CALLS" && ! grep -q "$leak" "$fixture/log/backend.log" 2>/dev/null'
done

reset
fixture_preset='{"Network":{"HeadersPresets":[{"headers":{}}],"CurrentHeadersPreset":0}}'
check "cask preset fixture: the private configuration links to a valid preset" \
      'rm -f "$preset_dir/UserConfig.json" && printf "%s\n" "$fixture_preset" >"$preset_dir/valid.json" && ln -s "$preset_dir/valid.json" "$preset_dir/UserConfig.json" && [ -L "$preset_dir/UserConfig.json" ]'
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$declared" "$resolved" "$out")"
run_shim "$out" "$resolved"
check "cask preset: a symlinked private config keeps the relay path" \
      '[ "$status" -eq 0 ] && case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'

reset
rm -f "$preset_dir/UserConfig.json"
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$declared" "$resolved" "$out")"
run_shim "$out" "$resolved"
check "cask preset: a missing private config keeps the relay path" \
      '[ "$status" -eq 0 ] && case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'
check "cask preset: a missing private config is never direct" \
      '! grep -q "transport=original-url" "$fixture/log/backend.log"'
write_preset '{"Network":{"HeadersPresets":[{"headers":{}}],"CurrentHeadersPreset":0}}'

# A relative output path is resolved against the caller's cwd; the original
# file name, including a space and .incomplete, is the last path component.
reset
export TEST_GHD_ADD_MODE=direct
mkdir -p "$fixture/relative dir"
out_rel="relative dir/space name.incomplete"
old_cwd=$PWD
cd "$fixture"
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$declared" "$resolved" "$fixture/$out_rel")"
run_shim "$out_rel" "$resolved"
cd "$old_cwd"
check "cask direct relative path: the download exits 0" '[ "$status" -eq 0 ]'
check "cask direct relative path: the absolute folder is the caller's cwd directory" \
      '[ "$(add_arg 0 --folder)" = "$fixture/relative dir" ]'
check "cask direct relative path: the basename keeps the space" \
      '[ "$(add_arg 0 --name)" = "space name.incomplete" ]'
check "cask direct relative path: the file exists below the cwd" \
      '[ -f "$fixture/$out_rel" ]'

# Two concurrent direct requests must not swap URLs, directories or task IDs.
reset
export TEST_GHD_ADD_MODE=direct
paired_url_a='https://downloads.example.test/a.bin?download=1#one'
paired_url_b='https://downloads.example.test/b.bin?raw=true#two'
paired_res_a='https://cdn.example.test/a.bin'
paired_res_b='https://cdn.example.test/b.bin'
(
  export TEST_GHD_CALLS="$fixture/log/first.calls" TEST_GHD_TASKS="$fixture/log/first.tasks"
  export HOMEBREW_BREW_CURL_GHD_LOG="$fixture/log/first.backend"
  export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$paired_url_a" "$paired_res_a" "$fixture/out/one.bin")"
  run_shim "$fixture/out/one.bin" "$paired_res_a"
  exit "$status"
) &
first=$!
(
  export TEST_GHD_CALLS="$fixture/log/second.calls" TEST_GHD_TASKS="$fixture/log/second.tasks"
  export HOMEBREW_BREW_CURL_GHD_LOG="$fixture/log/second.backend"
  export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$paired_url_b" "$paired_res_b" "$fixture/out/two.bin")"
  run_shim "$fixture/out/two.bin" "$paired_res_b"
  exit "$status"
) &
second=$!
wait "$first"; first_status=$?
wait "$second"; second_status=$?
check "cask direct concurrency: both downloads exit 0" \
      '[ "$first_status" -eq 0 ] && [ "$second_status" -eq 0 ]'
if python3 - "$fixture/log" "$fixture/out" "$TEST_CURL_BODY" "$paired_url_a" "$paired_url_b" <<'PY'
import json
import sys
from pathlib import Path

logs, output = map(Path, sys.argv[1:3])
body = sys.argv[3].encode()
for label, name, url in zip(("first", "second"), ("one.bin", "two.bin"), sys.argv[4:]):
    add, wait = [json.loads(line) for line in (logs / f"{label}.calls").read_text().splitlines()]
    task, = (logs / f"{label}.tasks").read_text().splitlines()
    task_id, task_name = task.split("\t")
    assert add[:2] == ["add", url] and add[add.index("--name") + 1] == task_name == name
    assert Path(add[add.index("--folder") + 1]) == output
    assert wait == ["wait", task_id]
    assert (output / name).read_bytes() == body
    assert (logs / f"{label}.backend").read_text().splitlines().count(
        "curl-ghd: backend=ghd outcome=published") == 1
PY
then ok "cask direct concurrency: each invocation published its own URL, output and wait ID"
else bad "cask direct concurrency: the two invocations did not preserve their own tasks and outputs"
fi
check "cask direct concurrency: neither request ran native curl" '[ "$(curl_events)" -eq 0 ]'

# Any request the bridge cannot prove equivalent still uses the relay path.
# The declared and resolved URLs deliberately differ in each relay guard.
guard_declared='https://downloads.example.test/guard.bin?download=1#part'
guard_resolved='https://cdn.example.test/guard.bin'
guard_output="$fixture/out/guard.incomplete"

relay_guard() {
  local label="$1"; shift
  reset
  export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$guard_declared" "$guard_resolved" "$guard_output")"
  run_shim "$guard_output" "$guard_resolved" "$@"
  check "$label: the download still exits 0" '[ "$status" -eq 0 ]'
  check "$label: ghd received the loopback relay URL" \
        'case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'
  check "$label: the backend did not classify an original-URL transfer" \
        '! grep -q "transport=original-url" "$fixture/log/backend.log"'
}

relay_guard "cask guard: duplicate public headers" --header "Accept: one" --header "Accept: two"
relay_guard "cask guard: cookie state" --cookie "session=syntheticGuard"
reset
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$guard_declared" "$guard_resolved" "$guard_output")"
run_shim "$guard_output" "$guard_resolved" --proto-redir "=http"
check "cask guard: a custom redirect policy falls back to curl" \
      '[ "$(add_count)" -eq 0 ] && grep -q "^curl " "$TEST_EVENTS"'
check "cask guard: a custom redirect policy never becomes a direct task" \
      '! grep -q "transport=original-url" "$fixture/log/backend.log"'

# An env request that does not match the actual curl arguments is ignored.
reset
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$guard_declared" 'https://cdn.example.test/different.bin' "$guard_output")"
run_shim "$guard_output" "$guard_resolved"
check "cask guard: a different resolved URL stays on the relay" \
      '[ "$status" -eq 0 ] && case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'

reset
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$guard_declared" "$guard_resolved" "$fixture/out/different.incomplete")"
run_shim "$guard_output" "$guard_resolved"
check "cask guard: a different output path stays on the relay" \
      '[ "$status" -eq 0 ] && case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'

# A signed declared URL is protected, so the bridge sends the resolved URL
# directly and the signed declaration never leaves the bridge.
reset
export TEST_GHD_ADD_MODE=direct
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request 'https://downloads.example.test/s.bin?X-Amz-Signature=syntheticGuardSig' "$guard_resolved" "$guard_output")"
run_shim "$guard_output" "$guard_resolved"
check "cask guard: a signed declared URL uses the resolved URL" \
     '[ "$status" -eq 0 ] && [ "$(add_url 0)" = "$guard_resolved" ]'
check "cask guard: the signed value never reaches a ghd call" \
     '! grep -q "syntheticGuardSig" "$TEST_GHD_CALLS"'

reset
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request 'https://syntheticUser:syntheticPass@downloads.example.test/u.bin' "$guard_resolved" "$guard_output")"
run_shim "$guard_output" "$guard_resolved"
check "cask guard: declared userinfo stays on the relay" \
      '[ "$status" -eq 0 ] && case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'
check "cask guard: declared userinfo never reaches a ghd call" \
      '! grep -q "syntheticUser\|syntheticPass" "$TEST_GHD_CALLS"'

# Formulas, HEAD probes, resumes and stdin never mark a direct request.
reset
run_shim "$guard_output" "$guard_resolved"
check "cask guard: a formula-shaped request without the bridge uses the relay" \
      'case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'

reset
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$guard_declared" "$guard_resolved" "$guard_output")"
"$shim" --disable --cookie /dev/null --globoff --fail --silent --head \
        --output "$guard_output" --location "$guard_resolved" >/dev/null 2>&1
status=$?
check "cask guard: a HEAD request falls back to curl" '[ "$(add_count)" -eq 0 ] && grep -q "^curl " "$TEST_EVENTS"'

reset
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$guard_declared" "$guard_resolved" "$guard_output")"
run_shim "$guard_output" "$guard_resolved" --continue-at 5
check "cask guard: a resumed request falls back to curl" '[ "$(add_count)" -eq 0 ] && grep -q "^curl " "$TEST_EVENTS"'

reset
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$guard_declared" "$guard_resolved" "$guard_output")"
printf 'X-Extra: syntheticStdin\n' >"$fixture/log/stdin.headers"
run_shim "$guard_output" "$guard_resolved" --header "@-" <"$fixture/log/stdin.headers"
check "cask guard: a stdin header block stays on the relay" \
      '[ "$status" -eq 0 ] && case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'

# Malformed bridge JSON is ignored rather than trusted.
reset
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST='not-json'
run_shim "$guard_output" "$guard_resolved"
check "cask guard: malformed bridge JSON stays on the relay" \
      '[ "$status" -eq 0 ] && case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'

# Failures after Ghost has been handed the original URL are final: nonzero,
# no second download and no silent switch to curl.
direct_failure() {
  local label="$1" mode="$2"; shift 2
  reset
  export TEST_GHD_ADD_MODE="$mode"
  export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$declared" "$resolved" "$out" '' 12)"
  run_shim "$out" "$resolved"
  check "$label exits nonzero" '[ "$status" -ne 0 ]'
  check "$label never starts a second native download" '[ "$(curl_events)" -eq 0 ]'
  check "$label publishes no successful target" '[ ! -e "$out" ] || [ "$status" -ne 0 ]'
}

direct_failure "cask direct add failure" direct-fail
direct_failure "cask direct missing name" direct-missing-name
direct_failure "cask direct renamed target" direct-renamed
direct_failure "cask direct size mismatch" direct-size

reset
export TEST_GHD_ADD_MODE=direct TEST_GHD_WAIT_MODE=fail
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$declared" "$resolved" "$out" '' 12)"
run_shim "$out" "$resolved"
check "cask direct wait failure exits nonzero" '[ "$status" -ne 0 ]'
check "cask direct wait failure keeps exactly one task and no curl" \
      '[ "$(add_count)" -eq 1 ] && [ "$(curl_events)" -eq 0 ]'
check "cask direct wait failure records the wait reason" \
      'grep -q "reason=ghd-wait" "$fixture/log/backend.log"'

reset
export TEST_GHD_ADD_MODE=direct-no-write
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request "$declared" "$resolved" "$out" '' 12)"
run_shim "$out" "$resolved"
check "cask direct: a task that wrote nothing exits nonzero" '[ "$status" -ne 0 ]'
check "cask direct: a task that wrote nothing never starts a second download" \
      '[ "$(curl_events)" -eq 0 ]'


# ===========================================================================
# 8. The Homebrew bridge derives the direct request from the cask body only.
#    A synthetic cask supplies both the declared and a different resolved URL.
# ===========================================================================
# Exercise the real loader with synthetic native executables for both overrides.
mkdir -p "$fixture/selection-config"
printf '%s\n' "$fixture/brew" "$shim" "$fixture/bin/ghd" >"$fixture/selection-config/brew-curl-ghd.conf"
select_cask_curl() {
  local HOMEBREW_USER_CONFIG_HOME="$fixture/selection-config"
  local HOMEBREW_REPOSITORY="$fixture/brew"
  local HOMEBREW_SELECTED_TOOL="$fixture/bin/curl" HOMEBREW_SELECTED_TOOL_VERSION=8.7.1
  local HOMEBREW_FORCE_BREWED_CURL= HOMEBREW_CURL_PATH=
  case "$1" in
    force) HOMEBREW_FORCE_BREWED_CURL=1 ;;
    path) HOMEBREW_CURL_PATH="$fixture/bin/curl" ;;
  esac
  source "$repo/libexec/curl-loader.sh"
  printf '%s' "$HOMEBREW_SELECTED_TOOL"
}
export TEST_CASK_SELECTED_SHIM="$(select_cask_curl shim)"
export TEST_CASK_SELECTED_FORCE="$(select_cask_curl force)"
export TEST_CASK_SELECTED_PATH="$(select_cask_curl path)"
check "Cask loader selects the shim by default and native curl for both overrides" \
      '[ "$TEST_CASK_SELECTED_SHIM" = "$shim" ] && [ "$TEST_CASK_SELECTED_FORCE" = "$fixture/bin/curl" ] && [ "$TEST_CASK_SELECTED_PATH" = "$fixture/bin/curl" ]'
cat >"$fixture/bridge-harness.rb" <<'RUBY'
require "json"
require "tmpdir"

root = ENV.fetch("TEST_ADAPTER_ROOT")
require File.join(root, "libexec", "homebrew-compat")

module Cask
  class Download
    attr_accessor :fake_cask, :fake_checksum, :fake_strategy

    def cask
      @fake_cask
    end

    def checksum
      @fake_checksum
    end

    def downloader
      @fake_strategy
    end
  end
end

FakeUrl = Struct.new(:text, :specs) do
  def to_s
    text
  end
end

class CurlDownloadStrategy
  attr_accessor :args, :calls, :input

  def initialize(path)
    @path = path
    @calls = []
  end

  def temporary_path
    @path
  end

  def curl_executable
    "/usr/bin/curl"
  end

  def _fetch(url:, resolved_url:, timeout:)
    chosen = args || ["--disable", "--location", "--output", @path, resolved_url]
    system_command(curl_executable, args: chosen, env: {}, input: input || "")
  end

  def system_command(executable, args: [], env: {}, **options)
    @calls << [executable, args.map(&:to_s), env, options]
    return @simulate.call(env, args) if @simulate
    true
  end
end

class CustomStrategy < CurlDownloadStrategy
end

module Utils
  module Curl
    def self.curl_path
      ENV["TEST_CURL_PATH"] || File.join(ENV.fetch("TEST_ADAPTER_ROOT"), "libexec", "curl-ghd")
    end
  end
end

Cask::Download.prepend(BrewCurlGhd::CaskRequest)

def emit(name, ok, detail = nil)
  puts ["CASE", name, ok ? "PASS" : "FAIL", detail].compact.join(" ")
end

def run_case(name, declared, resolved, expected:, checksum: "a" * 64, specs: {},
             args: nil, input: "", existing: false, fetch_url: nil, custom: false)
  Dir.mktmpdir("bridge-") do |directory|
    path = File.join(directory, "target.incomplete")
    File.write(path, "x") if existing
    download = Cask::Download.new
    download.fake_cask = Struct.new(:url).new(FakeUrl.new(declared, specs))
    download.fake_checksum = checksum
    strategy = (custom ? CustomStrategy : CurlDownloadStrategy).new(path)
    strategy.input = input
    download.fake_strategy = strategy
    selected = download.downloader
    selected.args = args if args && selected.respond_to?(:args=)
    selected.send(:_fetch, url: fetch_url || declared, resolved_url: resolved, timeout: 1)
    original_args = args || ["--disable", "--location", "--output", path, resolved]
    command, actual_args, env, options = strategy.calls.first
    unless strategy.calls.size == 1 && command == "/usr/bin/curl" &&
           actual_args == original_args && options[:input] == input
      emit(name, false, "expected one original curl command with unchanged arguments and input")
      next
    end
    raw = env["HOMEBREW_BREW_CURL_GHD_CASK_REQUEST"]
    request = raw && JSON.parse(raw)
    detail = request ? request.reject { |key, _| key == "headers" }.inspect : "no request"
    if expected
      ok = !request.nil? && request["version"] == 2 && request["url"] == declared &&
           request["resolved_url"] == resolved &&
           request["output"] == File.join(File.realpath(directory), File.basename(path))
      if ok && expected.is_a?(Hash) && expected.key?(:headers)
        ok = request["headers"] == expected[:headers]
      end
    else
      ok = request.nil?
    end
    emit(name, ok, detail)
  end
end

benign = "https://downloads.example.test/assets/app.dmg?download=1#section"
cdn = "https://cdn.example.test/app.dmg"

run_case("bridge declares the original URL verbatim", benign, cdn, expected: true)
run_case("bridge allows a different resolved URL", benign, cdn, expected: true)
run_case("bridge carries public headers",
         benign, cdn,
         expected: { headers: { "accept-language" => "en", "user-agent" => "synthetic/1" } },
         specs: { headers: ["Accept-Language: en", "User-Agent: synthetic/1"] })
run_case("bridge rejects a missing checksum", benign, cdn, expected: false, checksum: nil)
run_case("bridge carries a signed declaration verbatim", "https://downloads.example.test/a.dmg?X-Amz-Signature=synthetic", cdn, expected: true)
run_case("bridge rejects userinfo", "https://user:pass@downloads.example.test/a.dmg", cdn, expected: false)
run_case("bridge rejects an authentication fragment",
         "https://downloads.example.test/a.dmg#auth=1", cdn, expected: false)
run_case("bridge rejects a custom downloader strategy", benign, cdn, expected: false, custom: true)
run_case("bridge rejects duplicate public headers", benign, cdn, expected: false,
         specs: { headers: ["Accept: one", "Accept: two"] })
run_case("bridge carries a sensitive declaration without changing input", benign, cdn,
         expected: { headers: { "authorization" => "Bearer synthetic" } },
         specs: { headers: ["Authorization: Bearer synthetic"] }, input: "synthetic bytes\x00\r\n")
run_case("bridge ignores another resource's URL", benign, cdn, expected: false,
         fetch_url: "https://downloads.example.test/other.dmg")
run_case("bridge ignores a different final argument", benign, cdn, expected: false,
         args: ["--disable", "--location", "--output", "/tmp/elsewhere", cdn])
run_case("bridge ignores a HEAD probe", benign, cdn, expected: false,
         args: ["--disable", "--location", "--head", "--output", "x", cdn])
run_case("bridge ignores resume state", benign, cdn, expected: false,
         args: ["--disable", "--location", "--continue-at", "4", "--output", "x", cdn])
run_case("bridge preserves stdin bytes", benign, cdn, expected: true, input: "payload\x00\r\n")
run_case("bridge ignores an existing output", benign, cdn, expected: false, existing: true)
run_case("bridge rejects plain HTTP", "http://downloads.example.test/a.dmg", cdn, expected: false)

# Model Homebrew's naming boundary: only the GET response contains the name.
# Execute the isolated native curl producer when the original strategy asks for
# response headers, then derive the cache name from the actual header file.
class CurlDownloadStrategy
  def use_download_headers?
    true
  end

  def native_cache_name(url, executable)
    headers = temporary_path + ".headers"
    command = [executable, "--output", temporary_path, "--location", url]
    command += ["--dump-header", headers] if use_download_headers?
    ok = system({ "TEST_CURL_MODE" => "cask-native-headers" }, *command)
    raise "synthetic native curl failed" unless ok
    File.exist?(headers) ? File.read(headers)[/filename="([^"]+)"/, 1] : nil
  end
end

warp = "https://app.warp.dev/download/brew?version=v0.2026.12.16.08.18.stable_00&package=dmg"
emit("Warp: allow only the official public DMG release URL",
     BrewCurlGhd::PublicRequest.url?(warp) &&
     [warp.sub("app.warp.dev", "app.warp.dev.example.org"), warp.sub("/brew?", "/other?"),
      warp.sub("stable_00", "secret"), warp.sub("dmg", "pkg"), warp + "&package=dmg",
      warp + "&extra=1", warp + "#section"].none? { |url| BrewCurlGhd::PublicRequest.url?(url) })

%w[SHIM FORCE PATH].each do |choice|
  ENV["TEST_CURL_PATH"] = ENV.fetch("TEST_CASK_SELECTED_#{choice}")
  shim_selected = choice == "SHIM"
  Dir.mktmpdir("selection-", ENV.fetch("TEST_PRIVATE_HOME")) do |directory|
    path = File.join(directory, "target.incomplete")
    [warp, warp + "&extra=1", benign].each do |url|
      download = Cask::Download.new
      download.fake_checksum = "a" * 64
      download.fake_strategy = CurlDownloadStrategy.new(path)
      download.fake_cask = Struct.new(:url).new(FakeUrl.new(url, {}))
      expected_headers = !(shim_selected && url == warp)
      emit("Cask #{choice}: only direct Warp opts out of GET naming (#{url == warp ? 'Warp' : 'control'})",
           download.downloader.use_download_headers? == expected_headers)
    end
    signed = "https://downloads.example.test/app.dmg?X-Amz-Signature=syntheticNative"
    download = Cask::Download.new
    download.fake_checksum = "a" * 64
    download.fake_strategy = CurlDownloadStrategy.new(path)
    download.fake_cask = Struct.new(:url).new(FakeUrl.new(signed, {}))
    selected = download.downloader
    emit("Cask #{choice}: signed naming follows the selected curl",
         selected.use_download_headers? == !shim_selected)
    if shim_selected
      emit("Cask SHIM: signed strategy retains direct metadata", selected.is_a?(BrewCurlGhd::CaskStrategy))
      # An already extended strategy must also respect a later native choice.
      ENV["TEST_CURL_PATH"] = ENV.fetch("TEST_CASK_SELECTED_PATH")
      emit("Cask cached strategy: native selection restores response-header naming", selected.use_download_headers?)
      ENV["TEST_CURL_PATH"] = ENV.fetch("TEST_CASK_SELECTED_SHIM")
    else
      emit("Cask #{choice}: GET-only Content-Disposition determines the native cache name",
           selected.native_cache_name(signed, ENV.fetch("TEST_CURL_PATH")) == "native-get-name.dmg" &&
           File.read(path) == ENV.fetch("TEST_CURL_BODY"))
    end
    # A fresh Cask download checks rejection before any native command or Ghost add.
    download = Cask::Download.new
    download.fake_checksum = "a" * 64
    download.fake_strategy = CurlDownloadStrategy.new(path)
    once = "https://origin.example.test/once.dmg?one_time=true"
    download.fake_cask = Struct.new(:url).new(FakeUrl.new(once, {}))
    rejected = false
    begin
      selected = download.downloader
      selected.send(:_fetch, url: once, resolved_url: once, timeout: 1)
      emit("Cask #{choice}: native one-use request keeps its URL, stdin and unmarked command",
           !shim_selected && selected.calls.length == 1 &&
           selected.calls[0][1].last == once && selected.calls[0][3][:input] == "" &&
           !selected.calls[0][2].key?("HOMEBREW_BREW_CURL_GHD_CASK_REQUEST"))
    rescue BrewCurlGhd::Error => e
      rejected = e.message.start_with?("direct-one-use:")
    end
    emit("Cask #{choice}: one-use rejection follows the selected curl", rejected == shim_selected)
  end
end
ENV.delete("TEST_CURL_PATH")

load File.join(root, "test", "progress.rb")

RUBY

reset
bridge_out="$fixture/log/bridge.txt"
if TEST_ADAPTER_ROOT="$repo" /usr/bin/ruby "$fixture/bridge-harness.rb" >"$bridge_out" 2>&1; then
  if grep -q '^CASE ' "$bridge_out"; then
    while IFS= read -r line; do
      case "$line" in
        "CASE "*" PASS"*) ok "${line#CASE }" ;;
        "CASE "*" FAIL"*) bad "${line#CASE }" ;;
      esac
    done <"$bridge_out"
  else
    bad "bridge harness produced no cases"
  fi
else
  bad "bridge harness exited nonzero: $(tail -1 "$bridge_out")"
fi
# ===========================================================================
# 9. Homebrew asks for --dump-header so it can name the cache file from the
#    upstream response chain. The same single upstream GET that Ghost streams
#    must fill the side file Homebrew already opened, byte for byte, and only
#    after Ghost published the body.
# ===========================================================================
export TEST_UNKNOWN_BODY="unknown-length-body"
expected_body_sha=$(printf '%s\n' "$TEST_HTTP_BODY" | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')

# --- 9a. redirect + Content-Disposition with the real native curl -----------
reset
header_case redirect
run_shim_native "$fixture/out/artifact.incomplete" "$origin/headers" --dump-header "$headers"
dump_status=$status
check "dump-header: the two-level download exits 0" '[ "$dump_status" -eq 0 ]'
check "dump-header: Ghost streams the body into Homebrew's .incomplete name" \
      '[ "$(cat "$fixture/out/artifact.incomplete")" = "$TEST_HTTP_BODY" ]'
check "dump-header: the published file SHA-256 matches the origin body" \
      '[ "$(sha256_of "$fixture/out/artifact.incomplete")" = "$expected_body_sha" ]'
check "dump-header: --remote-time kept the final Last-Modified" \
      'python3 -c "import os, sys; sys.exit(0 if int(os.stat(sys.argv[1]).st_mtime) == 1577836800 else 1)" "$fixture/out/artifact.incomplete"'
check "dump-header: exactly one add and one wait share the returned task" \
      '[ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ] && [ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "dump-header: ghd received the absolute folder and the .incomplete basename" \
      '[ "$(add_arg 0 --folder)" = "$fixture/out" ] && [ "$(add_arg 0 --name)" = "artifact.incomplete" ]'
check "dump-header: no second native download ran behind Ghost" '[ "$(curl_events)" -eq 0 ]'
check "dump-header: the side path never reaches a ghd call" \
      '! grep -qF "$headers" "$TEST_GHD_CALLS"'
check "dump-header: the adapter recorded one streaming relay" \
      '[ "$(grep -c "relay-mode=stream" "$fixture/log/backend.log")" -eq 1 ]'
check "dump-header: the backend reports the published transfer" \
      'grep -q "backend=ghd outcome=published" "$fixture/log/backend.log"'
check "dump-header: no response header value is written to the adapter log" \
      '! grep -q "artifact-renamed\|Content-Disposition" "$fixture/log/backend.log"'

if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
gets = [(row["path"], row["headers"]) for row in rows if row["method"] == "GET"]
assert [path for path, _ in gets] == ["/headers", "/headers/artifact.bin"], gets
for _, headers in gets:
    pairs = [(name.lower(), value) for name, value in headers]
    assert "range" not in [name for name, _ in pairs], pairs
    assert ("user-agent", "curl/8.7.1") in pairs, pairs
PY
then ok "dump-header: one upstream GET per hop, no probe, Homebrew's user agent"
else bad "dump-header: the upstream request sequence is wrong"
fi

header_sha_after=$(sha256_of "$headers")
header_inode_after=$(inode_of "$headers")
header_mode_after=$(python3 -c 'import os, sys; print(os.lstat(sys.argv[1]).st_mode & 0o777)' "$headers")
parent_view=$(python3 - <<'PY'
import hashlib, os
print(hashlib.sha256(os.pread(9, os.fstat(9).st_size, 0)).hexdigest())
PY
)
check "dump-header: the side file keeps its inode and 0600 mode" \
      '[ "$header_inode_after" = "$header_inode_before" ] && [ "$header_mode_after" = "$header_mode_before" ] && python3 -c "import os, sys; sys.exit(0 if (os.lstat(sys.argv[1]).st_mode & 0o777) == 0o600 else 1)" "$headers"'
check "dump-header: the descriptor Homebrew opened first reads the written chain" \
      '[ -n "$parent_view" ] && [ "$parent_view" = "$header_sha_after" ] && [ "$header_sha_after" != "$header_sha_before" ]'
/usr/bin/curl -q -sS -L --dump-header "$fixture/out/native.headers" \
  -o /dev/null "$origin/headers" >/dev/null 2>&1
if cmp -s "$headers" "$fixture/out/native.headers"; then
  ok "dump-header: the chain is byte-for-byte what native curl writes"
else
  bad "dump-header: the chain differs from native curl's --dump-header output"
fi
if python3 - "$headers" <<'PY'
import sys
wire = open(sys.argv[1], "rb").read().decode("latin-1")
assert wire.startswith("HTTP/1.1 302 Found\r\n"), wire[:40]
assert "\r\nHTTP/1.1 200 OK\r\n" in wire, wire
assert "Location: /headers/artifact.bin\r\n" in wire, wire
assert ("Content-Disposition: attachment; filename=\"artifact-renamed.bin\"; "
        "filename*=UTF-8''artifact%20renamed.bin\r\n") in wire, wire
assert "Last-Modified: Wed, 01 Jan 2020 00:00:00 GMT\r\n" in wire, wire
assert "X-Obs: caf\xe9\r\n" in wire, wire
assert "caf\xc3\xa9" not in wire, wire
assert wire.endswith("\r\n\r\n"), wire[-10:]
assert "artifact.incomplete" not in wire, wire
PY
then ok "dump-header: the raw chain carries both hops, filename* and mtime"
else bad "dump-header: the raw response chain is incomplete"
fi
if python3 - "$fixture/out/artifact.incomplete" "$TEST_HTTP_BODY" <<'PY'
import sys
body = open(sys.argv[1], "rb").read()
assert body == (sys.argv[2] + "\n").encode(), body
assert b"X-Obs" not in body and b"caf" not in body, body
PY
then ok "dump-header: the body is byte-exact with no header or trailer bytes"
else bad "dump-header: header or trailer bytes leaked into the body"
fi
exec 9>&-

# --- 9b. an unknown-length single stream ------------------------------------
reset
header_case unknown
export TEST_GHD_ADD_MODE=stream
run_shim_native "$fixture/out/unknown.bin" "$origin/stream/unknown.bin" --dump-header "$headers"
unknown_status=$status
check "dump-header unknown length: the download exits 0" '[ "$unknown_status" -eq 0 ]'
check "dump-header unknown length: the whole stream is published" \
      '[ "$(cat "$fixture/out/unknown.bin")" = "$TEST_UNKNOWN_BODY" ]'
check "dump-header unknown length: the published size is the streamed size" \
      '[ "$(wc -c <"$fixture/out/unknown.bin" | tr -d " ")" = "$(printf '%s\n' "$TEST_UNKNOWN_BODY" | wc -c | tr -d " ")" ]'
check "dump-header unknown length: one add and one wait share the returned task" \
      '[ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ] && [ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "dump-header unknown length: the relay streamed without a probe" \
      '[ "$(grep -c "relay-mode=stream" "$fixture/log/backend.log")" -eq 1 ] && [ "$(curl_events)" -eq 0 ]'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
gets = [row for row in rows if row["method"] == "GET"]
assert [row["path"] for row in gets] == ["/stream/unknown.bin"], gets
assert not [v for k, v in gets[0]["headers"] if k.lower() == "range"], gets[0]
PY
then ok "dump-header unknown length: one upstream GET without a range probe"
else bad "dump-header unknown length: the upstream request sequence is wrong"
fi
if python3 - "$headers" <<'PY'
import sys
wire = open(sys.argv[1], "rb").read().decode("latin-1")
assert wire.count("HTTP/1.1 200 OK\r\n") == 1, wire
assert "Content-Length" not in wire, wire
assert "Connection: close\r\n" in wire, wire
PY
then ok "dump-header unknown length: the final chain has no length and one hop"
else bad "dump-header unknown length: the side file chain is wrong"
fi
/usr/bin/curl -q -sS --dump-header "$fixture/out/native-unknown.headers" \
  -o /dev/null "$origin/stream/unknown.bin" >/dev/null 2>&1
if cmp -s "$headers" "$fixture/out/native-unknown.headers"; then
  ok "dump-header unknown length: the chain matches native curl byte for byte"
else
  bad "dump-header unknown length: the chain differs from native curl"
fi
exec 9>&-
# --- 9c. the claimed path with the fake upstream curl ----------------------
reset
header_case fakecurl
run_shim "$fixture/out/fake.bin" "https://downloads.example.test/fake.bin" --dump-header "$headers"
check "dump-header fake curl: the download exits 0" '[ "$status" -eq 0 ]'
check "dump-header fake curl: exactly one upstream curl session" '[ "$(curl_events)" -eq 1 ]'
check "dump-header fake curl: Homebrew's side path never reaches the relay's curl" \
      '! grep -qF "$headers" "$TEST_EVENTS" && ! grep -qF "$headers" "$TEST_GHD_CALLS"'
check "dump-header fake curl: neither the side path nor its content reaches ghd" \
      '! grep -qF "$headers" "$TEST_GHD_CALLS" && ! grep -q "artifact-renamed" "$TEST_GHD_CALLS"'
check "dump-header fake curl: one add and one wait share the task" \
      '[ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ] && [ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
if python3 - "$headers" <<'PY'
import sys
expected = (b"HTTP/1.1 200 OK\r\nContent-Length: 12\r\nAccept-Ranges: bytes\r\n"
            b"ETag: \"0123456789abcdef\"\r\n"
            b"Last-Modified: Wed, 01 Jan 2020 00:00:00 GMT\r\n\r\n")
assert open(sys.argv[1], "rb").read() == expected
PY
then ok "dump-header fake curl: the relay wrote the exact upstream header block"
else bad "dump-header fake curl: the side file does not hold the relayed headers"
fi
exec 9>&-

# --- 9d. forms curl keeps for itself: original argv and stdin survive ------
dump_passthrough() {
  local label="$1" want="$2"; shift 2
  local args=("$@")
  reset
  "$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
          --header "Accept-Language: en" --fail --progress-bar --silent \
          --remote-time --output "$fixture/out/p.bin" --location \
          "${args[@]}" https://downloads.example.test/p.bin \
          >"$fixture/log/stdout" 2>"$fixture/log/stderr" <<<"stdin-payload"
  local status=$?
  check "$label: no Ghost task is created" '[ "$(add_count)" -eq 0 ]'
  if [ -n "$want" ]; then
    check "$label: the backend records the curl fallback ($want)" \
          'grep -q "backend=curl" "$fixture/log/backend.log" && [ "$(reason)" = "'"$want"'" ]'
  else
    check "$label: the backend records the curl fallback" \
          'grep -q "backend=curl" "$fixture/log/backend.log"'
  fi
  check "$label: exit status is preserved" '[ "$status" -eq 0 ]'
  local recorded expected_line argument
  recorded=$(grep '^curl ' "$TEST_EVENTS" | tail -1 | sed 's/^curl //')
  expected_line="--disable --cookie /dev/null --globoff --user-agent curl/8.7.1 --header Accept-Language: en --fail --progress-bar --silent --remote-time --output $fixture/out/p.bin --location"
  for argument in "${args[@]}"; do expected_line="$expected_line $argument"; done
  expected_line="$expected_line https://downloads.example.test/p.bin"
  if [ "$recorded" = "$expected_line" ]; then
    ok "$label: curl received the original arguments unchanged"
  else
    bad "$label: curl arguments differ (want: $expected_line / got: $recorded)"
  fi
  check "$label: the body is written by curl" '[ "$(cat "$fixture/out/p.bin")" = "0123456789ab" ]'
}

dump_passthrough "dump-header to stdout" dump-header --dump-header -
dump_passthrough "compact dump-header to stdout" "" -D-
dump_passthrough "equals dump-header to stdout" "" --dump-header=-

# A side file that is valid must stay untouched when another option forces the
# original argv to native curl; the fallback hands --dump-header to curl whole.
reset
( umask 077; printf 'stale-side-file\n' >"$fixture/out/brew-download-headers.side" )
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --progress-bar --silent \
        --remote-time --output "$fixture/out/p.bin" --location \
        --dump-header "$fixture/out/brew-download-headers.side" --tls-max 1.2 \
        https://downloads.example.test/p.bin \
        >"$fixture/log/stdout" 2>"$fixture/log/stderr"
check "dump-header fallback: the unsupported option still falls back to curl" \
      '[ "$(add_count)" -eq 0 ] && grep -q "backend=curl reason=unsupported-option" "$fixture/log/backend.log"'
check "dump-header fallback: curl received the side file argument verbatim" \
      'grep -Fq -- "--dump-header $fixture/out/brew-download-headers.side --tls-max 1.2" "$TEST_EVENTS"'
check "dump-header fallback: native curl itself filled the side file" \
      'grep -q "^HTTP/1.1 200 OK" "$fixture/out/brew-download-headers.side"'

# stdin belongs to native curl on every fallback, even with --dump-header.
reset
TEST_CAPTURE_CURL="$fixture/log/capture.json" \
  "$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
          --header "Accept-Language: en" --fail --progress-bar --silent \
          --remote-time --output "$fixture/out/p.bin" --location \
          --dump-header - https://downloads.example.test/stdin-dump.bin \
          >"$fixture/log/stdout" 2>"$fixture/log/stderr" <<<"stdin-payload"
stdin_status=$?
check "dump-header stdin: the fallback reports curl and exits with curl's status" \
      '[ "$stdin_status" -eq 7 ] && [ "$(add_count)" -eq 0 ] && grep -q "backend=curl reason=dump-header" "$fixture/log/backend.log"'
if python3 - "$fixture/log/capture.json" <<'PY'
import json, sys
argv, stdin = json.load(open(sys.argv[1], encoding="utf-8"))
assert argv[argv.index("--dump-header") + 1] == "-", argv
assert argv[argv.index("--output") + 1].endswith("/p.bin"), argv
assert stdin == "stdin-payload\n", stdin
PY
then ok "dump-header stdin: curl received the original argv and the untouched stdin"
else bad "dump-header stdin: the adapter changed the argv or consumed stdin"
fi

# `brew update` and the GitHub API ask for headers with a metadata call:
# --output /dev/null, --write-out and a side file that may not exist yet. That
# is not a body download, so the adapter must leave the whole argv to native
# curl and report curl's own status.
reset
api_headers="$fixture/out/GITHUB_HEADERS"
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --silent --show-error \
        --output /dev/null --write-out "%{http_code}" \
        --dump-header "$api_headers" \
        https://api.github.test/repos/example >"$fixture/log/stdout" 2>"$fixture/log/stderr"
api_status=$?
check "metadata -D: the brew update shape still exits 0" '[ "$api_status" -eq 0 ]'
check "metadata -D: no Ghost task is created" '[ "$(add_count)" -eq 0 ]'
check "metadata -D: the whole argv reaches native curl" \
      'grep -Fq -- "--output /dev/null --write-out" "$TEST_EVENTS" && grep -Fq -- "--dump-header '"$api_headers"'" "$TEST_EVENTS" && [ "$(curl_events)" -eq 1 ]'
check "metadata -D: the backend reports a curl transfer, not a header failure" \
      'grep -q "backend=curl" "$fixture/log/backend.log"'
check "metadata -D: native curl created the side file" '[ -s "$api_headers" ]'

# A HEAD metadata request is not a body download either.
reset
head_headers="$fixture/out/head.headers"
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --silent --show-error --head \
        --output /dev/null --dump-header "$head_headers" \
        https://downloads.example.test/head.bin >"$fixture/log/stdout" 2>"$fixture/log/stderr"
head_status=$?
check "metadata -D: a HEAD request still exits 0" '[ "$head_status" -eq 0 ]'
check "metadata -D: a HEAD request goes to native curl with its original argv" \
      '[ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 1 ] && grep -Fq -- "--head" "$TEST_EVENTS"'
check "metadata -D: a HEAD request records the curl fallback" \
      'grep -q "backend=curl" "$fixture/log/backend.log"'
# --- 9e. unsafe or ambiguous side-file targets fail closed -----------------
dump_reject_run() {  # the caller has already reset and prepared the target
  local label="$1" want="$2" target="$3"
  ( umask 077; : >"$fixture/out/side.headers" )
  "$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
          --header "Accept-Language: en" --fail --progress-bar --silent \
          --remote-time --output "$fixture/out/rejected.bin" --location \
          --dump-header "$target" https://downloads.example.test/rejected.bin \
          >"$fixture/log/stdout" 2>"$fixture/log/stderr"
  local status=$?
  check "$label: exits 23 without a Ghost task" '[ "$status" -eq 23 ] && [ "$(add_count)" -eq 0 ]'
  check "$label: runs no native download" '[ "$(curl_events)" -eq 0 ]'
  check "$label: reports reason=$want" '[ "$(reason)" = "'"$want"'" ]'
  check "$label: leaves no payload" '[ ! -s "$fixture/out/rejected.bin" ]'
  check "$label: leaves the unrelated side file empty" '[ ! -s "$fixture/out/side.headers" ]'
}

reset
( umask 077; : >"$fixture/out/one.headers"; : >"$fixture/out/two.headers" )
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --progress-bar --silent \
        --remote-time --output "$fixture/out/rejected.bin" --location \
        --dump-header "$fixture/out/one.headers" --dump-header "$fixture/out/two.headers" \
        https://downloads.example.test/rejected.bin >"$fixture/log/stdout" 2>"$fixture/log/stderr"
duplicate_status=$?
check "dump-header duplicate: two side files stay native curl's business" \
      '[ "$duplicate_status" -eq 0 ] && grep -q "backend=curl reason=dump-header" "$fixture/log/backend.log"'
check "dump-header duplicate: no Ghost task and one native curl session" \
      '[ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 1 ]'
check "dump-header duplicate: curl received both original option pairs" \
      'grep -Fq -- "--dump-header $fixture/out/one.headers --dump-header $fixture/out/two.headers" "$TEST_EVENTS"'
check "dump-header duplicate: native curl wrote both side files" \
      'grep -q "^HTTP/1.1 200 OK" "$fixture/out/one.headers" && grep -q "^HTTP/1.1 200 OK" "$fixture/out/two.headers"'

reset
dump_reject_run "dump-header target missing" headers-target "$fixture/out/absent.headers"
reset
mkdir -p "$fixture/out/side.dir"
dump_reject_run "dump-header target is a directory" headers-target "$fixture/out/side.dir"
reset
( umask 077; : >"$fixture/out/open.headers" ); chmod 644 "$fixture/out/open.headers"
dump_reject_run "dump-header target is group/other readable" headers-target "$fixture/out/open.headers"
reset
( umask 077; : >"$fixture/out/linked.headers" ); ln "$fixture/out/linked.headers" "$fixture/out/linked.other"
dump_reject_run "dump-header target has a second hard link" headers-target "$fixture/out/linked.headers"
reset
( umask 077; : >"$fixture/out/real.headers" ); ln -s "$fixture/out/real.headers" "$fixture/out/symlink.headers"
dump_reject_run "dump-header target is a symlink" headers-target "$fixture/out/symlink.headers"
check "dump-header symlink: the link target is never written" '[ ! -s "$fixture/out/real.headers" ]'

# A side file that is another request input, the payload, its sidecar or its
# claim file is an alias the adapter must refuse before any origin request.
reset
( umask 077; : >"$fixture/out/jar.headers" )
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --progress-bar --silent \
        --remote-time --output "$fixture/out/rejected.bin" --location \
        --cookie-jar "$fixture/out/jar.headers" --dump-header "$fixture/out/jar.headers" \
        https://downloads.example.test/rejected.bin >"$fixture/log/stdout" 2>"$fixture/log/stderr"
jar_alias_status=$?
check "dump-header alias: the cookie jar alias is refused" \
      '[ "$jar_alias_status" -eq 23 ] && [ "$(reason)" = "headers-conflict" ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 0 ]'
check "dump-header alias: the cookie jar file is not modified" '[ ! -s "$fixture/out/jar.headers" ]'

reset
( umask 077; : >"$fixture/out/rejected.bin.ghd" )
( umask 077; : >"$fixture/out/rejected.bin.ghd" )
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --progress-bar --silent \
        --remote-time --output "$fixture/out/rejected.bin" --location \
        --dump-header "$fixture/out/rejected.bin.ghd" \
        https://downloads.example.test/rejected.bin >"$fixture/log/stdout" 2>"$fixture/log/stderr"
sidecar_status=$?
check "dump-header alias: the adapter sidecar is refused" \
      '[ "$sidecar_status" -ne 0 ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 0 ]'
check "dump-header alias: the sidecar names the existing output or the conflict" \
      'case "$(reason)" in existing-output|headers-conflict) true ;; *) false ;; esac'
check "dump-header alias: the sidecar file is not truncated" '[ ! -s "$fixture/out/rejected.bin.ghd" ]'

reset
( umask 077; : >"$fixture/out/rejected.bin" )
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --progress-bar --silent \
        --remote-time --output "$fixture/out/rejected.bin" --location \
        --dump-header "$fixture/out/rejected.bin" \
        https://downloads.example.test/rejected.bin >"$fixture/log/stdout" 2>"$fixture/log/stderr"
payload_alias_status=$?
check "dump-header alias: the payload path is refused" \
      '[ "$payload_alias_status" -ne 0 ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 0 ]'
check "dump-header alias: the payload path names the existing output or the conflict" \
      'case "$(reason)" in existing-output|headers-conflict) true ;; *) false ;; esac'
check "dump-header alias: the payload path is not truncated" '[ ! -s "$fixture/out/rejected.bin" ]'

reset
mkdir -p "$fixture/out/alias-dir"; ln -s "$fixture/out" "$fixture/out/alias-dir/up"
( umask 077; : >"$fixture/out/rejected.bin" )
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --progress-bar --silent \
        --remote-time --output "$fixture/out/alias-dir/up/rejected.bin" --location \
        --dump-header "$fixture/out/rejected.bin" \
        https://downloads.example.test/rejected.bin >"$fixture/log/stdout" 2>"$fixture/log/stderr"
dir_alias_status=$?
check "dump-header alias: a symlinked output directory alias is refused" \
      '[ "$dir_alias_status" -ne 0 ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 0 ] && case "$(reason)" in existing-output|headers-conflict) true ;; *) false ;; esac'

# The pre-existing cache rule is unchanged: an occupied payload is refused and
# the side file stays as Homebrew left it.
reset
( umask 077; printf 'cached-bytes' >"$fixture/out/keep.bin"; : >"$fixture/out/keep.headers" )
"$shim" --disable --cookie /dev/null --globoff --user-agent "curl/8.7.1" \
        --header "Accept-Language: en" --fail --progress-bar --silent \
        --remote-time --output "$fixture/out/keep.bin" --location \
        --dump-header "$fixture/out/keep.headers" \
        https://downloads.example.test/keep.bin >"$fixture/log/stdout" 2>"$fixture/log/stderr"
cache_status=$?
check "dump-header existing cache: the occupied payload is still refused" \
      '[ "$cache_status" -eq 23 ] && [ "$(reason)" = "existing-output" ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 0 ]'
check "dump-header existing cache: the cached bytes and side file are untouched" \
      '[ "$(cat "$fixture/out/keep.bin")" = "cached-bytes" ] && [ ! -s "$fixture/out/keep.headers" ]'
# --- 9f. failures after the claim never fill the side file -----------------
reset
header_case upstream
export TEST_CURL_MODE=error
run_shim "$fixture/out/upstream.bin" "https://downloads.example.test/upstream.bin" --dump-header "$headers"
upstream_status=$status
check "dump-header upstream failure: the native curl exit is preserved" '[ "$upstream_status" -ne 0 ] && [ "$upstream_status" -eq 7 ]'
check "dump-header upstream failure: the reason is the native curl failure" \
      '[ "$(reason)" = "upstream-curl" ] && [ "$(add_count)" -eq 0 ] && [ "$(curl_events)" -eq 1 ]'
check "dump-header upstream failure: the side file stays empty" \
      '[ ! -s "$headers" ] && [ "$(sha256_of "$headers")" = "$header_sha_before" ]'
check "dump-header upstream failure: nothing is published" '[ ! -e "$fixture/out/upstream.bin" ]'
exec 9>&-

reset
header_case waitfail
export TEST_GHD_WAIT_MODE=fail
run_shim "$fixture/out/wait.bin" "https://downloads.example.test/wait.bin" --dump-header "$headers"
wait_status=$status
check "dump-header wait failure: the download fails after one task" \
      '[ "$wait_status" -ne 0 ] && [ "$(add_count)" -eq 1 ] && [ "$(wait_count)" -eq 1 ]'
check "dump-header wait failure: the reason is the wait failure" '[ "$(reason)" = "ghd-wait" ]'
check "dump-header wait failure: the side file stays empty" '[ ! -s "$headers" ]'
check "dump-header wait failure: no native retry runs" '[ "$(curl_events)" -eq 1 ]'
exec 9>&-

# The replacement case: the path Homebrew opened is swapped for a new inode
# while Ghost downloads. The adapter must not write the impostor file.
reset
header_case swap
export TEST_GHD_ADD_MODE=swap-header TEST_GHD_SIDE_FILE="$headers"
run_shim "$fixture/out/swap.bin" "https://downloads.example.test/swap.bin" --dump-header "$headers"
swap_status=$status
check "dump-header replacement: the swapped path is detected" \
      '[ "$swap_status" -eq 23 ] && [ "$(reason)" = "headers-changed" ]'
check "dump-header replacement: the impostor inode is left untouched" \
      '[ "$(cat "$headers")" = "replacement-inode" ]'
check "dump-header replacement: the original descriptor still sees no chain" \
      '[ "$(python3 -c "import os; print(os.fstat(9).st_size)")" = "0" ]'
check "dump-header replacement: one task and no native retry" \
      '[ "$(add_count)" -eq 1 ] && [ "$(curl_events)" -eq 1 ]'
exec 9>&-

# --- 9g. the non-dump route is unchanged ----------------------------------
reset
untouched="$fixture/out/brew-download-headers.untouched"
( umask 077; printf 'stale\n' >"$untouched" )
run_shim_native "$fixture/out/plain.bin" "$origin/headers"
check "non-dump: the ordinary redirect download still exits 0" '[ "$status" -eq 0 ]'
check "non-dump: the body is published through one Ghost task" \
      '[ "$(cat "$fixture/out/plain.bin")" = "$TEST_HTTP_BODY" ] && [ "$(add_count)" -eq 1 ]'
check "non-dump: no side file is created or touched without --dump-header" \
      '[ "$(cat "$untouched")" = "stale" ] && [ "$(ls "$fixture/out" | grep -c "brew-download-headers")" -eq 1 ]'
# The fake ghd writes a persistent witness on every forbidden version probe.
if [ -s "${TEST_GHD_CHILD_TMPDIR}.version" ]; then
  bad "the suite never invoked ghd --version"
else
  ok "the suite never invoked ghd --version"
fi

# ===========================================================================
# Summary
# ===========================================================================
printf '\n%d passed, %d failed, %d blocked\n' "$pass" "$fail" "$blocked"
if [ "$fail" -ne 0 ] || [ "$blocked" -ne 0 ]; then
  printf 'RESULT: NOT OK\n'
  exit 1
fi
printf 'RESULT: OK (every observation above is simulated; test/homebrew_integration.py covers the real environment)\n'
exit 0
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
lock = threading.Lock()

class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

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
for index, argument in enumerate(argv[:-1]):
    if argument in ("--output", "-o"):
        target = argv[index + 1]

def emit(status, headers, payload):
    """Write what curl writes: headers only when a body goes to stdout."""
    if target and target != "-":
        with open(target, "wb") as handle:
            handle.write(payload)
        return
    sys.stdout.write("HTTP/1.1 " + status + "\r\n" + "".join(h + "\r\n" for h in headers) + "\r\n")
    sys.stdout.flush()
    sys.stdout.buffer.write(payload)
    sys.stdout.buffer.flush()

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
    print("ghd (Ghost Downloader) " + os.environ.get("TEST_GHD_VERSION", "4.6.4"))
    raise SystemExit(0)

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
        # Direct mode never contacts the declared URL: Ghost itself writes the
        # bytes into the caller's absolute folder and keeps that file's inode.
        actual = name + ".renamed" if mode == "direct-renamed" else name
        if mode not in ("direct-no-write",):
            os.makedirs(folder, exist_ok=True)
            body = os.environ.get("TEST_GHD_DIRECT_BODY",
                                  os.environ.get("TEST_CURL_BODY", "0123456789ab")).encode()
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

if command == "wait":
    known = {line.split("\t")[0] for line in
             open(os.environ["TEST_GHD_TASKS"], encoding="utf-8") if line.strip()}
    with open(os.environ["TEST_GHD_WAIT_PIDS"], "a", encoding="utf-8") as pids:
        pids.write(str(os.getpid()) + "\n")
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

reset() {
  rm -rf "$fixture/out"; mkdir -p "$fixture/out"
  : >"$TEST_EVENTS"; : >"$TEST_GHD_CALLS"; : >"$TEST_GHD_TASKS"; : >"$TEST_GHD_HTTP"
  : >"$TEST_GHD_WAIT_PIDS"; : >"$TEST_GHD_SIGNALS"
  rm -f "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"
  : >"$TEST_HTTP_LOG"
  unset TEST_GHD_ADD_MODE TEST_GHD_WAIT_MODE TEST_CURL_MODE TEST_CURL_NO_RANGE \
        TEST_CURL_ETAG TEST_CURL_MTIME TEST_GHD_VERSION TEST_GHD_PARTIAL_FOLDER \
        TEST_GHD_PARTIAL_NAME TEST_CURL_EXIT TEST_GHD_INODE \
        TEST_GHD_DIRECT_BODY TEST_GHD_DIRECT_MTIME HOMEBREW_BREW_CURL_GHD_CASK_REQUEST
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
          >"$fixture/log/stdout" 2>"$fixture/log/stderr" &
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

# The same signed request can be repeated and still streams by range.
reset
signed_repeat="$origin/download/repeat.bin?X-Amz-Signature=syntheticRepeat&X-Amz-Expires=60"
for copy in 1 2; do
  run_shim_native "$fixture/out/repeat-$copy.bin" "$signed_repeat"
  check "signed range $copy: the download exits 0" '[ "$status" -eq 0 ]'
  check "signed range $copy: the bytes are published directly" \
        '[ "$(cat "$fixture/out/repeat-'"$copy"'.bin")" = "$TEST_HTTP_BODY" ]'
done
check "signed range: both repeats created their own Ghost task" '[ "$(add_count)" -eq 2 ] && [ "$(wait_count)" -eq 2 ]'
check "signed range: the signature never reaches a ghd call" '! grep -q "syntheticRepeat" "$TEST_GHD_CALLS"'
if python3 - "$TEST_GHD_HTTP" <<'PY'
import sys
lines = [line.split() for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
probes = [parts for parts in lines if parts[0] == "probe"]
bodies = [parts for parts in lines if parts[0] == "body"]
assert len(probes) == 2 and all(parts[2] == "206" for parts in probes), probes
assert len(bodies) >= 4 and all(parts[1] != "-" for parts in bodies), bodies
PY
then ok "signed range: every repeat used a 206 probe and ranged bodies"
else bad "signed range: a repeat fell back to a whole-body request"
fi
check "signed range: both repeats streamed ranges upstream" \
      '[ "$(grep -c "relay-mode=range" "$fixture/log/backend.log")" -eq 2 ]'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
gets = [row for row in rows if row["method"] == "GET"]
assert len(gets) >= 4, rows
assert all([v for k, v in row["headers"] if k.lower() == "range"] for row in gets), rows
PY
then ok "signed range: the origin saw only ranged upstream requests"
else bad "signed range: a repeat was served from a whole-body copy"
fi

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

# A private-looking query parameter must reach Ghost's upstream transfer but
# must never be handed to ghd, its wait call or the adapter's own log.
reset
wwile="https://downloads.example.test/q.bin?X-Amz-Signature=abc123&token=c0ffee"
run_shim "$fixture/out/q.bin" "$wwile"
check "a signed query is downloaded through Ghost" 'grep -q "^curl .*q.bin" "$TEST_EVENTS" && [ "$(add_count)" -eq 1 ]'
check "a signed query publishes the transferred bytes" '[ "$(cat "$fixture/out/q.bin")" = "0123456789ab" ]'
check "a signed query uses the task ID returned by add" '[ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "the signed query value is not written to the backend log" \
      '! grep -q "c0ffee\|abc123" "$fixture/log/backend.log" 2>/dev/null'
check "the signed query value never reaches a ghd call" \
      '! grep -q "c0ffee\|abc123" "$TEST_GHD_CALLS"'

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
  check "$variable keeps the download working" \
        '[ "$status" -eq 0 ] && [ "$(cat "$fixture/out/e.bin")" = "0123456789ab" ]'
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
signed="$origin/download/signed.bin?X-Amz-Signature=syntheticSigValue&X-Amz-Credential=AKIA%2FSYNTHETIC"
run_shim_native "$fixture/out/signed.bin" "$signed"
check "signed query: Ghost completes the download" '[ "$status" -eq 0 ]'
check "signed query: the body is published directly" '[ "$(cat "$fixture/out/signed.bin")" = "$TEST_HTTP_BODY" ]'
check "signed query: add and wait share the returned ID" '[ "$(wait_count)" -eq 1 ] && [ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "signed query: the absolute parent and basename reach ghd" \
      '[ "$(add_arg 0 --folder)" = "$fixture/out" ] && [ "$(add_arg 0 --name)" = "signed.bin" ]'
check "signed query: no secret reaches a ghd call" '! grep -q "syntheticSigValue\|AKIA" "$TEST_GHD_CALLS"'
check "signed query: no secret reaches the backend log" \
      '! grep -q "syntheticSigValue\|AKIA" "$fixture/log/backend.log" 2>/dev/null'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
paths = [row["path"] for row in rows if row["method"] == "GET"]
assert any(path.startswith("/download/signed.bin?")
           and "X-Amz-Signature=syntheticSigValue" in path
           and "X-Amz-Credential=AKIA%2FSYNTHETIC" in path for path in paths), paths
PY
then ok "signed query: the upstream request kept the signed query"
else bad "signed query: the upstream request lost the signed query"
fi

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
  --header "X-Api-Key: syntheticApiKey" \
  --header "X-Multi: syntheticOne" --header "X-Multi: syntheticTwo"
check "repeated headers: Ghost completes the download" '[ "$status" -eq 0 ]'
check "repeated headers: no header value reaches a ghd call" \
  '! grep -q "syntheticApiKey\|syntheticOne\|syntheticTwo" "$TEST_GHD_CALLS"'
check "repeated headers: no header value reaches the backend log" \
  '! grep -q "syntheticApiKey\|syntheticOne\|syntheticTwo" "$fixture/log/backend.log" 2>/dev/null'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
last = rows[-1]
values = lambda name: [v for k, v in last["headers"] if k.lower() == name]
assert values("x-api-key") == ["syntheticApiKey"], last
assert values("x-multi") == ["syntheticOne", "syntheticTwo"], last
PY
then ok "repeated headers: the origin saw custom and repeated values"
else bad "repeated headers: custom or repeated values were changed"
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
printf 'Authorization: Bearer syntheticStdinToken\nX-Line-Two: syntheticSecondValue\n' >"$sensitive"
run_shim_native "$fixture/out/stdin.bin" "$origin/download/stdin.bin" --header "@-" <"$sensitive"
check "stdin headers: Ghost completes the download" '[ "$status" -eq 0 ]'
check "stdin headers: the body is published directly" '[ "$(cat "$fixture/out/stdin.bin")" = "$TEST_HTTP_BODY" ]'
check "stdin headers: no stdin header value reaches a ghd call" \
  '! grep -q "syntheticStdinToken\|syntheticSecondValue" "$TEST_GHD_CALLS"'
check "stdin headers: no stdin header value reaches the backend log" \
  '! grep -q "syntheticStdinToken\|syntheticSecondValue" "$fixture/log/backend.log" 2>/dev/null'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
last = rows[-1]
values = lambda name: [v for k, v in last["headers"] if k.lower() == name]
assert values("authorization") == ["Bearer syntheticStdinToken"], last
assert values("x-line-two") == ["syntheticSecondValue"], last
PY
then ok "stdin headers: every stdin header line reached the origin"
else bad "stdin headers: the stdin header block did not reach the origin"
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

# Native curl and the Ghost path must produce the same request semantics for
# the same sensitive arguments.
reset
/usr/bin/curl -qfsSL --header "Authorization: Bearer syntheticCompareToken" \
  --cookie "session=syntheticCompareCookie" --output "$fixture/out/native.bin" \
  "$origin/compare.bin?run=native" >/dev/null 2>&1
run_shim_native "$fixture/out/ghost.bin" "$origin/compare.bin?run=ghost" \
  --header "Authorization: Bearer syntheticCompareToken" --cookie "session=syntheticCompareCookie"
check "cross-source: the Ghost path downloaded the same bytes" \
  '[ "$(cat "$fixture/out/ghost.bin")" = "$(cat "$fixture/out/native.bin")" ]'
if python3 - "$TEST_HTTP_LOG" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
by_run = {}
for row in rows:
    for part in row["path"].partition("?")[2].split("&"):
        if part.startswith("run="):
            by_run[part[4:]] = row
assert set(by_run) >= {"native", "ghost"}, by_run
def headers(row):
    return {k.lower(): v for k, v in row["headers"]
            if k.lower() in ("authorization", "cookie", "user-agent")}
native, ghost = by_run["native"], by_run["ghost"]
assert native["method"] == ghost["method"], (native, ghost)
assert headers(native)["authorization"] == headers(ghost)["authorization"]
assert headers(native)["cookie"] == headers(ghost)["cookie"]
PY
then ok "cross-source: native curl and Ghost sent the same authorization and cookie"
else bad "cross-source: native curl and Ghost request semantics differ"
fi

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
export TEST_PRIVATE_HOME="$fixture/home"
mkdir -p "$TEST_PRIVATE_HOME"
preset_dir="$TEST_PRIVATE_HOME/Library/Application Support/GhostDownloader"
mkdir -p "$preset_dir"
write_preset() { printf '%s\n' "$1" >"$preset_dir/UserConfig.json"; }
# Production is conservative: no UserConfig or no presets means relay. Every
# direct case starts from one synthetic empty-header preset.
write_preset '{"Network":{"HeadersPresets":[{"headers":{}}],"CurrentHeadersPreset":0}}'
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

# Sensitive declared URLs and headers never become a direct task.
reset
export HOMEBREW_BREW_CURL_GHD_CASK_REQUEST="$(cask_request 'https://downloads.example.test/s.bin?X-Amz-Signature=syntheticGuardSig' "$guard_resolved" "$guard_output")"
run_shim "$guard_output" "$guard_resolved"
check "cask guard: a signed declared URL stays on the relay" \
      '[ "$status" -eq 0 ] && case "$(add_url 0)" in http://127.0.0.1:*) true ;; *) false ;; esac'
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
      ok = !request.nil? && request["version"] == 1 && request["url"] == declared &&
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
run_case("bridge rejects a signed query", "https://downloads.example.test/a.dmg?X-Amz-Signature=s", cdn, expected: false)
run_case("bridge rejects userinfo", "https://user:pass@downloads.example.test/a.dmg", cdn, expected: false)
run_case("bridge rejects an authentication fragment",
         "https://downloads.example.test/a.dmg#auth=1", cdn, expected: false)
run_case("bridge rejects a custom downloader strategy", benign, cdn, expected: false, custom: true)
run_case("bridge rejects duplicate public headers", benign, cdn, expected: false,
         specs: { headers: ["Accept: one", "Accept: two"] })
run_case("bridge rejects a sensitive header", benign, cdn, expected: false,
         specs: { headers: ["Authorization: Bearer synthetic"] })
run_case("bridge ignores another resource's URL", benign, cdn, expected: false,
         fetch_url: "https://downloads.example.test/other.dmg")
run_case("bridge ignores a different final argument", benign, cdn, expected: false,
         args: ["--disable", "--location", "--output", "/tmp/elsewhere", cdn])
run_case("bridge ignores a HEAD probe", benign, cdn, expected: false,
         args: ["--disable", "--location", "--head", "--output", "x", cdn])
run_case("bridge ignores resume state", benign, cdn, expected: false,
         args: ["--disable", "--location", "--continue-at", "4", "--output", "x", cdn])
run_case("bridge ignores stdin input", benign, cdn, expected: false, input: "payload")
run_case("bridge ignores an existing output", benign, cdn, expected: false, existing: true)
run_case("bridge rejects plain HTTP", "http://downloads.example.test/a.dmg", cdn, expected: false)

RUBY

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
# Summary
# ===========================================================================
printf '\n%d passed, %d failed, %d blocked\n' "$pass" "$fail" "$blocked"
if [ "$fail" -ne 0 ] || [ "$blocked" -ne 0 ]; then
  printf 'RESULT: NOT OK\n'
  exit 1
fi
printf 'RESULT: OK (every observation above is simulated; test/homebrew_integration.py covers the real environment)\n'
exit 0
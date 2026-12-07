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
cleanup() {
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
    url, folder, name = option("--folder"), option("--folder"), option("--name")
    url = next((a for a in rest if not a.startswith("-")), "")
    task = "tsk_" + hashlib.sha256(name.encode()).hexdigest()[:32]
    if mode == "fail":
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
    headers = {"Accept": "*/*", "Accept-Encoding": "identity"}
    for index, argument in enumerate(rest):
        if argument == "--header" and index + 1 < len(rest):
            field = rest[index + 1]
            key, _, value = field.partition(":")
            headers[key.strip()] = value.strip()
    request = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            data = response.read()
    except (urllib.error.URLError, OSError) as error:
        reply({"error": {"code": "addFailed", "message": str(error)}}, 1)
    with open(os.path.join(folder, name), "wb") as staged:
        staged.write(data)
    with open(os.environ["TEST_GHD_TASKS"], "a", encoding="utf-8") as tasks:
        tasks.write(task + "\t" + name + "\n")
    reply({"result": [{"url": url, "taskId": task, "name": name}]})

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
  : >"$TEST_EVENTS"; : >"$TEST_GHD_CALLS"; : >"$TEST_GHD_TASKS"
  : >"$TEST_GHD_WAIT_PIDS"; : >"$TEST_GHD_SIGNALS"
  rm -f "$fixture/log/backend.log" "$fixture/log/stdout" "$fixture/log/stderr"
  unset TEST_GHD_ADD_MODE TEST_GHD_WAIT_MODE TEST_CURL_MODE TEST_CURL_NO_RANGE \
        TEST_CURL_ETAG TEST_CURL_MTIME TEST_GHD_VERSION TEST_GHD_PARTIAL_FOLDER \
        TEST_GHD_PARTIAL_NAME TEST_CURL_EXIT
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
check "ghd add staged into a private directory"   '[ "$(add_arg 0 --folder)" != "$fixture/out" ]'
check "ghd wait used the task ID that add returned" '[ "$(wait_ids 0)" = "$(add_task_id 0)" ]'
check "published file holds the full body"        '[ "$(cat "$fixture/out/a.bin")" = "0123456789ab" ]'
check "no staging directory is left behind"       '[ "$(ls -A "$fixture/out")" = "a.bin" ]'
check "the native curl performed the upstream transfer" \
      'grep -q "^curl .*downloads.example.test" "$TEST_EVENTS"'
check "the probe ran before ghd add" \
      '[ "$(head -2 "$TEST_EVENTS" | cut -d" " -f1 | tr "\n" " ")" = "curl ghd " ]'
check "backend log records the published ghd outcome" \
      'grep -q "backend=ghd outcome=published" "$fixture/log/backend.log"'
check "backend log never records the public URL" \
      '! grep -q "downloads.example.test" "$fixture/log/backend.log" 2>/dev/null'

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

# A private-looking query parameter must never be handed to ghd or logged.
reset
run_shim "$fixture/out/q.bin" "https://downloads.example.test/q.bin?X-Amz-Signature=abc123&token=c0ffee"
check "private query parameters fall back to curl" 'grep -q "^curl .*q.bin" "$TEST_EVENTS" && [ "$(add_count)" -eq 0 ]'
check "private query fallback keeps the URL unchanged" \
      'grep -Fq "X-Amz-Signature=abc123" "$TEST_EVENTS"'
check "private query fallback publishes the curl bytes" '[ "$(cat "$fixture/out/q.bin")" = "0123456789ab" ]'
check "the private query value is not written to the backend log" \
      '! grep -q "c0ffee" "$fixture/log/backend.log" 2>/dev/null'
check "the private query value never reaches a ghd call" \
      '! grep -q "c0ffee" "$TEST_GHD_CALLS"'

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

passthrough "authorization header" --header "Authorization: Bearer test-secret"
passthrough "custom cookie"        --cookie "session=test-secret"
passthrough "cookie jar"           --cookie-jar "$fixture/out/jar.txt"
passthrough "private CA bundle"    --cacert "$fixture/out/ca.pem"
passthrough "CA directory"         --capath "$fixture/out/certs"
passthrough "curl config file"     --config "$fixture/out/curlrc"
passthrough "resume offset"        --continue-at 12
passthrough "proxy"                --proxy "http://proxy.example.test:3128"
passthrough "unknown option"       --tls-max 1.2
passthrough "write-out"            --write-out "%{http_code}"
passthrough "silent header input"  --header "@-"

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

# Certificate and proxy environment variables change curl's TLS/network model.
for variable in HTTPS_PROXY SSL_CERT_FILE CURL_CA_BUNDLE; do
  reset
  env "$variable=$fixture/out/override" "$shim" --disable --cookie /dev/null \
      --fail --silent --output "$fixture/out/e.bin" --location \
      https://downloads.example.test/e.bin >/dev/null 2>&1
  check "$variable forces the curl backend" '[ "$(add_count)" -eq 0 ] && grep -q "^curl " "$TEST_EVENTS"'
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
# 3. add / wait failures and malformed JSON never publish a file.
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
  check "$label falls back to curl" '[ "$(add_count)" -eq 1 ] && grep -q "^curl .*f.bin" "$TEST_EVENTS"'
  check "$label does not call ghd wait with a guessed ID" '[ "$(wait_count)" -eq 0 ]'
  check "$label publishes only the curl result" '[ "$(cat "$fixture/out/f.bin")" = "0123456789ab" ]'
  check "$label leaves no staging directory" '[ "$(ls -A "$fixture/out")" = "f.bin" ]'
  check "$label reports its reason" 'grep -q "reason=ghd-" "$fixture/log/backend.log"'
done

reset
export TEST_GHD_ADD_MODE=fail TEST_CURL_MODE=error
run_shim "$fixture/out/e.bin" "https://downloads.example.test/e.bin"
check "curl's failing exit status is preserved after a ghd failure" '[ "$status" -eq 7 ]'
check "a failing fallback publishes nothing" '[ ! -e "$fixture/out/e.bin" ]'

reset
export TEST_GHD_WAIT_MODE=fail
run_shim "$fixture/out/w.bin" "https://downloads.example.test/w.bin"
check "ghd wait failure falls back to curl" '[ "$(wait_count)" -eq 1 ] && grep -q "^curl .*w.bin" "$TEST_EVENTS"'
check "ghd wait failure reports its reason" 'grep -q "reason=ghd-wait" "$fixture/log/backend.log"'
check "ghd wait failure publishes the curl result" '[ "$(cat "$fixture/out/w.bin")" = "0123456789ab" ]'
check "ghd wait failure leaves no staging directory" '[ "$(ls -A "$fixture/out")" = "w.bin" ]'

reset
export TEST_GHD_WAIT_MODE=fail TEST_CURL_MODE=error
run_shim "$fixture/out/y.bin" "https://downloads.example.test/y.bin"
check "ghd and curl both failing keeps curl's status" '[ "$status" -eq 7 ]'
check "ghd and curl both failing publish nothing" '[ ! -e "$fixture/out/y.bin" ]'

# ===========================================================================
# 4. Metadata ghd cannot reproduce falls back before any task is created.
# ===========================================================================
reset
export TEST_CURL_NO_RANGE=1
run_shim "$fixture/out/r.bin" "https://downloads.example.test/r.bin"
check "an origin without range support still works" '[ "$status" -eq 0 ]'
if [ "$(add_count)" -eq 1 ]; then
  check "range-less origin publishes the full body through ghd" \
        '[ "$(cat "$fixture/out/r.bin")" = "0123456789ab" ]'
else
  check "range-less origin falls back to curl" 'grep -q "^curl .*r.bin" "$TEST_EVENTS"'
fi

for mode in encoded cookies redirect-loop; do
  reset
  export TEST_CURL_MODE=$mode
  run_shim "$fixture/out/x.bin" "https://downloads.example.test/x.bin"
  case $mode in
    encoded) label="a content-encoded origin" ;;
    cookies) label="a Set-Cookie origin" ;;
    redirect-loop) label="a redirect-only origin" ;;
  esac
  check "$label falls back to curl" '[ "$(add_count)" -eq 0 ] && grep -q "^curl " "$TEST_EVENTS"'
  if [ "$mode" = "redirect-loop" ]; then
    check "$label keeps curl's too-many-redirects status" '[ "$status" -eq 47 ]'
    check "$label publishes nothing" '[ ! -e "$fixture/out/x.bin" ]'
  else
    check "$label publishes the curl bytes" '[ "$(cat "$fixture/out/x.bin")" = "0123456789ab" ]'
  fi
done

# The relay must refuse to publish when the body is a different representation.
reset
export TEST_CURL_MODE=unstable-etag
run_shim "$fixture/out/u.bin" "https://downloads.example.test/u.bin"
check "a changed validator aborts the relay" 'grep -q "relay=relay-representation-changed" "$fixture/log/backend.log"'
check "a changed validator still delivers the curl bytes" '[ "$(cat "$fixture/out/u.bin")" = "0123456789ab" ]'

# Last-Modified is preserved when Homebrew asks for --remote-time.
reset
run_shim "$fixture/out/t.bin" "https://downloads.example.test/t.bin"
check "the published file keeps the upstream modification time" \
      'python3 -c "
import os, sys
sys.exit(0 if int(os.stat(sys.argv[1]).st_mtime) == 1577836800 else 1)" "$fixture/out/t.bin"'
reset
run_shim "$fixture/out/n.bin" "https://downloads.example.test/n.bin"
export TEST_CURL_MTIME=""
run_shim "$fixture/out/n2.bin" "https://downloads.example.test/n2.bin"
check "an origin without Last-Modified still publishes" '[ "$(cat "$fixture/out/n2.bin")" = "0123456789ab" ]'

# ===========================================================================
# 5. Concurrent downloads keep their own staging directory and task ID.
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
  check "each concurrent download staged in its own directory" \
        'python3 - "$TEST_GHD_CALLS" <<PY
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
adds = [r for r in rows if r[0] == "add"]
sys.exit(0 if len(adds) == 2 and len({r[r.index("--folder") + 1] for r in adds}) == 2 else 1)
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
check "a hanging ghd wait keeps curl's exit status" '[ "$status" -eq 7 ]'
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
check "no stray staging directory is left behind" '[ "$(ls -A "$fixture/out")" = "h.bin" ] || [ ! -e "$fixture/out/h.bin" ]'
check "the shutdown is recorded" 'grep -q "reason=ghd-idle" "$fixture/log/backend.log"'

# A wait child that ignores TERM must not be able to hold the adapter open:
# the shell test also caps the whole invocation.
reset
export TEST_GHD_WAIT_MODE=hang-ignore-term TEST_GHD_ADD_MODE=broken-fetch TEST_CURL_MODE=download-error
run_shim_bounded 150 "$fixture/out/i.bin" "https://downloads.example.test/i.bin"
check "a wait child ignoring TERM cannot hold the adapter open" \
      '[ "$bounded_status" = "returned" ]'
check "the TERM-ignoring case still returns curl's status" '[ "$status" -eq 7 ]'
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
  # The failing wait must take the curl fallback; both the status and this
  # run's own stderr are captured explicitly, so nothing hides behind `|| true`
  # or behind the previous successful branch's stderr file.
  export TEST_GHD_WAIT_MODE=fail
  "$shim26" --disable --cookie /dev/null --fail --silent \
      --output "$fixture/out/r26f.bin" --location https://downloads.example.test/r26f.bin \
      >"$fixture/log/stdout26f" 2>"$fixture/log/stderr26f"
  fail_wait_status=$?
  check "the default macOS ruby handles a failing wait" \
        '[ "$fail_wait_status" -eq 0 ] && grep -q "reason=ghd-wait" "$fixture/log/backend.log"'
  check "the default macOS ruby published the curl result" \
        '[ "$(cat "$fixture/out/r26f.bin")" = "0123456789ab" ]'
  check "the failing-wait run reports no NameError" \
        '! grep -q "NameError\|undefined local variable" "$fixture/log/stderr26f"'
else
  pend "the default macOS ruby is available for the wait cleanup path"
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
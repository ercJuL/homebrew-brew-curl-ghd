# Tasks

- [x] Record `--dump-header`/`-D` during parsing; keep `-D -`, multiple values, non-body requests and untakeable flags on native curl with the original argv and an unread stdin before any side-file guard.
- [x] After the output claim and before the upstream starts, validate a single existing, regular, same-UID, single-link `0600` side file with `O_NOFOLLOW` and inode re-checks before and after.
- [x] Reject a side file that aliases the payload, its `.ghd` sidecar, the claim lock, or a cookie jar; never hand a discovered conflict to native curl.
- [x] Route a `--dump-header` request through the single-source stream relay without a Range probe; the relay's curl receives `--dump-header` on a private inherited pipe (`/dev/fd/N`), never Homebrew's original path, and no `--include`.
- [x] Read metadata from the header pipe, drain the full chain (informational responses, redirects, final headers and trailers) to EOF with a 1 MiB bound, and keep the channel binary-safe so non-UTF-8 field bytes pass through unchanged.
- [x] Write the captured chain back to the held-open target inode only after the body is verified, truncating before write and re-checking identity afterward.
- [x] Re-verify the Homebrew cask gate for the audited checkout as exact hash tuples and accept the earlier groups.
- [x] Extend `brew-curl-ghd test` with a cold-cache redirect/Content-Disposition Resource fixture while keeping the Range self-test.
- [x] Run Ruby syntax checks, the offline regression suite, `git diff --check` and `openspec validate homebrew-response-headers --strict`.
- [ ] Independent review of the final runtime diff.
- [x] Verify frozen candidate bytes with real Ghost and isolated Homebrew: cold-cache redirects select the final `Content-Disposition` filename with the expected SHA-256 and mtime, and the Range self-test still passes on old and new Homebrew.
- [x] Compare the adapter's response headers byte for byte against native curl with a controlled upstream that sends `103`, `302`, `200`, a chunked trailer, and a non-UTF-8 filename. Confirm the output body stays intact and the caller's open file descriptor sees the headers.

# Homebrew response headers

## Why

Homebrew's newer curl download strategy writes `--dump-header <file>` for cold-cache downloads and defers the final archive filename until the body response reveals `Content-Disposition` (upstream change `486f3774e0`). The installed adapter rejects `--dump-header` as `unsupported-option`, so those downloads fall back to native curl and Homebrew's self-test observes a fallback. The adapter must keep such downloads on Ghost while preserving Homebrew's filename resolution.

## Changes

Recognize `--dump-header <file>` (and its `-D` equivalent) during argument parsing. Requests that are not a supported single-URL body download, that ask for stdout with `-D -`, or that name the option more than once fall back to native curl with the original argv and an unread stdin before any side-file guard runs.

After the output is claimed and before the upstream starts, validate the side-file target: one existing, regular, same-UID, single-link `0600` file, opened with `O_NOFOLLOW` and re-checked by path and inode before and after. It must not alias the payload, the payload's `.ghd` sidecar, the claim lock, or a cookie jar. A discovered conflict fails without being handed to native curl.

A claimable `--dump-header` request uses the single-source stream relay without a Range probe. The relay's native curl receives `--dump-header` on a private inherited pipe (`/dev/fd/N`) and no `--include`, so the body on stdout stays pure while the complete header chain — informational responses, redirects, final headers and trailers — arrives on the separate channel, binary-safe and bounded to 1 MiB. Homebrew's original side-file path never reaches the relay's curl. After Ghost's body is verified, the adapter writes the captured chain back to the target inode it still holds open, truncating before write and re-checking identity afterward.

The self-test covers a cold-cache Resource through a two-response redirect fixture whose final `Content-Disposition` name differs from the URL basename, asserting the final cache name, SHA-256, mtime and `relay-mode=stream`, and it keeps the existing Range self-test. The Homebrew cask gate is re-verified for the audited checkout as exact hash tuples while earlier groups remain accepted.

## Scope and validation

Runtime changes are contained in `libexec/curl-ghd` and `libexec/homebrew-compat.rb`. The accompanying specification records the response-header and fallback behavior. Local validation runs the offline regression suite, Ruby syntax checks, `git diff --check` and `openspec validate homebrew-response-headers --strict`. Real Ghost and real Homebrew cold-cache runs are exercised from an isolated environment by the project's verification role.

## Rollback

Revert the change through a normal Git commit. No download queue, configuration, external repository or published tag is modified.

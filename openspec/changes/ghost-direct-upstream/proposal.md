# Ghost direct upstream

## Why

GHCR bottle blobs, origin-authenticated files and signed URLs currently leave Ghost with a short-lived loopback task URL. The adapter should give Ghost a usable HTTPS upstream while keeping origin credentials within their original scope.

## Changes

Prefer a direct upstream for these requests and their combinations. Preserve signed URL bytes and repeated CLI header arguments, the requested output name, task-specific wait, output ownership checks and the original GHCR SHA-256. For authenticated requests, Ghost's current worker can reattach task headers to a redirected effective URL. Therefore never submit caller credentials to Ghost: use Homebrew's already resolved HTTPS URL after its header stripping, or resolve one unsigned origin request with a single non-following HEAD (or, for a GHCR blob where a live HEAD returns 200 without a Location, a bounded one-byte non-following GET that discards the body) and require an HTTPS signed Location. Submit the CDN URL with only public headers. This is an explicit deviation from submitting the original GHCR blob URL, necessary to retain credential scope.

Fail with a redacted reason before add when a request cannot retain its semantics. In particular, the current CLI cannot return actual GET response headers, represent duplicate field names, constrain per-task redirect protocols, or consume a one-use URL exactly once. Do not fabricate metadata, relay these requests silently, replay a signed link, or redownload after add. Existing ordinary relay and curl routes remain available outside this scope.

The Cask bridge must not resurrect headers removed by Homebrew. Signed Casks can use the existing metadata-based filename path when equivalent; explicit response-header requests remain unsupported for direct downloads. Ghost receives complete signed URLs; argv, task persistence and GUI history can retain them. Strict disk-preset checks reduce accidental header inheritance but cannot attest to live GUI configuration. Ghost retains its own TLS and redirect settings.

Ghost version checks are removed. Enable/status require a usable executable and the existing-instance guard; the self-test exercises add/wait without a version whitelist.

## Validation

Run both Ruby syntax checks, OpenSpec strict validation, git diff whitespace checks and isolated fake-credential safety regressions. Record the distinction between simulated CLI contracts, installed HTTP worker source inspection and real Ghost transfers; no real transfer is part of this change.

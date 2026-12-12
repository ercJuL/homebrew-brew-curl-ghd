# Ghost direct upstream

## ADDED Requirements

### Requirement: Prefer a direct HTTPS upstream for protected files

The adapter SHALL route GHCR blobs, authenticated downloads and reusable signed URLs, including overlaps, to Ghost using a real upstream URL when it can preserve request semantics safely. It SHALL NOT silently relay their bodies. Unsupported cases SHALL fail with a redacted reason.

#### Scenario: Authenticated GHCR bottle
- **WHEN** a GHCR blob uses origin credentials, including Homebrew's stdin header input
- **THEN** the adapter uses an already resolved HTTPS upstream or a single unsigned-origin metadata request (a bounded one-byte GET for a GHCR blob, a HEAD otherwise) to obtain a signed HTTPS Location, submits that exact URL without caller credentials, waits on the returned task ID and verifies the original blob SHA-256.

#### Scenario: Authentication cannot be scoped safely
- **WHEN** there is no usable HTTPS signed Location or a source would need credential forwarding through Ghost redirects
- **THEN** the adapter fails before add without exposing URL, headers or CLI error text, and does not use a relay or native body fallback.

#### Scenario: Reusable signed URL
- **WHEN** a signed URL requires no non-public source headers and no response-header side file
- **THEN** its original encoding, query ordering, repeated keys and values reach Ghost unchanged without an adapter probe or replay; Ghost's own range probes and retries remain explicitly documented.

### Requirement: Keep credentials within origin scope

The adapter SHALL NOT send caller authorization, cookies, proxy authorization or arbitrary source headers to Ghost. Origin resolution SHALL make one non-following request without automatic retry and without contacting the signed destination: a HEAD with no body, except for an unsigned GHCR blob, where a bounded one-byte GET with discarded output is required.

#### Scenario: Cross-origin Cask resolution
- **WHEN** Homebrew has resolved a Cask to another HTTPS origin and removed caller headers
- **THEN** the bridge retains the resolved URL and never restores the removed headers or the authenticated original request.

#### Scenario: Header files and stdin
- **WHEN** a supported body request supplies -H, --header, @file or @- fields
- **THEN** the adapter reads them only after committing to handling the request, validates a bounded HTTP-field list and fails on duplicate names, unsafe framing, conditional/range semantics or proxy credentials; unsupported curl requests retain unread stdin.

#### Scenario: GUI header presets
- **WHEN** a direct request is prepared
- **THEN** missing, untrusted, ambiguous or unaudited disk presets prevent protected direct submission; audited selected keys are overridden per task, secrets are never copied to argv, and documentation states that the disk snapshot cannot prove live GUI state.

#### Scenario: Public header duplication
- **WHEN** a request supplies repeated fields that are themselves public
- **THEN** an unprotected request retains its existing relay path; a protected request fails before add because Ghost's dictionary cannot preserve both values.

### Requirement: Preserve response and output semantics

The adapter SHALL retain output claims, same-inode/owner checks, exact requested filename, same-ID wait, GHCR SHA-256 and final failure behavior. It SHALL NOT invent response metadata or issue a second signed request to recover it.

#### Scenario: Actual response headers unavailable
- **WHEN** a protected direct request asks for --dump-header or an unsupported redirect policy
- **THEN** it fails before add, leaves the header target untouched, and never substitutes HEAD metadata for the GET response.

#### Scenario: One-use or session-dependent request
- **WHEN** the request explicitly requires one-use delivery, cookies, a cookie jar or conditional/range semantics that Ghost's probe/worker cannot preserve
- **THEN** it fails before contacting the signed target or submitting a task.

#### Scenario: Failure after task submission
- **WHEN** add, result parsing, wait, naming, output verification or checksum fails
- **THEN** the adapter returns a nonzero non-retry status, does not redownload, and leaves payloads, sidecars and foreign claims in place.

### Requirement: Use Ghost capability without version gating

Enable and status SHALL require an executable ghd and the existing-instance guard without invoking --version or accepting/rejecting version strings. The self-test SHALL exercise the actual add/wait path.

#### Scenario: An executable ghd has an unfamiliar version
- **WHEN** the configured CLI exists and is executable
- **THEN** no version query blocks enable or status; missing executables, unavailable instances and unknown Homebrew write points remain guarded.

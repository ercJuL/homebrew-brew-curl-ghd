# Homebrew response headers specification

## ADDED Requirements

### Requirement: Response-header side-file validation

The adapter MUST recognize `--dump-header <file>` and `-D <file>` during parsing and claim a side file only after the request is confirmed as a supported single-URL body download and its output is claimed. It MUST claim a single, existing, regular, same-UID, single-link, private file, open it with `O_NOFOLLOW`, and re-check its path and inode before and after. It MUST reject a target aliasing the output, the `.ghd` sidecar, the claim lock, or a cookie jar before any body is fetched.

#### Scenario: Valid side file is claimed

- **WHEN** a cold-cache request names one existing `0600` regular side file owned by the user
- **THEN** the adapter opens it with `O_NOFOLLOW` and proceeds with the Ghost transfer

#### Scenario: Swapped or widened side file fails

- **WHEN** the side-file path is replaced, relinked, or its inode changes between the open and a later check
- **THEN** the transfer fails nonzero and does not start a second download

#### Scenario: Aliased side file fails before the origin

- **WHEN** the side-file path is the same file as the output, its sidecar, the claim lock, or a cookie jar
- **THEN** the adapter fails before contacting the origin and never hands a discovered conflict to native curl

### Requirement: Single-source stream with header capture

A claimable `--dump-header` request MUST use the single-source stream relay without a Range probe. The relay's curl MUST receive `--dump-header` only on a private inherited pipe, never Homebrew's original path, and no `--include`. The adapter MUST capture the complete chain on a binary-safe, bounded channel and expose it only after the body completes. Header values MUST NOT be logged.

#### Scenario: Full redirect chain is captured

- **GIVEN** the origin responds with a redirect and then a final body response
- **WHEN** the single-source stream completes
- **THEN** the captured headers contain the redirect status line and block followed by the final status line and block

#### Scenario: Body is fetched once

- **WHEN** a `--dump-header` download runs through Ghost
- **THEN** the native curl upstream performs one body GET and the adapter sends no Range probe

#### Scenario: Informational responses and trailers are preserved

- **GIVEN** the origin sends an informational response before the final response and a trailer after a chunked body
- **WHEN** the single-source stream completes
- **THEN** the captured chain contains the informational block, the final block, and the trailer, and the body never contains trailer bytes

#### Scenario: Non-UTF-8 header bytes pass through unchanged

- **GIVEN** the response chain contains header field bytes outside UTF-8
- **WHEN** the adapter captures and writes back the chain
- **THEN** every byte matches the native curl `--dump-header` output
#### Scenario: Header values stay private

- **WHEN** the response chain contains sensitive or temporary header values
- **THEN** no header value is written to the adapter log or Ghost argv

### Requirement: Verified header publication

The adapter MUST write the captured response chain to the side-file inode it holds open only after the Ghost output has been verified. The write MUST rewind and truncate the file, then re-check the path and inode. A failure during or after the write MUST return nonzero without deleting the output or starting a second download.

#### Scenario: Homebrew reads the same inode

- **GIVEN** Homebrew holds an open `Tempfile` whose path was passed as `--dump-header`
- **WHEN** the adapter writes the captured headers to that inode
- **THEN** Homebrew's read of the same path observes the full redirect chain and final `Content-Disposition`

### Requirement: Native curl fallback preserves semantics

For a request the adapter cannot keep on Ghost, including stdout `-D -`, multiple `--dump-header`, a missing output, resume state, or an unsupported option, the adapter MUST fall back to native curl with the original argv and an unread stdin. A fallback MUST NOT rewrite the `--dump-header` argument, and native curl MUST receive the caller's original side-file path.

#### Scenario: Unsupported combination falls back

- **WHEN** the request uses `-D -` or names more than one `--dump-header`
- **THEN** native curl performs the request with the original arguments and stdin untouched

### Requirement: Homebrew self-test covers deferred filenames

The `test` command MUST exercise a cold-cache Resource through a fixture that redirects twice and whose final response names a `Content-Disposition` filename different from the final URL basename. The self-test MUST assert the resolved cache name, the body SHA-256, the mtime, and `relay-mode=stream` for the body download; the metadata HEAD may still fall back to native curl. It MUST keep the existing Range self-test for earlier Homebrew behavior.

#### Scenario: Final cache name follows Content-Disposition

- **GIVEN** a Resource whose URL redirects and whose final response discloses a different filename
- **WHEN** the Resource is fetched with a cold cache
- **THEN** the cached download is named from the final `Content-Disposition` and its SHA-256 and mtime match the fixture

### Requirement: Audited cask gate tuples

The cask bridge gate MUST verify the clean cask file, the curl download strategy, `downloadable.rb` and `utils/curl.rb` as one exact hash tuple from the audited list, and MUST NOT accept hashes combined across different audited tuples. The audited list MUST include the Homebrew checkout under test and the previously accepted checkouts.

#### Scenario: Audited checkout is accepted

- **WHEN** the current Homebrew files match one audited tuple
- **THEN** the cask bridge is considered compatible

#### Scenario: Cross-group hashes are rejected

- **WHEN** files match hashes drawn from different audited tuples
- **THEN** the cask bridge reports the checkout as unverified

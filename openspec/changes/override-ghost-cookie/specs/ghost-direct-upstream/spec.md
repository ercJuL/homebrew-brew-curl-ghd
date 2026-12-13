## ADDED Requirements

### Requirement: Override the selected Cookie preset for direct downloads

For a single valid Cookie field in the selected preset, the adapter SHALL pass exactly one empty header value to `ghd add`, using the preset key's original spelling. The adapter SHALL NOT copy the preset Cookie value into CLI arguments or logs. The documentation SHALL explain that the running Ghost preset can differ from the selected preset on disk, so an override based on disk may miss the runtime key.

#### Scenario: Protected download with a preset Cookie

- **GIVEN** the selected preset has a single valid Cookie key in any letter case, with a default, custom, or empty value
- **WHEN** a protected download meets the other direct conditions
- **THEN** `ghd add` receives one empty header under that exact key spelling, replacing the value when the running preset uses that key
- **AND** digest verification still applies

#### Scenario: Selected preset has no Cookie

- **WHEN** an otherwise eligible direct download uses a valid preset that has no Cookie key
- **THEN** the adapter follows the existing preset handling policy without adding a Cookie header

#### Scenario: Invalid presets or caller Cookie headers

- **GIVEN** the selected preset is malformed, contains duplicate keys or an unsafe field such as `Authorization`, or the caller supplies a Cookie header
- **WHEN** the request asks for a protected direct download
- **THEN** the adapter refuses before `ghd add` and passes no sensitive value to Ghost

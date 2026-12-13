## ADDED Requirements

### Requirement: Publish tested versions

The workflow SHALL publish only a strictly increasing stable source VERSION on trusted main pushes after both platform CI jobs succeed.

#### Scenario: Version bump

- **WHEN** a tested main push tip increases VERSION
- **THEN** the tag targets that tested source, Formula pins that exact revision, and a stable Release is published

#### Scenario: No bump or unsuccessful CI

- **WHEN** a pull request, unchanged VERSION, generated Formula update, or unsuccessful platform check is processed
- **THEN** there is no publication

### Requirement: Preserve repository integrity

A retry SHALL resume matching partial work and refuse conflicting tags or releases, newer stable versions, stale branch writes, and malformed version data. The Formula commit SHALL change only its tag, revision, and version and SHALL be conditional on main still pointing to the tested source.

#### Scenario: Rerun a partial publication

- **WHEN** the remote artifacts already created match the intended version and revision and main is still at the source or its exact generated Formula commit
- **THEN** the remaining steps complete without creating a duplicate tag, commit, or Release

#### Scenario: Main advances during publication

- **WHEN** main advances before the Formula commit is applied
- **THEN** the branch update is rejected and the other commit is preserved

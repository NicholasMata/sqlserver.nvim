# Releasing sqlserver.nvim

Complete repository preparation and the automated and manual checks for the
target version before promotion. Include the manual checks listed for that
version in addition to the core loop.

A release candidate may be published after the automated acceptance checks
pass. Use the candidate period to complete the manual pass and fix
release-blocking defects. Promote the latest candidate to a stable release
when repository preparation and acceptance checks pass.

## Release branches

`main` represents the latest released state. `next` integrates work for the
next release, and ordinary pull requests target `next`. The active
`Unreleased` changelog is therefore maintained on `next`, not `main`.

Prepare and validate a release on `next`. Use its `Unreleased` changelog entries
to draft GitHub release notes. A draft pull request from `next` to `main` can
track release work. Mark it ready for review once repository preparation and
acceptance checks pass. After promotion, tag the merge commit on `main` and
publish the GitHub release. After publication, remove the shipped entries from
`CHANGELOG.md` on `next` and update its comparison link to the published tag.
Keep entries intended for later releases and retain the `Unreleased` section.

Complete the release pull request with a merge commit. Do not squash or rebase
the promotion: `main` must retain the exact commits and pull request
associations accumulated on `next`.

When promoting a candidate already released from `main`, prepare the stable
release on `main`. Review all changes since the candidate, update the release
documentation, and tag the final clean commit after acceptance passes. If
`next` already contains work for a later release, keep that work on `next`.
After publication, merge `main` into `next` with a merge commit and preserve
its pending changelog entries. Keep the candidate tag and GitHub prerelease.

An urgent fix for the currently released version may target `main` directly.
Release that fix promptly and merge `main` into `next` so the branches do not
diverge. Do not rebase `next`, because doing so rewrites commits already
associated with merged pull requests.

## Release identity

- Use `v<version>` for the Git tag, such as `v1.0.0-rc.3`.
- Use `<version>` for the GitHub release title, such as `1.0.0-rc.3`.
- Use `sqlserver.nvim v<version>` for the annotated tag message.
- Mark release candidates as GitHub prereleases. Do not mark a stable release
  as a prerelease.

## Release notes

Write curated, user-facing release notes instead of publishing a raw commit
list. `CHANGELOG.md` tracks unreleased changes; GitHub Releases is the published
release history. Include all user-visible changes from the shipped changelog
entries in the release notes. When promoting a release candidate to stable,
also summarize the candidate series using its published GitHub release notes.

Follow this structure and omit any empty section:

```markdown
A short paragraph describing the release's overall purpose.

## Highlights

- Three to seven of the most important user-facing changes.

## Added

- New capabilities not already covered by the highlights.

## Changed

- Behavior, defaults, dependencies, or workflow changes.

## Fixed

- User-visible defects corrected by the release.

## Testing

- Important automated and manual validation completed for the release.

See the [full comparison](COMPARISON_URL) for implementation details.
```

Keep `Highlights` selective and avoid repeating its details in the remaining
sections. Include internal work only when it affects compatibility, reliability,
or contributors. The `Testing` section must describe checks that were actually
completed rather than offer a general assurance.

## Repository preparation

- [ ] Finalize the dated changelog and prepare GitHub release notes from the
  shipped `Unreleased` entries and any published release candidates.
- [ ] Confirm `README.md`, configuration, usage, public API, and migration
  documentation match the release.
- [ ] Gather any screenshots or recordings required for the release review.
- [ ] Update the commented `version` in the README installation example to the
  release tag so users can opt into an exact, reproducible pin.

## Promotion and publication

- [ ] For a new release prepared on `next`, merge it into `main` with a merge
  commit. For promotion of a candidate already on `main`, review changes since
  the candidate and prepare the stable release directly on `main`.
- [ ] Create an annotated `v<version>` tag from the final clean release commit on
  `main` only after CI and the manual acceptance pass.
- [ ] Publish the stable version as the latest GitHub release. Preserve the
  existing candidate releases.
- [ ] Merge any direct release changes on `main` into `next` with a merge
  commit, preserving work intended for later releases.
- [ ] After publishing the GitHub release, remove only its shipped entries
  from `CHANGELOG.md` on `next` and update the comparison link. Preserve entries
  intended for later releases.

## Automated acceptance

- [ ] Formatting and unit tests pass on Linux, macOS, and Windows.
- [ ] The Docker-backed SQL Server integration suite passes on Linux.
- [ ] CI confirms headless Neovim and SQL Tools Service processes are gone when
  integration tests finish.
- [ ] The repository contains no credentials, local queries, test state, or
  generated service binaries.

Run the complete local check with Docker Desktop running:

```sh
make format-check
make test-unit
make test-integration-local
git diff --check
git status --short
```

## Manual core-loop acceptance

Confirm the following workflows interactively from a fresh Neovim data
directory. Maintainer confirmation is sufficient; summarize completed manual
validation briefly in the release notes. An existing candidate pass can be used
for stable promotion when the plugin code and dependencies are unchanged.
Repeat affected checks when either changes.

1. Start Neovim and confirm the pinned SQL Tools Service installs once without
   replacing a valid installation on the next start.
2. Create a query buffer and connect with a profile whose password comes from
   an environment variable. Confirm status reaches `Ready`, the winbar shows
   the expected identity, long server names truncate cleanly in a narrow
   window, and no secret is present in `:messages`, Activity, or the LSP log.
3. Open Connection Information with its command and mapping. Verify its server
   metadata, local mappings, adaptive height, database-switch update,
   disconnected state, and cleanup when the owning SQL buffer is deleted.
4. Open Activity and confirm it contains chronological operations, messages,
   durations, warnings, and errors without duplicating connection metadata.
5. Verify completion, diagnostics, hover, signature help, definition lookup,
   and formatting in the connected database.
6. Execute the current statement, a visual selection, and the complete buffer.
   Confirm multiple result sets, SQL messages, partial success, zero-row
   results, truncation indicators, and result navigation.
7. Exercise slow and failed connection, query, result-loading, object-script,
   and export operations. Confirm progress remains accurate and no empty or
   partially initialized buffer is displayed.
8. Export a result to CSV, JSON, XML, and XLSX. Verify their saved values and
   the XLSX archive integrity.
9. Start and cancel a long-running query. Confirm the server operation stops
   and the workspace returns to `Ready`.
10. Exercise Find Query and Object Definition with both the default selector
    and Snacks. Search tables, views, procedures, scalar functions, and
    table-valued functions, then open runnable queries and editable definitions.
11. In Object Explorer, expand and collapse nodes, preserve the cursor while
    navigating, search loaded nodes, run and cancel Search All, use contextual
    query and definition actions, and verify permission-limited nodes fail
    without corrupting the tree.
12. Switch databases, disconnect, reconnect, delete a connected buffer, and
    exit Neovim. Confirm no SQL Tools Service process remains. Exercise invalid
    credentials, TLS rejection, an unreachable server, and an
    invalid service executable. Confirm each produces a distinct, secret-safe
    error and leaves Neovim usable.

The manual pass verifies the buffers, notifications, status presentation, and
interactive flow a user will experience.

## Additional manual acceptance for 1.1.0

Use a disposable test database for the following checks. Track delivery in the
[1.1.0 milestone](https://github.com/NicholasMata/sqlserver.nvim/milestone/1)
and record manual results in [release PR #50](https://github.com/NicholasMata/sqlserver.nvim/pull/50).

- [ ] **Edit Data.** Run a single-table query that projects its declared primary
  key and open `:SQLServer EditData` from the result. Stage a cell update, a row
  insert, and a row deletion. Check their distinct markers and the pending
  count, then revert and restage a change. Generate SQL and confirm an unsaved,
  editable buffer uses the source connection and database. Verify the UPDATE
  and DELETE predicates use the declared key and the database stays unchanged
  while the script is under review. Confirm the original result remains
  available for export. Verify updates and deletes are unavailable for a table
  with duplicate rows and no primary key. Cancel script generation and confirm
  pending changes remain.
- [ ] **Execution plans.** Capture an estimated plan for a statement with a
  measurable side effect and verify the statement has no effect. Capture its
  actual plan and verify it runs once. Open the retained XML in Neovim and
  export the original as `.sqlplan`. Move between retained plans and result
  sets and return to the query with `:SQLServer ShowQuery`.
- [ ] **Result-cell inspection.** Open a native XML value and a JSON text value
  from retained results. Verify the float and regular buffer use the correct
  filetype, and toggle configured formatting and raw content. Copy the full
  original value from a clipped grid cell, including multiline Unicode text.
  Confirm SQL NULL, an empty value, and content beyond the service's storage
  limit each get distinct feedback. Close a reused inspection window and
  confirm it restores its prior buffer and cursor.
- [ ] **SQL Agent.** From a user database, open Jobs and Alerts in Object
  Explorer. Inspect job steps, schedules, and searchable history. Find an
  alert without a linked job, open its properties, and verify trigger,
  response, and activity details. Confirm the context actions are read-only
  and a failed refresh preserves the last successful list.
- [ ] **Result navigation.** Hide the source query of an older result and
  confirm its winbar shows the hidden indicator. Run `:SQLServer ShowQuery`
  to restore it in the original window. Close that window and repeat to
  verify it is recreated according to the configured split preference. Check
  that newer results and retained execution history stay available.

### Manual pass record

Copy this record into the release PR and fill it in after running the checks.

| Field | Value |
| --- | --- |
| Date | |
| Maintainer | |
| Commit checked | |
| Operating system | |
| Neovim version | |
| SQL Tools Service version | |
| SQL Server version | |
| Core-loop result | |
| 1.1.0 feature results and review media | |

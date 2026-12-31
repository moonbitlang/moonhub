# PR code version audit

Run from the checkout before cutting a release. Python 3 and Git suffice.

```sh
python3 scripts/pr-sha-audit.py
python3 scripts/pr-sha-audit.py --list > /tmp/pr-sha-audit.tsv
```

The second command emits one row per occurrence with path, line, column,
pattern, classification and source text, then the totals. It runs the same
checks. The inventory uses `git ls-files --cached --others --exclude-standard`
and reads working files, including dotfiles, tests, documentation, generated
interfaces and untracked sources. It skips missing files, symlinks, binary
files containing NUL, the scanner with its negative examples, and this report.

## Findings

| Pattern or surface | Upgrade input | Legacy link | Non-code version | Residual dependency |
|---|---:|---:|---:|---:|
| `merge_revision` | 34 | 0 | 0 | 0 |
| `current_version` including case and separator variants | 20 | 0 | 22 | 0 |
| `RevisionVersion`, `mr.version`, `revision.version` and property variants | 0 | 0 | 0 | 0 |
| Old ref prefixes including `refs/moonhub/mr/` | 12 | 0 | 0 | 0 |
| `--version` | 5 | 0 | 92 | 0 |
| Browser source, browser tests, Web integration tests and server-rendered views | 11 | 11 | 463 | 0 |
| Collaboration, database collaboration, API, MCP, HTTP test helpers and CLI fields | 37 | 3 | 635 | 0 |
| Other form names, queries and script payloads | 4 | 0 | 87 | 0 |
| **Total** | **123** | **14** | **1299** | **0** |

The first five patterns apply throughout the tree and take precedence over
overlapping field matches. Counts include multiple tokens on one line.
The remaining patterns deliberately include unrelated resource versions so
a new unqualified field such as a hidden input cannot silently pass.

* **Upgrade input** covers the frozen schema 87 bootstrap and migration,
  preflight, Git conversion, synthetic recovery fixtures, benchmark-only reads of the old checkout,
  upgrade fixtures and compatibility checks that reject obsolete writes or
  verify that old fields and refs disappeared. The permission-denied API
  and MCP fixtures also send old request bodies. A denial alone proves
  authorization. Separate review and tool decoding tests exercise rejection.
* **Legacy link** covers the sealed historical lookup, read-only redirects,
  tests and earlier browser drafts. The browser compares the redirected
  coordinates with the expected user-scoped range before copying a draft.
  The service returns an error for missing mappings.
* **Non-code version** includes metadata edits, discussion state, comment
  identity, saved range activity IDs, deployment policies, variables, mirrors, secrets, webhooks,
  binaries, font licenses and protocol versions. Root `--version` stops parsing before
  dispatch. PR delete-comment and restore-comment use the selected comment's
  own value. The code viewer also has an independent redraw counter.
* **Residual dependency** blocks acceptance. Four successful-path fixtures
  used a numbered comparison during the initial scan. The editor preview,
  EasyMDE and mirror scripts have since been retired. The Docker shell
  parser reads the five required fields from a live merge form. The narrow
  viewport test and large-diff benchmark open the current comparison
  because newly created PRs have no legacy version mapping.

## Review and merge writes

The reviewed changes to browser and client matches cover required metadata
confirmation, the existing check generation encoded as a decimal string,
and negative tests for obsolete writes. No write uses a numbered comparison.
The schema stays at 88. Review, merge and queue jump compare the original
head SHA, target name, merge base and check generation. Merge and jump
also compare the edit version. A target tip is optional for an explicit
browser comparison. Retargeting in the browser also checks the original
target tip before authorizing CI. The route rejects numbered comparisons
in both the query string and the submitted form. The generated collaboration
interface uses `Version[MergeEditTag]` for metadata edits.
Ordinary comments have their own endpoint.

The focused Native and Wasm checks in `scripts/cli-wasm-smoke.cjs` accept
`--mr-observations-only` and assert zero requests for incomplete input and
one POST for each complete action. REST, MCP and browser regressions cover
returning to identical SHAs with a new generation and rejecting stale
metadata before queue authorization or issue closure.

## Activity identifiers and historical aliases

In `db/postgres/sha-comparisons.sql`, the upgrade preserves numbered
links and advances the activity sequence above existing IDs and imported
numbers. In `sha-history.sql`, `merge_range_history.version` projects a
range activity ID, an activity row ID, or a sealed imported mapping. The
history view can also resolve a check by its range activity ID.

The collaboration store uses this value to find the timeline entry and
its original range. Discussion replies and collaboration events retain
the entry's identity. Notifications link with `activity=`. The discussion
filter uses `anchor_version` as a presence check and matches base, head
and commit SHAs. Comment visibility compares the selected activity's own
value. The merge form checks head, target, merge base, check generation and edit version.
The API, MCP and CLI acceptance tests are listed in the
[scenario matrix](pr-sha-acceptance.md).

## Reviewing changes

The scan is lexical. Manually follow aliases, dynamically assembled names,
multiline expressions and changes to surrounding control flow. The script
tests representative regressions, including the four obsolete fixture
patterns. It rejects explicit residuals and changes to any reviewed set.
A changed set may include new provisional non-code classifications. A
nonzero exit invalidates the totals until reviewed.

Review the `--list` output against the previous checkout. For a newly
introduced rehearsal input, verify it operates exclusively on the old
fixture, add its exact path to `INPUTS` if necessary, and review each
affected occurrence. Correct the classification rules or remove residuals.
Only then update the affected `REVIEWED` values printed by the command and
refresh this table. Each fingerprint covers sorted paths, classifications
and trimmed source lines, preserving duplicate matches and ignoring shifts
in line numbers. A second run must exit successfully.

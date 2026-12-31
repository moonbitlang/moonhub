# Structured diff

The Web Changes and commit pages use MoonDiff in Lexical mode, ignoring
comments and tests by default. AST and Line modes and both filters are available
in the toolbar. `.mbt` paths on either side select MoonBit comparison; other
files, including generated `.mbti`, use line comparison. Line mode disables
semantic filters. Git still owns immutable comparisons, renames, modes and blobs.

## API, CLI and MCP

`GET /-/api/v1/repos/:owner/:repo/mrs/:number/diff` retains its patch response
unless `format=structured` is explicit. Semantic options never affect patches.

Structured requests accept an optional range (`base_sha`, `head_sha`, `target` and optional `target_sha`), optional `commit`, `page` (1-based),
`mode=lexical|ast|line`, `ignore_comments=true|false` and
`ignore_tests=true|false`, and optional `context_lines=0..20000` (default 3). A manifest contains protocol/engine versions,
`comparison_id`, fixed `base_sha`/`head_sha`, up to 100 `files`
and `has_more`. Generated interface files sort first, then paths sort lexically.
Filtering never removes files from this list. Git records are parsed as bounded
NUL-delimited bytes. Each file has an optional `path_error`: non-UTF-8 paths use
quoted byte-escaped display names and IDs derived from the original bytes.
Normal UTF-8 paths retain their existing IDs. If either path is invalid, that
file returns `document: null` and an error without reading blobs or launching a
worker. Web and CLI lists show the error. These files have no retry button or
structured inline comment controls. Other files remain usable. Retain the
original range and commit selection for later requests.

Adding `file_id` selects a file on that manifest page. File IDs are opaque and
resolved from the authorized comparison, never interpreted as object IDs or
paths. The response includes the raw file metadata, effective `options`,
`document_id`, and either `document` or a per-file `error`. All endpoints use
`Cache-Control: no-store` and authorize again after loading, including cache hits.
Cookie-authenticated browser endpoints are owned by their feature packages:
`/:owner/:repo/merge-requests/:number/diff` and
`/:owner/:repo/commit/:full-sha/diff`.

```sh
moonhub mr diff 12 --format structured --json
moonhub mr diff 12 --format structured --file-id FILE_ID --mode ast --ignore-tests false
```

`--page` selects the file page; `--context-lines` selects bounded context for
structured diffs and inline comments (MCP uses `context_lines`). Without `--json`, the CLI prints the file list or
declarations and original file line numbers, with terminal control characters
removed. `moonhub_get_merge_request_diff` accepts the same optional snake-case
parameters. Calling the MCP tool with its original parameters retains its patch
response. Its boolean options use the strings `true` and `false`, consistently
with the existing MCP argument schema.

## Document and comment coordinates

`document.kind` preserves `whole` or `top_level`; `sections` preserve matched,
inserted and deleted declaration identities, both declaration orders, local
fallbacks and ignored rows/segments. All exposed line numbers and section ranges
are **one-based coordinates in the original file**. Missing sides have no line
or range. `status` distinguishes identical content, changes, declaration
reordering, no structural changes and ignored-only content. EOL and final
newline metadata are independent of hunks, as are Git modes and renames. An
empty hunk list does not mean that a file did not change.

For display, follow the new declaration order even when `reordered` is false.
Place deletions after their preceding old-side match, leading deletions before
the first match, or all deletions first if no matches survive. Hide unchanged
sections only after ordering. A reorder has a single notice. Split keeps both
columns for edits within files, reserving full width for file additions and
deletions. Section and hunk IDs retain their original identities.

Structured inline comments submit `document_id`, `file_id`, `hunk_id`,
`diff_page`, `mode`, `ignore_comments`, `ignore_tests`, `context_lines`, plus
`base_sha`, `head_sha`, `target`, optional `commit`, `path`, `side`, `start_line`, `end_line` and `body`.
Use the **effective options** from the file response. CLI flags use hyphens.
MCP's `moonhub_comment_merge_request` accepts these fields too; specifying
`path` selects inline discussion creation.

The server resolves or recomputes the document, verifies its identity and checks
1–100 consecutive lines on one side within one displayed hunk. An obsolete
document identity requires refreshing the file while retaining the draft.
Calls without structured identity retain Git hunk validation. Preparation happens before taking the repository write
lock; writing rechecks access, MR identity and the observed range in the lock.
Old discussion contexts remain readable when filters hide their location.

Discussion/source links resolve the saved anchor against its complete fixed
comparison. Source links with `code` correct stale/missing `page` and `file_id`;
notification and post-comment links without a file page also locate the file.
Explicit pagination without `code` is respected. Redirects retain the range,
commit, discussion, reply and source target, without changing stored comments.
The server loads the target file and the browser scrolls to the original
line numbers. Missing files or unavailable manifests leave saved discussion
context visible with an explanation.

## Worker and operation

Build before local tests or startup:

```sh
moon -C moonhub_server build --strip cmd/moonhub-diff-worker
export MOONHUB_DIFF_WORKER="$PWD/_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe"
moon run moonhub_server -- migrate
moon run moonhub_server -- testdata/repos --assets ./assets
```

The runtime image installs `moonhub-diff-worker` on PATH. It reads one bounded
JSON request until stdin EOF, writes one JSON response and exits. The parent
writes stdin, reads stdout and drains stderr concurrently. Processes use hard
cancellation and are waited for before releasing an execution permit. The
worker imports only the pure protocol and calculation packages; the Web process
does not import MoonDiff's computation packages.

| Setting | Default |
| --- | --- |
| `MOONHUB_DIFF_WORKER` | `moonhub-diff-worker` |
| `MOONHUB_DIFF_CONCURRENCY` | 4 (allowed 1–64) |
| `MOONHUB_DIFF_DEADLINE_MS` | 5000 (allowed 1–60000) |
| `MOONHUB_DIFF_CACHE_BYTES` | 33554432 (32 MiB retained-memory estimate; 0 disables caching) |
| `MOONHUB_WEB_MOONDIFF` | `true`; `false` restores Git patch pages |
| Queue | 16 waiting positions (queued jobs and extra shared callers), 2-second admission wait |
| Source | 1 MiB / 20,000 lines per side |
| JSON request / result | 16 MiB / 2 MiB |
| Retained stderr | 64 KiB, then continue draining |
| Shared manifest / file LRU | Capacity budget only; no entry-count limit |
| Git manifest output | 16 MiB each for the raw file list and numstat |
| Commit metadata including message | 2 MiB, 5 seconds |
| Branches pointing at the commit | 64 KiB, 5 seconds, display up to 100 |
| Default context / graph budget | 3 / 3,000,000 |

Compose forwards all five environment settings to the Web container. For the
production deployment, set overrides in the operator-owned
`deploy/production.env`; production deployments use `deploy/production.env`.
Omitted settings retain the defaults above. Any worker override must identify
an executable inside the container, not a host path. Recreate the Web container
through the deployment upgrade flow to apply changes; restarting the existing
container does not reload its environment.

Manifests and file calculations share the same execution permits and waiting
queue. Each stage acquires/releases its own permit, so file work never holds a
permit while waiting for a manifest. The configured deadline covers manifest
Git reads, parsing, sorting and retained-memory accounting, or file blob reads,
startup, communication and calculation. Parsing and manifest accounting yield
every 256 records, with bounded scanning and chunked sort/merge steps so deadlines
and cancellation remain effective.

The executor caches complete sorted manifests by repository, fixed base/head
SHAs and protocol version; pagination, anchor lookup and file requests reuse
them. Manifest and file entries share one typed LRU per `DiffExecutor` instance. The Web application injects the same
executor into browser, API and MCP features, so their manifests and file documents
share one budget across repositories. Separate applications/executors and processes
have independent caches; restarting loses all entries. Waiting tasks hold
descriptions only. Failed/cancelled work is not
cached. Manifest admission/deadline failures return retryable HTTP 503 responses
with `Retry-After: 2`; MCP reports the existing tool `isError` shape. Cache
identity includes repository directory, fixed SHAs, paths, blob IDs, options
and protocol/engine versions. The enabled Web startup verifies the
worker protocol and fails clearly if it is missing or incompatible. Structured
external requests remain available when the Web feature flag is off.

`DiffExecutor::new(cache_limit_bytes=...)` accepts a non-negative `Int64` budget;
the default is `diff/protocol.cache_limit` (33554432). The Web startup boundary
reads `MOONHUB_DIFF_CACHE_BYTES` as a decimal Int64 byte count. Invalid, empty,
overflowing or negative values fail before worker verification and database
validation, including when `MOONHUB_WEB_MOONDIFF=false`. Compose forwards the
setting to the Web service. A zero budget returns computed results normally but
retains nothing. No disk persistence is used.

After checking the completed cache, identical in-progress requests within one
executor share a single calculation and its result or error, including when
caching is disabled or the result exceeds the cache budget. Manifests share
across pages; different repositories, fixed revisions, files or effective options
remain independent. Browser, API and MCP requests use the same application
executor and each caller still rechecks authorization independently. Only the
first caller supplies the loader and only the shared calculation acquires an
execution permit. Independent queued calculations and additional shared callers
consume the same 16 waiting positions; overflow retains the retryable error.
Later callers inherit the original 2-second admission deadline and the execution
deadline beginning when a permit is acquired; joining never resets either.
Queued work reads no blobs and starts no worker.

Cancelling any one caller leaves the calculation running for the others. When
the last caller leaves, the task stops accepting callers immediately, cancels
its work and waits for process reaping and permit return before that caller
finishes. A new request may start a fresh task while the old task is cleaning up.
All completed, failed and cancelled tasks leave the in-progress table; only
the budgeted LRU retains completed results. Failures and cancellations are not
cached.

The budget estimates retained memory with conservative constants, using Int64
arithmetic throughout. It is not a process RSS limit and excludes temporary
calculation, deserialization and index-rebuild allocations. Shared strings may be
counted repeatedly. The estimates are:

| Retained object | Estimated bytes |
| --- | --- |
| String `s`, written `S(s)` below | `32 + 2 × s.length()` (UTF-16 code units) |
| Serialized diff document | `S(document)` |
| Manifest | `192 + 8 × array.capacity()` (includes 128 bytes for the record and summary), plus `192` per file and `S(s)` for every string field, including present `path_error` and `stats_status` |
| Cache entry | `128 + S(key) + value estimate` |
| Nonempty hash index | `64 + 16 × reserved entry count`, allowing for unused buckets |
| Empty cache | Zero; reset to a map reserving four entries |

An insertion that cannot fit with the minimum index overhead is skipped before
changing the cache, preserving existing entries, including an older value at the
same key. Otherwise, replacing a key deducts its previous cost and makes it most
recently used. Entries are removed from the least-recently-used end until the
total estimate fits the budget. The insertion-ordered linked hash map gives
average O(1) lookup, hit refresh and single-entry eviction. The index reserves a
power-of-two entry count, starting at four, and doubles its reservation before
inserting beyond it. The constructor's capacity hint keeps inserts within that
reservation from growing the map. When the reservation exceeds
`max(4, 4 × entry count)`, the index is rebuilt in LRU order with the smallest
power-of-two reservation that fits, with a minimum of four. Index accounting
uses these reservations rather than the map's private bucket count.
Mutations and compaction are synchronous. Manifest accounting reads objects
directly without generating per-file JSON.

The application executor exposes cumulative counts, sizes and timings. Production
logs emit `event=diff` JSON with `phase=manifest|file` and cache hits or
queue/execution milliseconds,
cumulative input/output byte counts and termination reason; source content and
repository paths are excluded. Every such event also includes `cache_entries`,
`cache_bytes`, `cache_limit_bytes`, `cache_evictions_total`, `cache_skips_total`
and `cache_hits_total`. Shared join events include `coalesced: true` and do not
count as cache hits. All events include the decimal-string
`coalesced_requests_total`; calculation completions, failures, timings and byte
counts are recorded once per shared calculation. Byte counts and the
eviction/skip totals are decimal strings to preserve Int64 precision. Skips count successful results that cannot
be retained, including when caching is disabled; replacement is not an eviction.
No persistent process pool is used.

PR and commit views run up to two file requests at once. File and comment
jumps, change navigation, retries and context expansion take the next available
slot. Visible files come next, followed by at most one preload within 650 px of
the viewport. Scrolling updates priorities. Within each priority, requests
start in arrival order.

Navigation and expanded file views share requests for the same page, file and
context. Once the last consumer leaves, queued work is discarded immediately.
An active request stays available for reuse for 200 ms unless a user action
needs its slot. Each request has 15 seconds from dispatch through body reading.
A timeout frees the slot and offers **Retry file**, keeping any previous
document readable. Only successful responses enter the cache.

The directory loads all manifest pages internally, while
the server returns up to 100 files per page. The body shows generated `.mbti`
files first. The directory groups paths in folders.
Search includes both rename paths. Directory loading and failures remain visible
until the comparison index is complete. Outside the viewport, file bodies release
their documents and syntax tokens, retaining a measured-height placeholder.
Selection, active editors, uploads and unsent replies keep their bodies mounted.
The browser document LRU has a conservative 32 MiB retained-memory budget. Mode changes and disconnection abort the old generation;
obsolete results cannot replace it. React owns the custom element's appended
subtree; Rabbita owns page navigation. Shiki coloring runs in a browser worker
and preserves the server's row alignment and changed spans. SSR provides linked
file lists, options and selected-file contents.

## Files changed workspace

The file tree groups `.mbti` paths under **Interfaces** and all remaining paths
under **Other files**. Empty groups disappear. The tree and code panels share
one filtered list in manifest page order, including when pages arrive out of order.

The Changes and commit pages share a file tree, continuous diff, local toolbar,
sticky file headers, Unified/Split layout, and automatic line wrapping. Narrow
screens use a file drawer; Escape closes it and returns focus. File and change
navigation stop at comparison boundaries. Copied links carry fixed comparison,
file page and opaque file identity; refresh and browser history restore them.

`GET …/diff/files?page=N` in each feature returns `manifest`, with `total_files`
and original Git numstat counts. Statistics use a bounded, NUL-delimited read
inside the shared manifest budget/deadline and match byte-exact rename paths.
Every page carries the same optional `summary` for the full comparison.
It includes `total_files`, `binary_files` and two optional decimal strings,
`additions` and `deletions`, for 64-bit line counts. Binary files count toward
the file total only. If any file lacks statistics, both line totals are
unavailable. These counts describe **raw text changes** regardless of algorithm
or filters.
`stats_status` distinguishes `text`, `binary`, and `unavailable`; absent counts
are never displayed as zero. The PR response also includes current-user
`progress`, which is never stored in shared Git caches.

**View file** opens the reviewed version in a new tab. Deletions use the
base SHA and old path. Other changes, including renames and copies, use the
head SHA and new path. This link is also available in the server-rendered list.
Invalid paths and submodules have no link. Merge request diffs,
commit diffs and the file viewer all read raw Git objects, ignoring replacement
refs. The file viewer keeps its 256 KiB
and 2,000-line preview limits and offers a download at that same revision.

Local Git normally follows replacement refs, so a plain `git show` can
display different bytes for the same SHA. To check a review locally, use
the exact comparison SHAs from the page and disable replacements.
For a deletion, use the base SHA and old path in the second command.

```sh
git --no-replace-objects diff --no-ext-diff --no-textconv --find-renames "$base" "$head" --
git --no-replace-objects cat-file blob "$head:$path"
```

The first command shows the underlying text changes before MoonDiff filtering.
The second returns the bytes served by **Download file**. Replacement refs in
an authorized import stay in the repository. They have no effect on review
links or [server Git reads](architecture.md#git-object-reads).

Comparison IDs retain the positional encoding
`[git_dir, base_sha, head_sha, "raw-objects"]`. Adding or removing replacement
refs leaves cache keys, document IDs, comment anchors and Viewed marks stable.
Only inline draft validation accepts the older three-field comparison encoding.
It assumes those drafts were created without active replacements. The server
checks the saved document ID against the raw file identity, protocol, engine
and effective options, then verifies the selected side, path, hunk and line
range. A matching draft can be submitted directly. On a mismatch the form
keeps the text and original location so the reviewer can copy the comment
and select the lines again.

PR `POST …/viewed` accepts CSRF token, the comparison coordinates, optional `commit`, `page`,
`file_id`, and `viewed=true|false`. This personal operation requires repository
read access. It resolves the file from the authorized comparison before an
idempotent insert/delete. Marks follow the same path/mode/blob identity across
PR updates; algorithm and filter changes do not invalidate them. Only explicit
marks count. A successful mark collapses a clean file; drafts and uploads keep
the editor. Failed saves restore the prior state.
Commit workspaces do not offer Viewed or PR reviews.

PR `GET …/diff/discussions` pins the range, commit, page and file and accepts an `after`
thread-ID cursor. It returns a server-rendered fragment with comparison identity
and a continuation cursor, in ascending discussion ID order, up to 50 threads.
`discussion=ID&after=REPLY_ID` pages replies independently in batches of 50.
Existing forms, permissions, Markdown, drafts and upload behavior remain active
when discussions are moved into source rows. Hidden/unmatched contexts retain a
separate entry. Deep links can reveal files hidden by personal Viewed filters.

Context expansion adds 20 lines or requests the full bounded source, preserving
algorithm and filters. Context participates in worker requests, effective options,
document identity, caches, comment forms and anchor validation. Token declarations
already shown in full have no ineffective expansion control. Failed expansion
retains readable content. Failed file results, including HTTP 200 computation
errors and responses without a document, are not cached; Retry file requests
the selected context again. Successful results retain the bounded cache and
in-flight request sharing.

Each file keeps its selected context across collapse, virtualized remounts and
algorithm changes within the comparison page. Refreshing or changing comparisons
resets it to the page's configured context (three lines by default). File and
change navigation request that same context and wait for its document to render;
if context changes during the wait, navigation follows the latest selection.
Changing the algorithm cancels navigation waiting on the previous loader.
An unsent draft always keeps its original identity and
coordinates even when the surrounding view changes. Worker startup probes this
capability; old requests retain three context lines and existing stored anchors.

Statistics have their own timeout (at most two seconds, within the manifest
execution deadline), so an unavailable count can still return a navigable index.
`retry_stats=true` on file-index or page reads evicts only a manifest with
unavailable statistics, accounting for its retained memory before recomputing.
Complete manifests remain cached.
A successful retry refreshes the commit header and the file counts on the
requested page.

## Commit details

Commit pages compare the original Git commit with its first parent, or with
the empty tree for a root commit. Replacement refs are ignored. The executor
runs `git diff --numstat` once on a normal cache miss and reuses the summary
on cache hits. With MoonDiff disabled, the same executor supplies statistics
without launching a worker. If the manifest fails, the page still streams
the Git patch and offers a statistics retry.

Commit metadata and branch labels use the foreground repository browsing
permits. The page marks a truncated message and ends the preview at a UTF-8
character boundary. It indicates when more than 100 branches point to the
commit and omits branch labels if the query fails or exceeds its byte limit.

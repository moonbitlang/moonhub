# JSON contracts

The package that owns a wire format defines the records used to exchange it.
The same MoonBit types serve both ends when both ends are in this workspace.
Formats consumed by external services or JavaScript stay near the adapter.

## Shared contracts

| Contract | Definition | Producers and consumers |
| --- | --- | --- |
| Claims, isolation, version acknowledgements, errors, step plans, reports and execution context | [Runner protocol](../moonhub_runner_protocol/pipeline/protocol) | Server runner API, managed providers and single-job runtime |
| Job and service containers | [Action protocol](../moonhub_runner_protocol/pipeline/actions/containers.mbt) | Workflow parser, coordinator and runtime |
| Attachments, acknowledgements, API errors, explicit nulls and MCP business results | [Shared v1 API](../moonhub_shared/api/v1) | REST, Web views, CLI and MCP |
| Release publication | [Repository events](../moonhub_server/repository/release_event.mbt) | Release service, ref triggers and workflow snapshots |
| PostgreSQL event payloads and shared repository and branch records | [Database events](../moonhub_server/database/events.mbt) | SQL triggers, pipeline worker, merge groups and Webhooks |
| Check output | [Check runs](../moonhub_server/pipeline/runtime/check_runs.mbt) | GitHub adapter and redacted persistence |
| Diff manifest, options and documents | [Diff protocol](../moonhub_shared/diff/protocol) | Worker, Git operations, API and Web rendering |
| Per-file progress | [Collaboration](../moonhub_server/collaboration/viewed_files.mbt) | Merge request HTTP handler and server-rendered diff |
| Git push context | [Git transport](../moonhub_server/git_transport/receive.mbt) | Git HTTP exchange and receive hook |

The job Git hook has its own private context with a raw job credential. The
Git HTTP hook accepts a token hash. Their files and authorization paths are
intentionally separate.

## Adapter formats

- The runtime builds one action configuration for ordinary and post steps.
  A missing step selects the post phase. An absent container plan becomes
  explicit JSON null.
- Provider records cover VM startup, ASG launch templates and SSM. The S3
  bridge distinguishes numeric upload size from decimal read and part sizes.
  Stored locations describe destinations without credentials.
- The GitHub adapter keeps numeric IDs. Artifact and cache RPCs retain decimal
  strings. RPC decoding supplements field allowlists and authorization checks.
  OIDC signing and public key records are separate.
- MCP input and output schemas use a recursive schema record. Property names
  come from the tool catalog. Protocol metadata, errors, annotations and tool
  results have separate records.
- Web-only records cover history, search, diff pages and upload errors. CLI-only
  records cover local authentication and the public-key projection.

## Compatibility boundaries

- MoonBit optional fields normally omit absent values. Required nullable fields
  use an explicit nullable codec. An idle claim writes an explicit null and
  accepts both null and an omitted assignment. No check output encodes as an
  empty object.
- Assignment context keeps the original string dictionary for historical
  versions and extensions. The runtime reads known fields through
  `JobPlan::execution_context`. Workflow snapshots keep event extensions,
  dispatch number literals, user inputs, variables, outputs and matrix axes.
  Expressions use dynamic lookups at evaluation time.
- JSON-RPC request IDs retain validated numeric spelling or a string. Generic
  CLI API arguments, external response extensions and user-defined payloads
  remain dynamic. HTTP headers, process environments and YAML are separate
  formats.
- PostgreSQL still constructs events in the originating transaction. Webhook
  delivery preserves the stored payload. The [trigger test](../moonhub_server/pipeline/event_contracts_wbtest.mbt)
  reads both event tables on PostgreSQL 16 or newer.
- Diff identity uses positional arrays. Completion replay omits empty outputs
  and sorts nonempty pairs. Their tests compare the serialized inputs with the
  original representations. OIDC tests check signed header and claim bytes.

## Public interface changes

`merge_file_progress` returns `Map[String, FileProgress]`. The optional progress
argument to `render_structured_diff` accepts that same map. The runner protocol
adds response, isolation and context records. Server packages expose database
event decoders, release publication and Git HTTP context records.
`CheckOutput` supports JSON encoding and decoding. No database migration or
wire version change is required.

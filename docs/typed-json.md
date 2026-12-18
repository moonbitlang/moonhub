# JSON contracts

The package that owns a wire format defines the records used to exchange it.
When components implement the same contract they share its MoonBit types.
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
  Startup settings and persisted locations use the same filesystem and S3
  records. Neither location format contains credentials. PostgreSQL settings
  allow missing or null credentials and require non-null port and TLS values
  when provided.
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
  accepts both null and an omitted assignment. An absent check output encodes
  as an empty object.
- `JobPlan.context` uses `ExecutionContext`. Its wire format remains a string
  dictionary. Unknown keys survive in `extensions`, and `container_plan` is a
  JSON string limited to 64 KiB that decodes to `ContainerPlan`. Workflow snapshots keep event extensions,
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
- The v1 run response flattens identity and state into the same object. The
  CLI adds its MR URL to a decoded response. These custom encoders preserve
  the top-level fields and exclude unrecognized server data.

## Public interface changes

`merge_file_progress` returns `Map[String, FileProgress]`. The optional progress
argument to `render_structured_diff` accepts that same map. The runner protocol
adds response, isolation and context records. Server packages expose database
event decoders, release publication and Git HTTP context records.
`CheckOutput` supports JSON encoding and decoding. No database migration or
wire version change is required.

## Compatibility review

- [x] **Runner completion** uses `RunnerCompletion` in the runtime, Docker and
  Tart. The runtime retains the `Report` alias. Missing steps default to an
  empty list. Unconfirmed results still fail. Tart handles guest errors
  separately and only logs recognized reasons.
- [x] **Action results** use one `ActionResult` read per file. Steps honor
  `skipped`. Post uses the exit code even for older files reporting failure
  after successful cleanup. Only post consumes outputs, and only versions
  supporting reports publish them, including reports from failed actions.
- [x] **EC2 templates** decode AWS fields into `WorkerDisk` and
  `WorkerPlacement`. Missing or null market means on-demand. Every EBS
  mapping must specify encryption and deletion. Mac placement must identify
  a Dedicated Host resource group in the configured region.
- [x] **Guest health** uses `MacGuestHealth` and the guest script's
  `macGuestHealth` producer. A standalone guest can omit the administrator
  flag. A managed guest must be an administrator running macOS 15.
- [x] **Errors** use v1 `ErrorResponse` and `ToolErrorResponse` for CLI
  output. GitHub uses a top-level message, uploads nest it under error, and
  runner errors carry a protocol version. Each adapter owns its envelope.
- [x] **GitHub writes** use `ReleaseCreate`, `ReleaseEdit`, `PullEdit`,
  `ReleaseQuery`, `CheckRunWrite` and `CheckOutput`. Create and edit have
  separate defaults. Editing checks the persisted tag before applying fields.
- [x] **OIDC** decodes `IssuerConfig` with disk and public-key allowlists.
  Only the coordinator supplies the HTTP policy and signing input to the
  encode-only `SigningRequest`. Private keys travel to Node through stdin.
- [x] **MCP** validates `RpcId` separately so errors can echo the original
  ID even when `RpcEnvelope` is invalid. Notifications cannot execute tools.
  `RpcRequest` selects discovery, listing or a catalog entry and arguments.
- [x] **Run context** uses v1 `RunContext` throughout. Workflow's
  `parse_run_context` replaces `RunContext::parse` and handles historical
  defaults, nullable event and tag, release validation and numeric spelling.

## Shared types and independent projections

The runner protocol owns `ExecutionRequest` (also exported as `StartRequest`
and `OidcRuntimeRequest`) and `VersionRequest` (also `VersionResponse`).
The v1 API uses its own version type for `VersionRequest` and the
`ApproveChecks` alias. Repository mirrors reuse v1 `HostCheck`.

`JobPlan.needs` carries `JobNeed` records with string outputs. Matrix jobs
merge overlapping keys in completion order. `MatrixStrategy` retains optional
hyphenated fields for partial snapshots. Workflow and runtime pass these
types through to action configuration. Matrix axis values, expression inputs,
user data and extensions remain dynamic.

The [environment contract test](../moonhub_server/web/dto/environment_wbtest.mbt)
checks direct assignment and JSON round trips between v1 `JobEnvironment` and
runner `Definition`. Both alias `moonhub_shared/environment.Definition`.

Runner protocol module 0.2.0 removes its `LogChunk`. Import
`hackwaly/moonhub_shared/api/v1`, use `@v1.LogChunk` and change
`chunk.step_id` to `chunk.step`. The coordinator returns `@v1.LogPage`.
Use `page.next_cursor.0` for the numeric offset. Chunk IDs and cursors remain
decimal strings in JSON. The runner wire version stays unchanged.

Collaboration aliases v1 `IssueActivity`. The DTO converts only `created_at`
from the database timestamp for the API.

The S3 read acknowledgement, cache miss and
v1 acknowledgement belong to separate services with different meanings for
`ok`. Matching field names alone do not make them interchangeable.

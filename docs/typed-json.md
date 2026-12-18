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

## Follow-up checklist

These readers still inspect individual fields. Each item needs compatibility
fixtures before changing its decoder or sharing a stricter type.

- [ ] **Runner completion** in `moonhub_runner/provider/{docker,tart}.mbt`.
  Compare the full runtime `Report` with smoke-test replies that omit steps and
  the macOS guest failure reply. Verify that only approved failure reasons
  reach logs and that an unreported job still fails.
- [ ] **Action results** in `moonhub_runner_runtime/runner/{actions,executor}.mbt`.
  Record ordinary, post and legacy replies from `actions/runtime.mjs`. Check
  phase-specific size limits, missing outputs and malformed unused fields
  before combining the readers.
- [ ] **EC2 launch templates** in `moonhub_runner/provider/asg.mbt`.
  AWS projections can contain explicit nulls and partial disks. Cover missing
  encryption and deletion flags, null market options and Dedicated Host
  placement. Unsafe disks and invalid Mac placement must still fail validation.
- [ ] **Guest health** in `moonhub_runner/provider/tart.mbt`. Check an omitted
  admin flag, explicit false, malformed flags and the product version policy
  for both standalone and ASG guests before requiring common fields.
- [ ] **Error bodies** in `moonhub/cli/client.mbt`, `web/views/attachments`
  and `web/api/github/releases.mbt` in the server. Compare nested
  and top-level messages, HTTP statuses and credential redaction before
  reusing a common error record.
- [ ] **GitHub writes** in `moonhub_server/web/api/github/{releases,checks}.mbt`.
  POST and PATCH use different defaults for `make_latest` and different tag
  rules. Check omitted, null and invalid fields and the exact errors for
  unsupported check output fields before replacing per-field validation.
- [ ] **OIDC configuration** in `moonhub_server/pipeline/oidc/oidc_issuer.mbt`.
  Before removing checks ahead of `SigningConfig` decoding, cover audience
  errors, extra JWK properties and attempts to set process-only fields
  such as `allow_http` and `input` from disk.
- [ ] **MCP requests** in `moonhub_server/web/mcp/protocol.mbt`.
  Preserve validation order when decoding the envelope. Check the ID echoed
  on errors, the original numeric token, notification rejection before tool
  execution and distinct error codes for bad requests and bad parameters.
- [ ] **Run context** in `moonhub_server/pipeline/workflow/context.mbt` and
  `moonhub_shared/api/v1/responses.mbt`. The Web DTO copies matching fields,
  but the persisted snapshot accepts historical omissions, preserves numeric
  literals and checks the release tag against the event name. Test those
  distinctions against v1 input before sharing a single decoder.

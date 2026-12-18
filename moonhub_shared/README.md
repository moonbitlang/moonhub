# MoonHub Shared Types

Shared domain types, diagnostics, file locking and the structured diff protocol
used by MoonHub client and server modules.

The module has no dependency on the Web application, server storage or runner
execution. Runner-specific wire types are published from
`hackwaly/moonhub_runner_protocol`.

`domain`, `api/v1`, `environment`, `dispatch` and `diff/protocol` support native, Wasm, Wasm GC
and JavaScript. The API uses the shared environment definition. Both the
environment and dispatch packages depend only on MoonBit Core. The
`filelock` package requires native, the module's default target.

`domain` defines the supported image types and upload limits. The Markdown
source byte limit is separate from the final text length and HTTP request
budgets. Diff consumers should use `has_more` to traverse file pages even
when the total file count is unavailable.

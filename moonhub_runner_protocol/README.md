# hackwaly/moonhub_runner_protocol

Versioned request/response types, action references and environment definitions
shared by the MoonHub server and runner.

In 0.2.0, replace the removed protocol `LogChunk` with `LogChunk` from
`hackwaly/moonhub_shared/api/v1` and read `chunk.step` in place of
`chunk.step_id`. The runner wire version is unchanged.

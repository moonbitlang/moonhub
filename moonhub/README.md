# MoonHub CLI

The standalone MoonHub collaboration client for repositories, merge requests,
issues, CI, access tokens and related account workflows.

Run the published Wasm CLI with `moonx hackwaly/moonhub/cmd/moonhub@latest`.
The client depends on `hackwaly/moonhub_domain` and `hackwaly/moonhub_diff_protocol` for shared domain and diff
protocol types. Server, provider and runner execution commands are maintained in
their own modules.

The Wasm and native clients share one login on Windows. Run either from
Command Prompt or PowerShell. Windows inherits directory permissions.
Check the destination ACL before using `--accept-inherited-permissions` for
a custom login directory or `auth token create --output`. See the
[Windows instructions](https://github.com/moonbitlang/moonhub/blob/development/docs/cli.md#windows)
for the config search order and PowerShell examples.

---
name: moonhub
description: Use MoonHub's collaboration client for repositories, issues, merge requests, CI, notifications, releases, secrets, webhooks, and SSH keys.
---

# MoonHub

Use this skill when the user asks you to work with a MoonHub service. It covers
the remote collaboration product. Development of the MoonHub source repository
itself uses GitHub and its repository instructions.

## Choose an interface

- If MoonHub MCP tools are already configured in the agent, use those tools and
  follow their schemas and descriptions. For the MoonHub development service,
  the endpoint is `https://moonhub-dev.mooncakes.io/-/mcp`; credentials belong
  in the agent's secret store.
- Otherwise, use the published remote client with a current MoonBit toolchain:

  ```sh
  moonx hackwaly/moonhub/cmd/moonhub@latest --help
  ```

  Add the selected subcommand after the module reference. Read its `--help`
  before choosing mutation options. Use `moonhub_server` for server administration
  and `moonhub-runner` for runner operations.
- Do not handcraft MCP requests when a configured MoonHub MCP integration is
  available.

Choose the command group from the task. Use `repo` to list repositories and
read branches, trees, files, or commit history. Use `issue` for issue queries
and updates, `mr` for merge requests and reviews, `ci` for pipeline runs and
logs, and `inbox` for assigned work and notifications. The client also has
groups for releases, attachments, webhooks, secrets, variables, and SSH keys.
Check the relevant group or subcommand's `--help` for exact arguments and
available operations.

Only `--server`, `--token-file`, `--allow-http` and `--json` are global.
Put action options after the action, as in
`moonhub --json mr list -R owner/demo --status open`.

## Reviewing and merging

First run `moonhub mr view 12 --json`. Wait for a current comparison. Save
`mr.head.sha` as `HEAD_SHA`, `mr.base.ref` as `TARGET`, `mr.merge_base_sha` as
`BASE_SHA`, `mr.check_generation` as `GENERATION` and `mr.edit_version` as
`EDIT_VERSION` from that one response. Inspect the full diff using those values.

```sh
moonhub mr diff 12 --head-sha "$HEAD_SHA" --base-sha "$BASE_SHA" --target "$TARGET" --json
```

Only submit an authorized decision after reviewing that range. For approval use
`moonhub mr review 12 --commit "$HEAD_SHA" --target "$TARGET" --merge-base-sha "$BASE_SHA" --check-generation "$GENERATION" --decision approved`.

Merge requires separate user intent. Inspect checks, metadata and
`mr.closing_issue_numbers`, including an empty list. Use
`moonhub mr merge 12 --match-head-commit "$HEAD_SHA" --target "$TARGET" --merge-base-sha "$BASE_SHA" --check-generation "$GENERATION" --edit-version "$EDIT_VERSION"`.
The same flags are required for `jump-queue`. After a conflict, read the MR
again and recheck the changes. Never attach fresh coordinates to an old decision.

## Authentication and repository selection

- Check existing credentials with `moonhub auth status --json` before asking the
  user to configure access. For the published client, prefix the command with
  `moonx hackwaly/moonhub/cmd/moonhub@latest`.
- If sign-in is needed, prefer interactive browser Device Code sign-in with
  `moonhub auth login --server <url>` (optional `--scopes`, `--expires-days`,
  `--device-name`), which prints a verification URL and user code and saves
  credentials automatically without copying tokens by hand. Alternatively,
  direct the user to create a token under **Account > Access tokens** and use
  `auth setup` / `auth login --token-file`. Automation can use `MOONHUB_SERVER`
  and `MOONHUB_TOKEN` from the agent's secret store.
- Never ask the user to paste a token into chat, a prompt, or repository files.
  Do not print token values. HTTPS is required by default. Use `--allow-http`
  only for a trusted local development server when the user requests it.
- Use `repo create OWNER/NAME`, `repo view [OWNER/NAME]`, and `repo edit [OWNER/NAME] --visibility private|public --accept-visibility-change-consequences`. For repository
  content, MR, issue, CI and other repository actions, use `-R OWNER/NAME` or
  `--repo OWNER/NAME`. An explicit repository takes precedence over
  `MOONHUB_REPOSITORY`, then a Git origin matching the configured server.
- `auth token create` requires an explicit repository or `MOONHUB_REPOSITORY`.
  Omit repository options for other account commands, `repo list`, `inbox`
  and `api`.

## Permissions and mutations

Token scopes are `read`, `write`, `execute`, `merge`, and `ssh`. `execute` and
`merge` are separate permissions. A token does not grant repository roles or
manager access. Let the server enforce the authenticated account's current
permissions, and report authorization failures without trying another identity
or credential.

Only perform a write, CI execution, cancellation, SSH-key change, or merge when
the user's request authorizes that action. Merging requires manager
access and passing branch rules. Creating an MR does not approve its CI checks.

Use the CLI or MCP tool's structured output to confirm whether a requested
operation completed. For CI runs, check the terminal conclusion rather than
assuming that a created or queued run succeeded.

## Further documentation

- [CLI setup, authentication, and commands](https://github.com/moonbitlang/moonhub/blob/development/docs/cli.md)
- [MCP endpoint, tools, and permissions](https://github.com/moonbitlang/moonhub/blob/development/docs/mcp.md)
- [Collaboration behavior and authorization](https://github.com/moonbitlang/moonhub/blob/development/docs/collaboration.md)

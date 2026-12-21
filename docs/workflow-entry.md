# Workflow entry compatibility

Workflow YAML supports anchors and aliases for shared mappings, sequences and
scalars. Undefined and recursive references are rejected. Expansion is bounded
by 8192 nodes, 32 levels and 1 MiB of scalar data before loading; the 64 KiB source
and normalized workflow limits still apply. Explicit tags and merge keys (`<<`)
remain unsupported.

The first openseek acceptance target is the unmodified Tools SDK workflow at
`9e8b15a59b40b62b018e53b4b85a3bea971e1acf`. Its original YAML is retained in
`pipeline/workflow/fixtures/openseek-tools-sdk.yml`.

## Runner selectors

`debian-12` is also supported as a scalar selector for Linux x64. Standard
Linux providers may offer several separately matched immutable task images;
see [provider environments](provider-environments.md). Provider labels and one
complete environment must satisfy a job together; capabilities are never
combined across different environment images.

Windows 2025 x64 is available as `windows-2025`; scalar `windows-latest` resolves
to that concrete label in the saved job definition. It requires assignment v11
and a matching real environment. See [Windows build environment](windows-build-environment.md).

Single environment selectors `ubuntu-22.04`, `ubuntu-24.04`, `ubuntu-latest` and
`windows-2022` normalize to `self-hosted`, their OS, `x64`, and the **unchanged
exact environment label**. All labels must match a registered provider. A generic
Linux provider or an ARM64 provider does not match an Ubuntu x64 request.
Existing explicit self-hosted label arrays retain their behavior.

A whole matrix expression in `runs-on` can return a string label array, such as
`${{ matrix.node.labels }}`. Each matrix row may provide a different number of
labels. These arrays use the same validation and provider matching as YAML lists.

`ubuntu-22.04-arm` resolves to `self-hosted,linux,arm64,ubuntu-22.04`. It needs
an actual Ubuntu 22.04 ARM64 image; an x64 or Ubuntu 24.04 provider cannot match.

Runner groups are managed by site administrators at `/-/admin/pipelines/groups`.
Use `runs-on: {group: trusted}` or
`runs-on: {group: trusted, labels: [linux, gpu]}`. Group names ignore case;
matrix expressions can select the group and labels. A provider must belong to
the group, the group must grant the repository access, the provider must retain
its own repository grant, and every requested label must match. A group-only
selector binds the selected provider's OS into the assignment. Removing a grant
or provider membership cancels affected execution and revokes live credentials;
worker capacity is retained until the normal cancellation fencing completes.

Environment labels are operator-declared image capabilities. Register them only
when the configured runner image supplies that userspace and toolchain contract.
The runner independently verifies Ubuntu ID, explicit VERSION_ID and CPU
architecture before executing a requested Ubuntu environment. `ubuntu-latest`
requires an explicit provider alias policy; it is not silently redirected when
GitHub changes its hosted-image mapping. This does not claim the entire GitHub
hosted software inventory. Windows Server 2022 retains its existing provider
checks. Other hosted selectors still fail validation.

`deploy/ubuntu/Dockerfile` supplies Ubuntu 24.04 userspace by default, along
with fixed Node runtimes with npm/npx and a native runner built for the same
architecture.

```sh
docker build --platform linux/amd64 -f deploy/ubuntu/Dockerfile \
  --target runner \
  -t moonhub-runner:ubuntu-24.04 .
```

Configure that image and the labels `self-hosted,linux,x64,ubuntu-24.04` together.
Existing Debian providers should not acquire the Ubuntu capability label.

The `ubuntu-22.04` selector uses a separate Ubuntu 22.04 x64 image.

```sh
docker build --platform linux/amd64 -f deploy/ubuntu/Dockerfile \
  --build-arg UBUNTU_VERSION=22.04 --target runner \
  -t moonhub-runner:ubuntu-22.04 .
```

Configure the image together with `self-hosted,linux,x64,ubuntu-22.04`, or
with an Ubuntu 22.04 x64 [provider environment](provider-environments.md).

The Debian and Ubuntu runner images include these baseline tools.

| Purpose | Included tools |
| --- | --- |
| JavaScript | Node.js 24 with its bundled npm/npx; Node.js 20 for actions that request it |
| C/C++ | GCC, G++, Make, Clang, clang-format, clang-tidy, LLVM, lld, CMake, Ninja, Meson, pkg-config, Autotools, Libtool, Bison, Flex and ccache |
| Native headers | C/C++ standard libraries, OpenSSL, zlib and Python development headers |
| Python | Python 3, `python` alias, pip and venv; use a virtual environment for project dependencies |
| Source and deployment | Git, Git LFS, GitHub CLI, OpenSSH client (`ssh`, `scp`, `sftp`, agent and key tools), OpenSSL, rsync, curl and wget |
| Shell utilities | jq, ripgrep, xxd, file, patch, diff, find, process tools, zip/unzip, tar, gzip, bzip2, xz and zstd |

Compiler and Python packages follow each distribution's repositories. Workflows
that require a particular version or another language SDK must install it
explicitly. Changes apply after rebuilding the image and updating the provider's
saved runner image. GitHub CI verifies the Ubuntu 22.04 runner binary and tests
the Ubuntu 22.04, Ubuntu 24.04 and Debian 12 tools as UID 10001 with a
read-only root filesystem and no network.

```sh
bash scripts/linux-runner-tools-smoke.sh \
  moonhub-runner:ubuntu-24.04 moonhub-runner:ubuntu-22.04 moonhub-runner:debian
```

## Branch and path filters

Push and pull-request events accept `branches`/`branches-ignore` and
`paths`/`paths-ignore` as a single string or a list of strings, matching the
workflow schema forms. Event `types` and `workflow_run.workflows` also accept a
single string or a list where the schema permits both. `repository_dispatch.types`
remains a list because the schema defines it as a sequence. A branch filter and
a path filter must both match.
PR branch patterns match the target branch. Pattern lists retain order: matching
negative patterns exclude a previous match and later positive patterns can
include it again. Include and ignore forms cannot coexist for one dimension;
include lists require at least one positive pattern.

The bounded, non-backtracking matcher supports `*`, `**`, recursive `**/`,
escaped literals, alphanumeric classes/ranges, and the preceding-character
`?`/`+` quantifiers. Matching is case-sensitive and covers the entire ref/path.
Each list has at most 64 patterns, each pattern at most 256 characters.

Existing-branch pushes compare the captured old and new commit trees, including
force pushes. PRs compare the revision's merge base and source head, so unrelated
target-only edits do not trigger a workflow. Deletions participate in matching;
renames contribute both old and new paths. Diffs use NUL-delimited names rather
than quoted patch text, with a 10-second, 2-MiB, 10,000-path bound. Empty diffs do
not match path-filtered workflows. If a diff is unavailable, times out or exceeds
limits or the 8-million-state aggregate matching budget, run conservatively. Newly created branches lack a reliable before SHA
in the current receive contract and therefore also run conservatively. Merge
receipts use the pinned merge commit's first parent.

Repository-required MR checks remain authoritative and run even when an automatic
workflow filter does not match. This preserves the existing merge gate rather
than allowing changed YAML to bypass repository policy. Manual dispatch ignores
automatic branch/path filters and still requires `workflow_dispatch`.

## Read-only contents permissions

Workflow/job `permissions` accepts `contents: read/none` and `id-token: write/none`,
including an empty mapping. See [workflow OIDC](workflow-oidc.md) for identity
grants. Job declarations replace workflow declarations. Omitted permissions retain
the historical read-only source access; missing saved fields decode to that
legacy default. Other API permission scopes and `read-all`/`write-all` remain rejected.

The effective flag is saved in the immutable job definition and assignment.
`none` denies both authenticated source endpoints even for a live attempt,
disables automatic source fetching, and removes the checkout placeholder token
from the runtime context. An explicit checkout then fails rather than receiving
source. `read` remains limited to the pinned run snapshot and does not issue a
GitHub/MoonHub API token, grant write access or change repository-secret policy.

## Acceptance

Offline tests cover the verbatim YAML, filtering (including rename/deletion and
PR merge-base behavior), provider matching, image checks, permission inheritance,
legacy JSON and source authorization. The opt-in smoke executes the unchanged
workflow's eight steps and cleanup through the native runner and its HTTP
protocol, using downloaded upstream checkout:

```sh
git init --bare /tmp/openseek.git
git --git-dir /tmp/openseek.git fetch --depth=1 --no-tags \
  https://github.com/moonbitlang/openseek.git \
  9e8b15a59b40b62b018e53b4b85a3bea971e1acf
git --git-dir /tmp/openseek.git update-ref refs/heads/main FETCH_HEAD
docker build --platform linux/amd64 -f deploy/ubuntu/Dockerfile \
  --target tools-sdk-check -t moonhub-tools-sdk:check .
docker run --rm --platform linux/amd64 \
  --mount type=bind,src="$PWD",dst=/work,readonly \
  --mount type=bind,src=/tmp/openseek.git,dst=/source.git,readonly \
  moonhub-tools-sdk:check /source.git
```

The smoke requires network access and executes third-party action/install code.
It verifies Ubuntu/x64, checks that the upstream YAML exactly matches the parser
fixture, serves the pinned commit over Git Smart HTTP, and starts the
real native runner. The job installs its own MoonBit version and runs check,
native/wasm tests, format and package. The smoke also verifies native step states,
log sequencing, the final report and checkout post cleanup. Its test endpoint
complements coordinator authorization/filter tests; it is not a production deployment.

Verified acceptance on 2026-11-04: the native runner reported all eight original
steps successful on Ubuntu 24.04 x64. Upstream checkout v5 resolved to
`fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09`; the unmodified install step selected
MoonBit `0.10.18+1fd8467c3-nightly`. Native and wasm suites each passed 46 tests,
format and package succeeded, and checkout post removed its temporary extraheader.

### OpenSeek CLI release build

Build the Ubuntu 22.04 x64 runner image from the same checkout. The opt-in smoke
uses Docker with `linux/amd64` support, Node with the PostgreSQL test configuration, Git, `tar`,
`unzip`, and network access for the pinned workflow's actions and dependencies.

```sh
git init --bare /tmp/openseek-cli-source.git
git --git-dir /tmp/openseek-cli-source.git fetch --depth=1 --no-tags \
  https://github.com/moonbitlang/openseek.git \
  dbe424220ddf20a9a78312850a7d6d801c7b9831
npm ci --prefix js
npm run build --prefix js
moon -C moonhub_server build --strip . cmd/moonhub-diff-worker
node scripts/openseek-cli-release-smoke.cjs /tmp/openseek-cli-source.git \
  moonhub-runner:ubuntu-22.04
```

The smoke dispatches `build[1]`, the Linux x64 row of the original
`cli-release.yml`, on a disposable MoonHub server. It checks the queue
diagnostic and refused claim for an Ubuntu 24.04 provider. An Ubuntu 22.04
provider then runs the job in Docker. The smoke verifies the skipped Windows
steps, the uploaded archive checksum, and the x86-64 ELF headers of both
packaged executables.

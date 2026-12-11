# Multiple Linux environments in one provider

A Linux Docker provider can offer up to eight execution
environments. Each environment declares one distribution, architecture,
immutable task image and optional capability labels. Provider authorization,
worker count, task CPU/memory limits, pause and revocation remain shared.
Configuring another distribution does not create another worker or ASG.

Supported distributions are Debian 12, Ubuntu 22.04 and Ubuntu 24.04. Every
environment in one provider must use the same architecture (`x64` or `arm64`).
Windows, Tart/macOS and privileged single-use Linux CI retain their existing
single-image configuration. These environments describe container userspace;
they do not select a different host kernel.

## Configure environments

Upgrade the Web service, controller, workers and task images together. The
controller and worker advertise environment protocol 2. Controllers without
environment protocol support cannot apply a provider with named environments,
and workers without that support cannot claim its tasks.
Existing providers without environments keep their current behavior and image.

Open **Site settings → Pipeline providers → Execution settings → Linux
environments**. Add a name, distribution, architecture and task-image reference
ending in `@sha256:` and the full lowercase digest. The image must contain the
updated runner and step launcher, Node Action runtimes and the usual non-root
execution user. Workflows cannot supply arbitrary task-image references.

The first environment becomes the default for generic Linux jobs. Add others
and select a different default explicitly when required. The environment name,
distribution selector and architecture are matching labels; additional labels
can declare tools such as `clang-18`. `ubuntu-latest` is an explicit alias that
an administrator may add to one Ubuntu environment. It is never updated
automatically.

A Docker provider can advertise `ubuntu-slim` on a selected Ubuntu
environment. Version-specific labels such as `ubuntu-24.04-slim` and
`ubuntu-22.04-slim` select the corresponding distribution. A slim label
reserves the corresponding unsuffixed label for other providers.
`ubuntu-slim` reserves both `ubuntu-latest` and the selected Ubuntu version.
Before enabling the slim route, update the named runner image and check that
another provider covers the regular labels. Jobs with a pinned image can
still use that image while available. `debian-12-slim` is
also available as an optional label for an existing Debian 12 environment.

Each image is prepared and inspected on the worker before readiness. The
controller/worker must acknowledge the new configuration revision before new
claims. A probe runs the actual runner in a non-root, read-only, networkless
container, reports environment protocol support, and checks `/etc/os-release`
and executable architecture. A failed current image or mismatched declaration
prevents that worker from accepting jobs. A prepared task independently verifies the
selected distribution and architecture before executing repository code.

For ASG workers, keep the host worker executable and bootstrap image compatible
with the launch template's AMI, host libraries and architecture. Named task
images do not replace that host executable. Use registries reachable with the
existing worker identity and normal Docker credentials; no registry credential
is accepted in an environment field. Environment pulls count against the
worker's ordinary readiness/startup budget. Provision cache and disk capacity
for all selected images.

## Select an environment

```yaml
jobs:
  debian:
    runs-on: debian-12
    steps:
      - run: cat /etc/os-release
  ubuntu:
    runs-on: ubuntu-24.04
    steps:
      - run: cat /etc/os-release
```

Scalar distribution selectors request `self-hosted`, `linux`, `x64` and that
exact distribution. Use an explicit label array for ARM64 or extra capabilities:

```yaml
runs-on: [self-hosted, linux, arm64, debian-12, clang-18]
```

All requested labels must match the provider's shared labels plus **one**
complete environment. Labels from different environments are never combined.
Once environments are configured, legacy distribution/architecture labels on
the provider no longer describe task images; those capabilities come from the
selected environment. Generic jobs whose requirements are all shared use the
default environment. Explicit environment requests prefer the default if it
matches, then the earliest saved matching environment.

Claims, eligible queue counts and queue diagnostics use the same matching
rule. A queued job is counted once even when multiple environments match.
One worker still executes one task at a time; ASG capacity limits and standby
targets apply across every environment together.

## Saved execution environment and reruns

The first successful claim captures the environment definition and immutable
image digest on the job. Idempotent claim retries return that definition.
Editing or removing an environment does not change a leased/running task.
Pipeline reruns outside merge requests copy the captured definition, including
generic jobs that used the old default. Merge request checks and newly dispatched
runs select the current default and image. Merge request checks can explicitly
replay their saved images when the current authorized runner choices differ.

If no authorized provider still offers the saved distribution, architecture,
image and requested labels, the rerun waits with an explicit saved-image
diagnostic. Restore a matching environment or create a fresh run to adopt a new
image. A renamed environment can still run a saved generic/distribution job
when its image and other requirements match. Jobs that explicitly requested
the old environment name continue to require that label.

Updates preserve immutable historical image definitions under the current
environment identity. Protocol 2 workers prepare at most eight current
environments plus one historical environment needed by eligible queued jobs.
They send the optional decimal `historical_environment_after` cursor on worker
syncs, starting at `"0"`; the response echoes that cursor and selects the next
historical environment by ascending ID, wrapping to the smallest eligible ID.
Workers advance the cursor after each preparation attempt and ignore historical
candidates returned for an earlier cursor. Jobs using the same image retain
their existing queue order.

A missing or invalid historical image leaves its jobs queued while the worker
tries other historical environments. Failed historical preparations wait at
least the normal polling interval before another attempt, so a restored image
can succeed without restarting the worker. Current environment failures still
fail the worker. Candidate changes allow claims for prepared, acknowledged
environments; every claim still checks readiness, configuration revision, pause
state and current authorization. Removing the current environment identity
also removes its history and revokes replay. A sync without the cursor retains
the oldest-job selection behavior; protocol 1 workers only use current images.

Pipeline detail and the run JSON API expose the selected environment and image.
No registry credentials or other providers' authorization grants are included.
Provider saves use the existing configuration revision and CSRF checks. Remove
the last environment to return new unpinned jobs to the legacy runner image;
already pinned jobs continue to require a matching named environment.

## Verification

```sh
moon -C moonhub_runner_protocol test --strip pipeline/environment pipeline/protocol pipeline/actions
moon -C moonhub_runner_runtime test --strip runner
moon -C moonhub_runner test --strip provider
moon -C moonhub_server test --strip pipeline/workflow pipeline provider database
npm run build --prefix js
moon -C moonhub_server test --strip web/views/pipelines web/pipeline_api web/api/native web/api/github web/api/common
moon -C moonhub_runner build --strip cmd/moonhub-runner
moon -C moonhub_server build --strip . cmd/moonhub-diff-worker
node scripts/managed-runner-smoke.cjs --environments
node scripts/provider-config-browser-smoke.cjs --environments
node scripts/check-package-boundaries.cjs
```

The managed-runner smoke uses a Docker adapter to verify actual image selection,
shared capacity, revision preparation and refusal of a mislabeled image. The
browser acceptance runs the real server/controller with an AWS adapter and
checks add/edit/default/remove operations, stale writes, CSRF, escaping and
desktop/mobile layout. Real registry access, image probes and cloud startup
still require deployment acceptance with built task images.

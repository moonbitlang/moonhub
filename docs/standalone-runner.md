# Standalone MoonHub runner

`moonhub-runner` is a separate native executable. MoonHub owns repository grants,
job scheduling and durable configuration; the runner owns its backend and worker
resources. The server has no AWS dependency. Server administration retains the
`moonhub_server pipeline-provider` and `moonhub_server runner` commands. The
standalone runner executable owns controller and worker operation. The baseline schema stores
provider credentials and task history.

## Build and register

```sh
moon -C moonhub_runner build --strip cmd/moonhub-runner
_build/native/debug/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe --help
```

Install the executable as `/usr/local/bin/moonhub-runner` on the controller.
Prepare a matching guest bundle using the platform guide below. In **Pipeline
providers**, create a provider with the intended labels and repository grants.
Save its one-time registration token in a `0600` file. The CLI name must match
this authorization record.

```sh
moonhub-runner run --mode asg --linux-vm \
  --server https://moonhub.example --name linux-vm \
  --registration-token-file /etc/moonhub-runner/registration-token \
  --state-dir /var/lib/moonhub-runner/controller \
  --region us-west-2 --asg linux-vm-pool --launch-template lt-example
```

The initial connection publishes the schema/defaults and exchanges the registration
token for a locally generated controller token. Retries are idempotent; the original
registration token cannot replace an enrolled identity. Preserve the private state
directory across restarts. It is bound to one server, provider name and mode. The
registration file can be removed after enrollment. Never pass secrets as arguments.
HTTPS is required; `--allow-http` is only for trusted development networks.

One controller holds a 60-second server lease. A restart may wait for that lease.
Use systemd `Restart=on-failure` and an appropriate `RestartSec`.

## Runtime configuration

Open **Execution settings** beside the provider. The server renders its bounded
schema using generic text, integer and choice fields. No AWS credentials are stored.

- Linux VM: CPU and memory limits per job.
- ASG: instance type from the local allowlist, total worker limit, standby worker
  count, idle timeout, purchase policy and Spot
  wait timeout. Standby workers are kept idle in addition to active and queued
  work; total workers remain capped by Maximum workers. The controller raises
  `MaxSize` of each configured ASG when needed to support that limit, even if
  an infrastructure update has lowered the AWS value. A lower Maximum workers
  takes effect in MoonHub and excess workers drain through the regular lifecycle.
  The default standby count is zero, and pausing the provider scales all workers
  down.

Saves use compare-and-swap revisions. Desired, observed and applied revisions appear
with controller status. Configuration changes apply between jobs. New claims require
both worker and controller acknowledgement of the current revision. Invalid cloud
settings remain failed/pending and prevent claims.

Execution settings separates current workers from a collapsed **Worker history**.
Stopped/failed workers with no unfinished tasks appear in history; records with
unfinished tasks stay current even after failure. Historical worker state does not
confirm cloud resource termination. The snapshot includes the latest 100 registered
workers plus any older non-terminal workers or workers with unfinished tasks; it
does not delete older database records.

Startup fixes mode, credential chain, region, ASG names, launch template ID, SSM
parameter prefix and instance-type allowlist. These require operator intervention
to change. The authenticated lease holder can append schema fields with defaults
during sync; existing fields and saved values are preserved, and the revision
advances once. Changing existing schema fields or the instance allowlist requires
a new provider enrollment. The UI cannot select arbitrary cloud resources.

## ASG mode

Each ASG instance runs one job. Enroll an ASG with the profile for its guest OS.

- [Linux VM](linux-ci-runner.md) runs Ubuntu jobs with passwordless sudo on a
  single-use EC2 VM. Workflow containers use the guest Docker Engine.
- [Windows VM](windows-vm-runner.md) runs native jobs as a local administrator
  on Windows Server 2025.
- [macOS VM](macos-asg-runner.md) runs macOS 15 ARM64 jobs as a local administrator
  in a fresh Tart guest on an Apple Silicon EC2 Mac.

Use a dedicated minimum-zero ASG with an explicit, numeric launch-template
version. Linux supports an optional separate Spot ASG with bounded wait and
On-Demand fallback. AMI publication sets the launch template's default version.
The controller reads it when demand needs more instances and fixes the ASG to
that numeric version. Install AWS CLI v2 on the controller, pin encrypted
DeleteOnTermination EBS mappings, and scope SSM and IAM permissions to the pool.
Existing workers keep their original version until their jobs finish and they
are drained.
The controller waits for the instance to report Online through SSM before it
creates a worker identity. The boot budget from EC2 LaunchTime is 15 minutes
for Linux and Windows and 30 minutes for macOS.

The controller disables IMDS, detaches the guest bootstrap role, deletes the
bootstrap parameter and verifies the disk settings before it arms the claim gate.
A consumed worker retires once its attempt reaches a terminal state. An idle
unused worker drains on pause, replacement or after the configured idle window
when it exceeds demand. Keep the controller running until cloud retirement and
disk deletion are confirmed. See [production deployment](../deploy/production.md)
for rollout and rollback.

## Protocol and verification

Managed control uses JSON POST endpoints under `/-/runner-api/v1`:
`providers/register`, `providers/sync`, `workers/register`, `workers/sync`, and
`workers/:id/drain`. Protocol version is JSON number 1; IDs and revisions are
canonical decimal strings. The original task protocol is unchanged. Registration,
controller, worker and attempt credentials are separate. Workers inherit the
parent's labels, repository grants, pause and revocation. Controllers cannot claim
jobs; workers cannot create workers or configure providers. Requests are limited
to 64 KiB and schemas to 24 fields. Browser settings require admin access and CSRF.

After building assets and native binaries, run:

```sh
node scripts/test-module.cjs moonhub_runner_runtime
node scripts/test-module.cjs moonhub_runner
node scripts/test-module.cjs moonhub_server
node scripts/check-package-boundaries.cjs
node scripts/linux-ci-lifecycle.cjs --linux-vm
```

On a disposable Ubuntu AMD64 VM, validate the Linux runtime with the same bundle
and smoke test as release CI. See [Linux VM runner](linux-ci-runner.md).

## Windows x64 workers

Use [disposable Windows Server 2025 VMs](windows-vm-runner.md). Register Windows
capacity with `self-hosted,windows,x64` and the VM labels documented there.

## macOS VM workers

See [macOS VM runner](macos-runner.md) for the local Tart backend and
[macOS ASG runner](macos-asg-runner.md) for EC2 Mac and Dedicated Hosts.

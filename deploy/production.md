# Production: Git checkout + SSM + standalone ASG

This is the current production deployment path. Web/SSH run in Compose on
`moonhub-web`; a host systemd service runs the standalone ASG controller. Task
containers for the Linux ASG provider run on single-job EC2 instances. An
existing Docker/DinD provider can coexist on the Web host; upgrades preserve its
original pause state as well. Port 22 on the Web host
is the application's Git transport. Use AWS Systems Manager Session Manager
or Run Command with the existing instance role.

Source stays in `/srv/moonhub/source`, with `origin` pointing to
`git@github.com:moonbitlang/moonhub.git`. GitHub owns this repository's code,
PRs, merge gate and CI. The approved GitHub Release workflow invokes the
restricted SSM deployment document using OIDC. The Web host normally pulls
images tested by release CI. A host-only read-only deploy key fetches the pinned
source commit. See [GitHub continuous deployment](github-cd.md).
The local MoonHub bare repository is retained as the `moonhub` remote.
ECR distributes the built
Runner image to EC2 workers; it does not transport the source checkout.

## Existing-host setup

Web and SSH require PostgreSQL 16 or later. Set `MOONHUB_POSTGRES_CONFIG_DIR`
in `production.env` to the absolute directory containing the protected
`postgres.json` and optional `root.crt` for the deployment. See
[PostgreSQL setup and recovery](../db/postgres/README.md).

Requirements on the Web host: Docker Engine with Buildx/Compose, Bash, Git, jq,
Python 3, curl, OpenSSL, AWS CLI v2 and SSM Agent. Use the EC2 instance role, not
copied personal AWS credentials. Provision dedicated ASGs, worker instance profile
and scoped controller IAM as described in [standalone runner](../docs/standalone-runner.md).
Keep ASG minimum zero, maximum one initially, desired zero and scale-in protection
enabled. Set the provider's runtime worker limit in **Execution settings**. The
controller uses its existing `autoscaling:UpdateAutoScalingGroup` permission to
raise the dedicated ASGs' `MaxSize` as needed. For `asg-vm-pool.yml` stacks,
the `MaxWorkers` parameter supplies the initial AWS ceiling. Workers need
outbound network access and no inbound management ports.

Copy `deploy/production.env.example` to the Git-ignored `deploy/production.env`
and restrict it to mode 0600. Set the real launch-template ID and preserve the
existing Compose project name, data/SSH-key volume names, bootstrap secret bind,
SSH-import bind, HTTP bind and Git SSH port. Do not recreate or rename data volumes.
The dedicated provider uses the Linux CI profile and all-repository scope. Set
`MOONHUB_ASG_RUNNER_IMAGE` to the exact CI image preloaded on its AMI.
The [GitHub runner release](runner-releases.md) updates Linux and Windows
runner Launch Template defaults only when runner build inputs changed or the
release input `refresh_runner_images=true` was selected. Application-only
releases leave those defaults in place. The controller reads the current
default when it needs capacity, then drains old workers after their active jobs
finish. The controller startup image remains an enrollment default.

For an operator-managed EC2 build, set `release_sha` to the verified release SHA
and run these commands in an authorized SSM session:

```sh
cd /srv/moonhub/source
git fetch --no-tags origin "$release_sha"
git merge-base --is-ancestor HEAD "$release_sha"
git switch --detach "$release_sha"
./deploy/production.sh build
./deploy/production.sh publish
```

The build reads only `git archive HEAD` from this server checkout, uses a dedicated
2 CPU / 4 GiB BuildKit with no host Docker socket or application volumes, and
labels Web, Runner and controller images with the exact commit. It requires
12 GiB of free headroom and stops the builder afterward. `publish` uploads only
the commit-tagged task image to the configured ECR repository. Immutable ECR tags
are recommended. The operator settings file and credentials are excluded from builds.

## Workflow OIDC configuration

To enable workflow identities, generate the private issuer configuration as
shown in [workflow OIDC](../docs/workflow-oidc.md), outside the source checkout,
and set `MOONHUB_OIDC_CONFIG_FILE` in the existing private `production.env`.
Use the public `MOONHUB_SERVER` origin as the issuer. The deployment includes the
Web-only read-only mount, copies a private runtime file for the service user,
validates the configuration before downtime and verifies discovery/JWKS after
the switch. Recovery preserves the signing configuration. Configure the AWS
OIDC provider and restricted role trust separately; existing GitHub deployment
trust remains independent.

## Worker network and public addresses

Workers accept no inbound connections; SSM and task traffic are outbound. They
can use private addresses only when a NAT/proxy or equivalent egress arrangement
provides every required destination. SSM/ECR endpoints alone do not provide
Internet access for Ubuntu packages, MoonBit and npm dependencies.

The current production VPC has an Internet Gateway route and no NAT or VPC
endpoints. Its disposable workers therefore use automatically assigned public
IPv4 addresses for outbound connectivity. Do not simply disable public addresses
on that template: provide and verify another egress path first. The private-address follow-up is tracked in Issue #2,
“Run ASG workers without public IPv4 addresses”. No Elastic IP is
reserved for workers; termination releases their public addresses. Keep worker
security-group inbound rules empty.

## Launch template and initial enrollment

Prepare an unenrolled Ubuntu 24.04 x64 VM Runner AMI following [Single-use Linux CI](../docs/linux-ci-runner.md). Supply its AMI ID
to `deploy/asg-vm-pool.yml` with `GuestPlatform=linux`. Configure the stack's
ASG name, launch template and bootstrap prefix in `production.env`. The
controller uses numeric template version 1 on enrollment. On later AMI
releases, the release workflow sets the Launch Template default. The controller
reads it when new capacity is needed and uses it for newly launched workers.
Existing instances continue on their current AMI until their jobs finish and
the controller drains them. Keep the template ID and instance-type allowlist
stable for an enrolled provider.

## Upgrade and verification

```sh
./deploy/production.sh upgrade
./deploy/production.sh status
```

Upgrade prepares the images and checks the existing installation before stopping
controllers or pausing claims. It compares the resolved Compose data volume,
SSH host-key volume and PostgreSQL directory with the Web and SSH mounts.
The running Web container and a temporary candidate container each read the
database using their own PostgreSQL client. Both must see the same endpoint,
database, schema, version table, supported version and sample user/repository
IDs. This catches a newly effective `schema` field in `postgres.json` even when
the file has not changed. The candidate probe runs a read-only transaction
without starting Web. A second check runs after draining, before the Web switch.
Keep the configuration and mounts unchanged throughout the upgrade.

If either check fails, compare the running configuration with the candidate's
mounted file and check the recovery settings below. Do not initialize an empty
schema to make the check pass. Verify the original site's records before retrying.

At the switch boundary the script
checks for active attempts and pauses every non-revoked provider in one database
transaction. This includes a Docker/DinD provider running alongside the ASG
controller. Active attempts still refuse the upgrade without interrupting tasks.
The script records each provider's original pause state and restores them together
after the switch; a provider that was already paused stays paused.

If the installed standalone controller binary and systemd settings match the new
build, an enrolled provider can keep idle workers and nonzero ASG capacity. The
script stops the controller before the temporary pause, preventing that pause from
triggering worker retirement. Saved execution settings must already be applied.
The script waits for task cleanup with claims paused. Other unchanged providers
can keep ready workers only while paused and with their configuration applied.
Busy or starting workers in those providers continue to block the switch. The
controller restarts only after the original pause state has been restored. A successful upgrade starts the
controller even if it was inactive beforehand, so idle retirement can resume.
Changes to the bootstrap Runner image default do not change an enrolled
provider's saved execution settings.

An independently installed `moonhub-dind-controller.service` is upgraded in the
same switch. The script reads its existing unit to preserve its server, provider
identity, dedicated socket, private paths and resource limits. Set
`MOONHUB_DIND_CONTROLLER_SERVICE` for a differently named local unit. Dynamic
ExecStart values and systemd drop-ins are rejected before pausing production;
use a literal unit so the managed binary and socket can be verified.

Configure image ownership once, before the first managed deployment:

1. Run `deploy/production.sh inventory`. This reads the existing provider ID,
   names, selectors, architectures and current image bindings without reading
   credentials or changing configuration.
2. Copy `deploy/dind-environments.example.json` to an operator-owned private
   file, such as `/etc/moonhub/dind-environments.json`, with mode `0600`. Replace
   its provider identity and environment declarations with exact inventory values.
3. Set `MOONHUB_DIND_ENVIRONMENTS_FILE` in the private production settings.
   Only listed environments are managed. To keep every named environment pinned,
   use the correct provider identity with `"environments": []`; this also keeps
   an unnamed legacy default image pinned. A missing policy
   with existing named environments fails preflight; names never imply ownership.
4. Confirm registry retention preserves current and rollback release digests.

Managed DinD images support Debian 12, Ubuntu 22.04 and Ubuntu 24.04 on x64. A
declared
ARM64 environment fails before any image build or production pause. Other
providers, disposable ASG images, launch templates and unlisted environments retain
their existing settings and grants. When the named default is pinned, its image
and the provider's saved default stay pinned too.

Builds use one clean Git archive. Cache validation covers every required variant,
full source SHA, build arguments, userspace label and platform. Before pausing
production, deployment pushes every variant, records its registry digest, source
SHA, actual build arguments and runner/step-launcher SHA-256 checksums in a private
release manifest, and pulls those exact digests into the actual DinD daemon.
CI image mode reads the build arguments from `io.moonhub.build.arguments.json`
and verifies their fingerprint against `io.moonhub.build.arguments`. It prepares
the ownership policy's variants from the selected CI batch, plus Debian for
controller provenance, and uses the same acceptance and recovery flow below.
Before pausing services it also compares the staged Controller binary with the
Debian manifest checksum. The independent daemon reuses temporary ECR credentials
only when a digest needs pulling. See [CI image batches](github-cd.md#ci-image-batches).
It verifies all image contents and runs `scripts/managed-image-acceptance.py` for
each variant. Acceptance uses an isolated non-root PID 1 runner, temporary
workspace, one-use credential and an in-container loopback service with networking
disabled. It checks userspace, runner startup, real step execution, source delivery,
reports and descendant cleanup; no production repository or queue is involved.

The import preflight resolves the daemon's actual mounted data filesystem, then
reserves twice the aggregate uncompressed size of all required variants plus
1 GiB of task headroom and 65,536 free inodes. It uses layer byte sizes from
`docker image history --no-trunc --human=false`. Missing sizes, capacity or inode
headroom stop deployment before pausing claims. Shared layers may count more
than once. Before checking capacity, deployment removes obsolete local MoonHub
runner tags that match their revision labels and obsolete runner digests from
the configured ECR repositories with MoonHub release labels. It keeps the last
verified batch, the candidate batch, current provider and environment bindings,
the startup image, and images used by containers. A historical rerun whose image
is missing and cannot be pulled reports the environment unavailable. After verifying
the switch, restoring provider state and removing the recovery pointer, the
script prunes the superseded batch. The latest release can include several
distro variants. Cleanup is scoped to the DinD daemon's local runner images.

After pausing providers and draining work, deployment backs up the DinD unit,
binary and private state under `controller-TIMESTAMP-COMMIT/dind`. It durably writes
`journal.json` and a private `pending-release.json` pointer before replacing the
controller. One database transaction checks the captured provider identity,
authorization, complete current definitions and configuration revision, archives
changed definitions and changes all managed bindings and the managed default.
It increments the revision once; repeating an identical target does not increment
it. Current IDs, ordering, labels, default flags and grants stay stable.

DinD stays paused until the replacement controller and version 2 worker acknowledge
the exact revision and every current environment. An operator-paused provider also
prepares its images but keeps claims paused. `current-release.json` records the
verified release. The original provider pause states are restored only after that
verification. `production.sh status` is read-only: it compares every named binding,
worker readiness, controller lease, installed binary/unit and actual image content
with the saved release and checks filesystem task headroom, rather than checking
only the default image. It rejects
an unfinished recovery journal. Verification uses `MOONHUB_DIND_START_TIMEOUT`
(default 180 seconds, maximum 600).

Managed DinD uses the decimal provider ID from preflight for the initial pause,
worker retirement and failure cleanup. Recovery uses the ID from the saved
journal. Each operation checks the active Docker provider's name and ID under
lock. If the name has been reused, the transaction rolls back. Keep the backup
and any pending pointer, compare the journal's `before.id` with the current
inventory and resolve the identity conflict before retrying. Do not assume the
replacement is paused or edit the journal to target it.

The provider, DinD and runner state scripts allow 5 seconds to connect and
15 seconds per read-only SQL statement. Write transactions allow 120 seconds
per lock wait and 150 seconds per statement. The runner release process allows
45 seconds for a read-only subprocess and 180 seconds for a write subprocess.

Preflight accepts [schema 85 or 86](../db/README.md) and checks that the
running and candidate images see the same database and version. Capture a
consistent PostgreSQL backup alongside the stopped services' volumes.
After backup, the wrapper runs `moonhub migrate` in a one-off container
using the candidate Web image. Schema verification has a separate
600-second budget (`MOONHUB_MIGRATION_TIMEOUT`). Compose starts Web and SSH
only after verification succeeds, with its own 300-second wait
(`MOONHUB_DEPLOY_WAIT_TIMEOUT`). A failed check leaves services stopped.
Check database identity and version before recovery. A failed migration
transaction leaves 85 intact. If 86 committed before a later check failed,
retry with the matching image or restore the complete schema 85 recovery
point before restarting the previous release.

If the controller backup contains `web-switch-pending`, leave claims paused
and controllers stopped. Preserve `provider-state.json`, DinD and runner
release journals and the deployment log. Verify database identity, schema,
volume bindings and service health. Repair the matching Web deployment or
restore the complete recovery point before recovering controllers and
restoring the saved provider states. Never rerun a release to clear an
unresolved journal.

Failures after the recovery pointer is written attempt to restore old bindings and
the matching binary and unit. Rollback archives the candidate definitions too;
it does not restore the Web database. Recovery first checks the journal against
the current identity, authorization, definitions and revision. Conflicting manual
edits or failed recovery leave DinD paused and print the backup/journal location;
other providers can recover their own pause states. The next `upgrade`, `build`
or `publish` processes an unfinished journal before capturing another baseline.
Do not delete that pointer to bypass a conflict. Inspect `journal.json`,
`verification.log` and `recovery.log`, reconcile the conflicting configuration,
and retry. A first upgrade can recover an older version 1 controller using its
observed revision and preserved image bindings; an installation without earlier
release provenance cannot pass the stronger release-status check until a managed
release succeeds.

MoonHub preserves current environment IDs and immutable historical definitions.
History does not count toward the eight-current-environment limit or appear in the
editor. New jobs use current definitions. Saved jobs (including normal reruns,
explicit MR replays and later dynamic/reusable expansions) can use retained exact
images, subject to current provider authorization and pause/revocation. Version 2
workers prepare all current environments and at most the oldest queued required
historical environment; their acknowledged IDs/revision gate claims. Missing
historical images keep those jobs queued with an environment-unavailable reason.
Historical preparation runs in a worker-owned background task, so current jobs
continue while old images are checked, pulled and probed. Each attempt has one
60-second budget; failed or timed-out attempts rotate candidates with at least
the polling interval between retries. Cancellation reaps Docker subprocesses and
probe containers; cleanup failure terminates the worker. Configuration changes,
pause, draining and exit cancel and join preparation before accepting new state.
Only matching revision, current-environment identity and cursor results are
accepted, and historical claims wait for server readiness acknowledgement.
Deleting a current environment also removes its retained execution history.
Version 1 clients retain current-environment behavior and cannot claim history.

When the controller binary or settings change, the script automatically pauses the
provider and leaves the old controller running to drain workers and both ASGs to
zero before replacing it. Pause triggers draining without waiting for idle timeout.
The wait is bounded by `MOONHUB_PRODUCTION_DRAIN_TIMEOUT` (default 600 seconds,
allowed range 0–3600). A refused or failed upgrade attempts to restore the original
pause state and restarts a previously running controller, including one that was
waiting for systemd's automatic restart delay.

The controller backup contains `provider-state.json`, written before the pause
transaction commits. New journals contain the original state of every paused
provider; recovery also accepts older single-provider journals. If Web is unavailable
and automatic restoration fails, the script reports this journal's path and exits unsuccessfully. Restore Web health,
then restore the original pause state using that journal (substitute the real
Compose project and backup path):

```sh
docker exec -i --user git PROJECT-web-1 node --no-warnings - restore \
  "$(cat /path/to/controller-backup/provider-state.json)" \
  < deploy/production-provider-state.cjs
```

Before switching, verify that PostgreSQL has an independent recovery point
consistent with the stopped writers. `deploy.sh` archives the Web/SSH volumes
and images before startup. The PostgreSQL backup is managed separately.
The production wrapper additionally saves the old controller unit,
binary, private state directory and operator settings under a separate
`controller-TIMESTAMP-COMMIT` backup. It preserves controller enrollment state and
installs a systemd unit with a 65-second restart delay for the 60-second server lease.
New registration tokens are written only to root-private files and passed to the
application over stdin. An enrolled provider does not require its original token.

After upgrade, verify the provider has its original pause state, Web/SSH health,
controller active status, all-repository grants and observed/applied configuration
revisions. Trigger a real production pipeline through the MoonHub CLI; verify an
ASG launches a worker, the worker executes and reports the task, cleanup succeeds,
and idle capacity returns to zero. Use a dedicated product acceptance repository
with a supported MoonHub workflow, rather than this source repository's GitHub
CI workflow. Record the result with the GitHub deployment run or change PR.

## Rollback

Pause the provider and wait for active work and both ASGs to drain to zero. Stop
`moonhub-runner-controller.service`. Restore PostgreSQL separately into a
dedicated database matching the Web/SSH volume backup, then run
`deploy/deploy.sh restore BACKUP --postgres-config-dir /private/recovered/postgres --replace`.
Keep the recovery directory printed by the restore command. Before restarting
the controller or dispatching another release, complete these steps in order.

1. Restore the controller unit, binary, private state and `production.env`
   from the matching controller backup. The controller tokens must match the
   recovered database.
2. Replace **all three** settings in `production.env` with their values from
   the recovery directory's `upgrade.env`. Use `MOONHUB_POSTGRES_CONFIG_DIR`
   for the recovered configuration copy, `MOONHUB_DATA_VOLUME` for the restored
   repositories and `MOONHUB_SSH_KEYS_VOLUME` for the restored host keys.
   Preserve the other production settings and mode 0600. The controller
   backup still names the old volumes, which remain on disk.
3. Compare the resolved names and directory with the restored Web and SSH
   mounts. Verify a known repository commit and the SSH host-key fingerprint.
   Run `systemctl daemon-reload`, start the controller and verify the original
   provider pause state and task claims.

Keep old ECR images and launch-template versions until
rollback is no longer needed. Controller backups contain credentials: keep 0700
directories and 0600 files. Web backup retention does not delete controller backups;
remove obsolete controller bundles manually after verifying a newer recovery point.

When an independent DinD controller is installed, pause its provider and wait for
its attempts to finish, then stop its systemd service too. Restore its binary,
unit and private state from the matching `dind/` backup alongside Web. Before
starting the restored controller, authenticate to ECR and pull any missing
digests from the backup's `dind/journal.json` (`before` bindings) and
`dind/state/current-release.json` (release variants). Use the dedicated DinD
socket from the saved unit for these pulls. For a legacy backup containing
`dind/image.json`, restore the saved image binding with the host helper while the
provider is paused with no active attempts:

```sh
docker exec -i --user git PROJECT-web-1 node --no-warnings - restore-image dind \
  "$(cat /path/to/controller-backup/dind/image.json)" \
  < deploy/production-dind-state.cjs
```

This restores only the image, preserves other current settings and advances the
configuration revision. It refuses a different provider identity or an image
changed since the backup. Keep the provider paused until the restored Web,
controller and task image are compatible; restore its original pause state from
`provider-state.json` and start the matching controller afterward.

## IAM responsibilities and launch-template authorization

There are three different AWS identities. Do not assume that a successful command
from an operator laptop proves that the production controller can run it.

| Identity | Required access |
| --- | --- |
| Provisioning operator | Create/update dedicated ECR, roles and instance profile, security group, launch templates and zero-capacity ASGs; install the scoped controller/worker policies. |
| Web instance role / controller | Describe the dedicated cloud resources, read the launch-template default when additional capacity is needed, scale and drain ASGs, provision the instance-scoped SSM parameter, disable IMDS and disassociate the bootstrap role. Scope the mutating actions and PassRole to the intended pool. See the Linux and Windows VM guides for the isolation and volume checks. Image publication additionally requires ECR push access. |
| Worker instance role | SSM managed-instance connectivity and get/decrypt only the instance's tagged bootstrap parameter. Preload the runner image during AMI preparation. |

Runner image publication uses the GitHub runner image role to create and select
launch-template versions independently from this host. The controller reads
the launch-template default while reconciling a capacity increase and applies
that numeric version to its ASGs.

ASG configuration also validates permission to use the selected launch template.
Grant the controller `ec2:DescribeLaunchTemplates` with `Resource: "*"`. It
also needs EC2 launch authorization for that template's AMI, security groups,
subnets and newly created instance/network-interface/volume
resources, together with applicable tag-on-create permissions. Scope PassRole to
the worker role. Recheck the policy when changing template resources; permission
for one template does not automatically authorize a replacement template.

Use instance roles on both hosts. Never place personal credentials in user data,
`production.env`, Docker build arguments or the Git checkout. Bootstrap parameter
values and local controller/worker token files are credentials; do not paste them
into logs or a support ticket.

## Operational checks

Run host commands in an SSM session on `moonhub-web`:

```sh
cd /srv/moonhub/source
git status --short --branch
git rev-parse HEAD
./deploy/production.sh status
systemctl show moonhub-runner-controller.service \
  -p ActiveState -p SubState -p ExecMainStatus
journalctl -u moonhub-runner-controller.service --since '-10 min' --no-pager
curl --fail --silent --output /dev/null \
  https://moonhub-dev.mooncakes.io/-/login
```

`active/running` alone is insufficient: in Execution settings, the desired,
observed and applied configuration revisions must agree and status must be applied.
Check both dedicated ASGs, including instances that have not finished booting:

```sh
aws autoscaling describe-auto-scaling-groups --region us-west-2 \
  --auto-scaling-group-names moonhub-runner-on-demand moonhub-runner-spot \
  --query 'AutoScalingGroups[].{Name:AutoScalingGroupName,Desired:DesiredCapacity,Instances:Instances[].{Id:InstanceId,State:LifecycleState,Health:HealthStatus}}' \
  --output json --no-cli-pager
```

Use the authenticated MoonHub CLI from the operator machine for task acceptance:

```sh
moonhub auth status --json
moonhub ci run --repo OWNER/ACCEPTANCE_REPO --branch master \
  --workflow .github/workflows/acceptance.yml --json
moonhub ci list --repo OWNER/ACCEPTANCE_REPO --json
moonhub ci view RUN --repo OWNER/ACCEPTANCE_REPO --json
moonhub ci logs RUN --attempt ATTEMPT --after 0 --repo OWNER/ACCEPTANCE_REPO --json
```

Substitute an existing acceptance repository, branch and eligible
`workflow_dispatch` path. Product CI acceptance uses the MoonHub CLI; source
development, PRs and deployment status use GitHub.

Record the deployed source SHA, ECR image digest, numeric template version, backup
locations, successful run/attempt and final zero-capacity observation with the
GitHub deployment run or change PR.
A queued check or a registered worker alone does not establish task execution.
Keep **Standby workers** at `0` when validating scale-to-zero. A positive value
intentionally retains idle capacity, subject to Maximum workers. Keep the
controller running during the configured idle timeout (the enrollment default is
600 seconds; production uses 60 seconds to reduce idle cost) and confirm both
desired capacity and instance counts return to zero.

## Post-validation resource cleanup

Keep the controller running after a successful check. First verify the task
container and its `io.moonhub.pipeline.workspace=1` volume have disappeared. Wait
for the configured idle timeout, then verify both dedicated ASGs have desired
capacity zero **and** no instances. Confirm the terminated workers' disposable
root volumes were deleted; an empty queue alone is not a cleanup result.

Inventory only the resources created for this rollout. Delete unused experimental
launch templates after checking that neither ASG nor the saved provider configuration
references them. Remove bootstrap parameters and local per-instance token files
only for confirmed terminated instances; the controller normally deletes its
parameter on successful retirement. Use `describe-parameters` for inventory rather
than printing parameter values. Never delete controller enrollment credentials.

If a temporary AMI, snapshot, EBS volume, EIP, bucket or test instance was created,
record its ID and remove it when no deployed resource or recovery procedure needs
it. Do not run account-wide cleanup or delete unrelated untagged resources. Keep
the deployed ECR image and a deliberate recovery image; remove only confirmed
unused experimental images. Preserve the operational ASGs, worker role/profile,
networking and active launch template so future queued jobs can start normally.

Record deleted resource IDs and the final capacity/disk/parameter checks in the
GitHub deployment run or change PR. Verify Web health and controller status again
after cleanup. Remove temporary root-private administration sessions/scripts used
during rollout.

## Troubleshooting

| Symptom | Check / resolution |
| --- | --- |
| Buildx stops with `additional privileges requested` for the temporary snapshot | Use the committed production entry point, which grants `fs.read` only for its own temporary snapshot. Do not disable filesystem entitlement checks globally. The running services remain untouched. |
| Controller/worker exits immediately when its persistent directory already exists | Keep enrollment state and private tokens; deleting them can disconnect the enrolled identity. The lifecycle regression test covers pre-created directories and preserves their contents. |
| Controller runs, observed revision advances, applied revision remains zero / status is failed | Check AWS authorization and resource constraints using the Web instance role. Controller logs deliberately omit AWS response bodies to avoid leaking secrets. |
| ASG update reports `not authorized to use launch template` | Check EC2 launch/template permissions, PassRole, template resource ARNs and tag permissions, not only `autoscaling:UpdateAutoScalingGroup`. Verify from the production instance identity. |
| Task is lost before its first log on a root-run host Worker | Verify that the worker sets the credential-free manifest to 0444 inside its 0700 host directory. Docker preserves host file ownership/mode; a 0600 root-owned manifest is unreadable to the non-root task UID. The credential still arrives only over stdin. |
| EC2 exists but worker is not ready | In SSM, inspect `cloud-init status --long`, `/var/log/cloud-init-output.log`, Docker image pull and `journalctl -u moonhub-runner-worker`. User-data installation may take several minutes. Verify outbound SSM/ECR/MoonHub connectivity and the worker role. Do not print bootstrap JSON. |
| Upgrade refuses active attempts or times out draining workers/ASGs | Let active tasks and cleanup finish, then retry. The script pauses/restores the provider automatically. Controller changes require full drain; unchanged controllers permit paused idle workers. Check controller/AWS health if draining stalls; do not force-stop tasks or lower desired capacity around protected busy instances. |
| Upgrade reports provider pause restoration failure | Recover Web health and restore the original state with the reported `provider-state.json` journal as described above. The upgrade exits unsuccessfully if restoration fails. |
| Idle workers exceed `idle_seconds` with `standby_workers=0` | Check `systemctl status moonhub-runner-controller.service` and its journal on the Web host. The controller performs ASG retirement; worker heartbeats alone do not prove it is running. Recover the controller service, then allow a reconciliation cycle to drain and terminate idle instances. |
| Restart temporarily cannot acquire the controller lease | Wait for the previous 60-second lease to expire; the systemd restart delay is 65 seconds. Do not create another provider or replace credentials. |
| Runner AMI publication is visible but no worker uses it | The controller reads the Launch Template default when it needs capacity. Existing workers retain their version until their jobs finish and the controller drains them. |

Deployment changes and this runbook belong in the same GitHub PR. Update both
whenever an operational decision changes, and distinguish completed acceptance from pending
checks in the PR; do not treat provisioning success as end-to-end verification.

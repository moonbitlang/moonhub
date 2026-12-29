# Production deployment

MoonHub production runs Web and SSH in Docker Compose on the Web host. The host Docker Engine and Buildx build and run the application images. Runner execution uses Linux, Windows and macOS VM providers. Linux VM guests run the Runner directly and use their local Docker Engine for workflow containers, services and Docker actions.

The Web host uses the checked-out commit, the existing PostgreSQL configuration, AWS instance role and SSM deployment document. Keep the Compose project, data volumes, SSH bindings and deploy key unchanged.

## Host setup

Install Docker Engine with Compose and Buildx, Git, jq, Python 3, curl, OpenSSL, AWS CLI v2 and SSM Agent. Copy `deploy/production.env.example` to the private `deploy/production.env` with mode `0600`. Set the Compose project name, AWS region, deployment instance and the Linux VM controller settings. Do not store personal AWS credentials on the host.

The production provider uses `mode=asg` with the `--linux-vm` profile. Its dedicated ASG starts at zero capacity and uses an encrypted launch template with IMDSv2 required, no inbound management ports and DeleteOnTermination storage. The controller enrolls a worker through SSM, disables metadata access before arming the worker claim gate and retires the instance after its one assignment.

Windows VM and macOS VM pools use their platform-specific AMI bundles and launch templates. Record the previous launch-template version before a rollout so rollback can restore it after draining active work.

## Build and release

Application releases build the Web and controller images with `deploy/build-production-images.sh`. The release workflow verifies image provenance, publishes the Web and controller images to ECR and deploys them through SSM. Runner AMI releases package native Linux and Windows VM bundles, build cold-tested AMIs and update numeric launch-template defaults through `deploy/runner_release.py`.

`deploy/package-linux-runner-release.sh` builds the VM bundle from the checked-out source. It contains the native Runner, step launcher, Node runtimes, npm, `xxd`, Actions runtime and the VM host script.

Use the normal release workflow for production publication. For an operator-managed checkout:

```sh
cd /srv/moonhub/source
git fetch --no-tags origin "$release_sha"
git switch --detach "$release_sha"
./deploy/production.sh build
./deploy/production.sh publish
```

## Upgrade

Before the first release after changing `deploy/github-deploy.sh`, install the
reviewed wrapper at `/usr/local/sbin/moonhub-github-deploy` using the existing
[SSM integration](github-cd.md#provisioned-production-integration).


The deployment pauses provider claims through `deploy/production-provider-state.cjs`, waits for active attempts and worker cleanup, switches Web/controller images, then restores the saved provider state. A controller change waits for managed ASGs to drain before installing the new controller. A failed switch leaves the provider paused and records the recovery backup path.

For runner-only changes, drain the affected pool, restore the previous launch-template default and allow the controller to replace workers. Existing run, attempt and log records remain in PostgreSQL throughout the rollout.

Before switching, follow the [database upgrade procedure](../db/README.md) for schemas 84 through 88. If schema 88 commits and a later check fails, retry with the matching image or restore the complete pre-upgrade recovery point before restarting the previous release.

## Blue-green Web upgrades

Use this Release option when old and new Web can share the running PostgreSQL
schema, repository and artifact storage, and serve the same runner, job API and
Git protocols. Check the candidate against the installed controller and SSH
versions as well as the running Web. SSH can be several Web releases behind.
Review compatibility in both directions before enabling this mode for a SHA so
rollback can serve writes that have already reached the new Web. Confirm current
PostgreSQL and volume recovery coverage before approval. This mode runs no
migration and does not stop writers to make an offline backup. Use the regular
upgrade for a migration, a controller replacement or a change that requires
switching Web and SSH together. The path checks are conservative, so use a
drained release to establish the baseline if a guarded file changed even when
the change was formatting-only. Existing external blob storage works when both
Web images use the same storage code and read-only Compose binds. Each Web instance checks that it can list one object
under each configured S3 prefix before receiving traffic. The first
release with the startup storage snapshot must use a drained upgrade. During
subsequent blue-green releases keep the storage configuration stable while the
shared credential provider continues its normal refreshes. Use the drained
upgrade for storage or OIDC configuration changes.

Provision these settings on the host before using the Release option.

- Bind the primary and bridge Web ports to loopback. Set `MOONHUB_HTTP_PORT` to
  the current Compose Web port and `MOONHUB_WEB_BRIDGE_PORT` to a distinct unused
  port in `production.env`. The host must have capacity for two Web processes.
- Configure Nginx using [the location example](nginx-web-location.conf.example).
  Use the managed upstream in every MoonHub Web location, including any
  dedicated routes for release uploads and Git HTTP traffic. Keep the existing
  TLS, access rules, timeout and request size settings. Use the example map and
  response header so a loopback request identifies the upstream that actually
  served it. Point
  `MOONHUB_NGINX_WEB_UPSTREAM_FILE` at the root-managed include, initially set
  to the primary port. The HTTPS virtual host must also accept loopback probes
  with the normal production hostname and certificate. Use the Nginx master
  PID file at `/run/nginx.pid` or configure `MOONHUB_NGINX_PID_FILE`.
  The root deployment script must be able to inspect Nginx worker file
  descriptors via Linux procfs. Avoid separate Nginx restarts or reloads during a
  handoff. Keep Nginx's unlimited worker shutdown timeout so earlier workers can
  finish in-flight requests.
- Install the [updated wrapper and SSM document](github-cd.md#provisioned-production-integration).
  The Release explicitly requests `web_blue_green=true` for the reviewed SHA.

Before reserving a release draft, the host checks the candidate against the
running Web and SSH revisions, verifies the shared database, blob storage, OIDC
and Compose settings, and confirms the unchanged controller is active. The running Web must
already support the shared scheduler epoch introduced in this rollout. Install
that version once with a drained release. Overlapping Web instances then keep
the same schedule scan start time and take turns scanning on the shared volume.
A refusal at this stage leaves the draft free for a drained dispatch. The check
prepares images from the approved SHA and restores the source checkout. Deployment
rechecks eligibility before routing traffic. It starts a bridge Web container
from the candidate image on the second port. After checking health and all
configured OIDC public signing keys, Nginx sends new requests to the bridge and
drains prior proxy workers before Compose replaces the primary Web.
Nginx verifies the upstream on the login, runner, job API, CI Git checkout,
artifact and cache routes before each old backend is retired. After Nginx
returns traffic to the healthy primary, the release verifies health and records
the deployment receipt before removing the bridge.
Existing runner attempts, API clients and SSH sessions continue during the
handoff. Cache, upload and Git traffic keep the original hostname and paths.

A failed handoff restores the previous image and route when possible. The host
keeps the bridge available while recovering the primary. If recovery times out,
leave the bridge and the rollback receipt in the production checkout's Git
directory in place.
After checking the deployment log and both containers, rerun the same blue-green
release. It recovers the primary using the local journaled images before
preparing a new image set or checking the controller. To recover without
retrying publication, run `./deploy/production.sh recover-web` from the same
production checkout. Leave the deployment settings and OIDC file in place until recovery
finishes. If the shell was forcibly killed and left its directory lock behind,
verify that the deployment processes have exited before removing the empty
lock directory. Resolve a pending Web rollout before changing the checkout,
replacing the controller or restoring an offline backup. For a restore of the
same project, set `MOONHUB_DEPLOY_LOCK_DIR` to its production deployment lock.
After both handoffs finish,
verify `MOONHUB_WEB_BLUE_GREEN_OK:<SHA>` and `MOONHUB_DEPLOY_OK:<SHA>` in the run.

Before enabling this mode on a production host, run a long job that uses a job
token to call the MoonHub API while sending logs and uploading an artifact. In a
compatible test deployment, switch Web during the job and exercise rollback.
Verify continuous API access and successful completion of the same attempt.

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

Keep old ECR application images and previously verified native VM launch-template
versions until rollback is no longer needed. Controller backups contain credentials: keep 0700
directories and 0600 files. Web backup retention does not delete controller backups;
remove obsolete controller bundles manually after verifying a newer recovery point.

## IAM responsibilities and launch-template authorization

There are three different AWS identities. Do not assume that a successful command
from an operator laptop proves that the production controller can run it.

| Identity | Required access |
| --- | --- |
| Provisioning operator | Create/update dedicated ECR, roles and instance profile, security group, launch templates and zero-capacity ASGs; install the scoped controller/worker policies. |
| Web instance role / controller | Describe the dedicated cloud resources, read the launch-template default when additional capacity is needed, scale and drain ASGs, provision the instance-scoped SSM parameter, disable IMDS and disassociate the bootstrap role. Scope the mutating actions and PassRole to the intended pool. See the Linux and Windows VM guides for the isolation and volume checks. Image publication additionally requires ECR push access. |
| Worker instance role | SSM managed-instance connectivity and get/decrypt only the instance's tagged bootstrap parameter. Install the platform VM runtime bundle during AMI preparation. |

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

## Verification

Run the deployment and release regression suites before publication.

```sh
node --test scripts/production-deploy-test.cjs scripts/deploy-script-test.cjs
python3 scripts/runner-release-test.py
```

Verify Web and SSH health through the SSM deployment document. Verify each VM pool with a canary checkout workflow and confirm that the instance, bootstrap parameter and root volume are retired after the job.

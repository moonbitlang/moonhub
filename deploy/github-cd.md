# GitHub continuous deployment

GitHub is this repository's development entry point for code, PRs, Issues,
merges and CI. See [CI configuration and cutover](../docs/github-ci.md).

A protected fast-forward to `production` triggers `Production deployment`. It
requires a successful full CI run and `CI required` job for the exact push SHA
from a `codex/release/**` branch before calling the reusable deployment workflow.
Manual dispatch on `production` retries deployment and uses the same SHA check.
PRs do not deploy.

Deployment retains the shared `moonhub-production` concurrency group with
`cancel-in-progress: false`. The GitHub environment allows only `production`
and OIDC permission is scoped to the deployment job. Production images are built
on EC2 and published to ECR. GitHub invokes SSM with the checked SHA.

The release that introduces schema 63 must upgrade Web and the SSH receive
hooks together. The hooks enqueue comparison refreshes when public refs change.
The Web worker reconciles open merge requests after the migration.

## Opt-in release images from CI

The default `PRODUCTION_IMAGE_SOURCE=ec2` uses the existing EC2 build path and
SSM document version 1. The registry path can be tested before enabling it for
production. Use the same ECR prefix in release CI and on the target host.

1. Provision three private ECR repositories with immutable tags under
   `moonhub-release/web`, `moonhub-release/runner` and `moonhub-release/controller`.
   Retain the deployed digests and the images needed for rollback. Keep the
   existing `moonhub-runner` repository for the EC2 build mode.
2. Create the GitHub environment `release-images` with selected release branch
   policies and required reviewers, with self-review disabled. Bind a dedicated
   AWS OIDC role to this repository's `release-images` environment subject and
   `sts.amazonaws.com` audience. Allow `ecr:GetAuthorizationToken` and the ECR
   layer upload, layer availability, `DescribeRepositories` and `PutImage` actions
   scoped to the three release repositories. Configure `AWS_RELEASE_IMAGE_ROLE_ARN`,
   `AWS_REGION` and `RELEASE_ECR_PREFIX` in that environment, then set the repository variable
   `RELEASE_IMAGE_PUBLISH=1`. After checking development ancestry, the
   `Docker SSH` job uploads the tested images as a seven-day artifact. The
   protected publisher verifies the archive checksum, loads the same images
   and pushes `SHA-RUN_ID-RUN_ATTEMPT` tags. Publication uses a new tag on a
   rerun. The five images are Web, Controller and the Debian 12, Ubuntu 22.04
   and Ubuntu 24.04 runners. Ubuntu runners share the Runner repository and
   append `-ubuntu-22.04` or `-ubuntu-24.04` to the batch tag. Debian acceptance
   reuses the production image from Bake; it never rebuilds that tag.
   Rerun all jobs if the archive expires. The release gate requires all
   six checks plus publication when enabled.
3. On a deployment test host, give the instance role `ecr:GetAuthorizationToken`
   and `ecr:DescribeImages`, `ecr:BatchGetImage` and `ecr:GetDownloadUrlForLayer`
   on the release repositories. Configure `MOONHUB_RELEASE_ECR_PREFIX` in its
   `production.env`, check out the validated SHA, and exercise
   `deploy/production.sh pull-release RUN_ID-RUN_ATTEMPT`. The command resolves
   the three core tags plus the variants required by the installed DinD ownership
   policy, always including Debian. It pulls by digest, verifies Linux AMD64,
   the full revision and the actual build arguments recorded in image labels,
   and records the set in the controller state's `release-images`
   directory. Retrying the same batch reuses its recorded digests. A newly
   verified batch for the same SHA gets its own record and local image tags.
   Keep this directory with controller state for recovery.
   Receipts include `environment_digests`; older receipts are backfilled from
   the same immutable batch tags. Missing or invalid variants fail before any
   service pause. Host-local build settings do not describe CI artifacts.
4. For the production cutover, grant the Web instance role the same ECR read
   access, configure its prefix, and install the updated root-owned host wrapper.
   Publish the tracked SSM document as version 2 and keep version 1 available.
   When enabling the repository variable `PRODUCTION_IMAGE_SOURCE=ci`, use a
   SHA with successful release CI that includes the ECR publish step. The check
   forwards the successful publisher's run and attempt via SSM. The host pulls
   the full pinned set before waiting for tasks and performing the switch. To
   check that batch from the host, run `deploy/production.sh status RUN_ID-RUN_ATTEMPT`.
   Installed DinD controllers use the same preflight, acceptance, transactional
   switch and interrupted-release recovery as EC2 builds. Manifests and local
   image tags distinguish batches; status checks the requested SHA and batch.

CI image mode fails before the switch if publication or image verification is
missing. Restore the EC2 build route by setting `PRODUCTION_IMAGE_SOURCE=ec2`
and dispatching a production retry. This selects SSM version 1. To roll back an
already deployed release, use the existing Web and controller backups.

## Retired outbound mirror

Disable this repository's MoonHub outbound mirror to
`git@github.com:moonbitlang/moonhub.git` and remove its `moonhub-outbound-mirror`
write-enabled GitHub deploy key during cutover. Keep the separate production
read-only key below. Also disable automatic push CI only for the old
`compiler/moonhub` repository, migrate active MRs to GitHub PRs before closing
them, cancel remaining checks and wait for running tasks. Other repositories'
pipelines, runners, providers and ASGs remain operational. These runtime actions
require separate verification; editing this documentation does not perform them.

## Provisioned production integration

- AWS account `242126390740`, region `us-west-2`.
- Web instance `i-0deb710f732cea73c` (`moonhub-web`).
- IAM role `moonhub-github-deploy`, trusting only the GitHub repository's
  `production` environment through the existing GitHub OIDC provider.
- GitHub environment `production`, allowing deployment from `production` only.
- Environment variables `AWS_REGION`, `AWS_DEPLOY_INSTANCE_ID` and
  `AWS_DEPLOY_ROLE_ARN`; no stored AWS access keys.
- SSM command document `MoonHub-Deploy`, pinned to version `1` for EC2 builds
  and version `2` for CI-built images.
  The role can send only this document to this Web instance and read command
  invocation status. It cannot send arbitrary shell documents or modify IAM.
- Root-owned `/usr/local/sbin/moonhub-github-deploy`, installed from
  `deploy/github-deploy.sh` during setup. Changing that tracked script requires
  an operator to reinstall it through SSM; a source push does not replace it.
- Host-only `/etc/moonhub/github_ed25519`, registered as a read-only deploy key
  for this repository, with GitHub's verified host key in
  `/etc/moonhub/github_known_hosts`.

The host wrapper takes a lock, refuses a dirty checkout or unexpected origin,
fetches `production`, and checks the requested full SHA against its current tip.
The transition wrapper can also fetch `master` before the branch is renamed.
Superseded commits are skipped. It only fast-forwards the production
checkout and invokes `deploy/production.sh upgrade`, preserving the existing
Compose volumes, secrets, backup process and provider/controller safeguards.
It verifies Web/SSH image revision labels and health, the controller and public
login endpoint before reporting success. A deployment failure remains
a failed Actions run; existing upgrade failure recovery still applies.

After GitHub CI passes, the wrapper builds on EC2 in the default mode or pulls
the checked release images in CI image mode. It then waits up to 20 minutes for
active pipeline attempts (including other repositories) to finish before invoking
the upgrade. The production script atomically refuses to switch if
another attempt started in the meantime. It then pauses every provider,
including any Docker/DinD provider, waits for cleanup, and restores each original
pause state on success or failure. Ready workers in unchanged secondary providers
can remain paused through the Web update; they do not have to be destroyed.
On a timeout or refusal, let tasks finish and retry `Production deployment` on `production`. If
the branch advanced, its newer workflow handles deployment.

An installed standalone DinD controller participates in that switch as well.
Deployment loads the matching image into its dedicated daemon and updates its
binary, startup image and saved provider image together. The tracked `status`
command verifies its release and configuration acknowledgement, so an older
independent executor prevents `MOONHUB_DEPLOY_OK` even when Web/SSH are healthy.
See the local DinD upgrade and recovery procedure in [production.md](production.md).

## Repository lock protocol upgrade

The control-lock and reader-lifetime protocols require a coordinated version
switch for both upgrade and rollback:

1. Stop accepting new SSH connections and terminate all existing SSH sessions.
2. Stop Web and all old-version workers and standalone management commands.
   Verify no old reader or writer survives outside those services.
3. Switch Web and SSH to matching versions, then reopen SSH after health checks.

The deployment scripts stop Web and SSH before replacement; preserve their
backup, draining, locking and health-verification steps. Never mix the previous
name-lock-only SSH implementation with Web cleanup that expects ID-based reader
locks, or the new SSH implementation with old cleanup. Old
`moonhub-write.lock` writers also cannot coexist with `.locks` writers. No database
or physical-directory migration is needed. Preserve `<repository-root>/.locks`,
including permanent `repository-readers/<id>.lock` files, across upgrades,
backups, cleanup and same-name rebuilds; never delete control files to clear a lock.

## Logs, retries and recovery

Use the GitHub Actions run and its deployment job summary to find the SSM
command ID and commit. The complete root-private log stays at
`/var/log/moonhub/deploy-SHA.*`; SSM/Actions receives its last 16 KB to avoid
SSM's output truncation hiding the final verification result.

The SSM document limits execution to one hour. Actions waits up to 75 minutes
for command completion; if Actions is interrupted, inspect the original SSM
command before retrying. Host locking serializes deployments even if the
workflow is canceled. GitHub workflow cancellation does not undo a deployment.

To retry, dispatch `Production deployment` on `production`. If the full release CI
needs to be rerun, rerun it from the exact candidate in Actions. To stop future
deployments, disable `Production deployment` in GitHub Actions.
Inspect the active SSM command before changing a running upgrade. For rollback, use
the matching Web/controller backups described in [production.md](production.md).
Automatic CD refuses non-fast-forward updates, including a rewritten production branch.

Local clones use GitHub as their development remote. The production checkout
fetches GitHub with its host-only read key. Retiring the outbound mirror must
not revoke this production key. Neither SSH key is an AWS credential.

Validate changes with `node --test scripts/github-deploy-test.cjs` and
`node --test scripts/production-deploy-test.cjs scripts/production-dind-test.cjs`.
These deployment regressions also run in `Self-check`. A real `production` push must also produce
`MOONHUB_DEPLOY_OK:SHA` and matching healthy production image revisions.

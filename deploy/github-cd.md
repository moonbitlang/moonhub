# GitHub continuous deployment

GitHub is this repository's development entry point for code, PRs, Issues,
merges and CI. See [CI configuration and cutover](../docs/github-ci.md).

## Publish from the CLI

A manual `Release` run on `development` pins its trigger SHA. Its candidate job
compares runner build inputs against the last successful release. A dispatch
can also explicitly request a refresh after changing the external runner AMI
policy. The workflow runs full release CI and prepares a verified image archive
before requesting approval from `production`. The approved job publishes those
images to ECR and deploys the pinned SHA via SSM. It builds and tests AMIs for
the Linux or Windows pools whose inputs changed, or for all pools on a manual
refresh. Runner rollouts verify checkout on every managed pool. The workflow
publishes changed Mooncakes modules and the MoonHub skill, followed
by an immutable GitHub Release tagged `moonhub-release-<full SHA>`.

Start the run and capture its ID and URL from `gh`:

```sh
repo=moonbitlang/moonhub
gh workflow run release.yml --repo "$repo" --ref development
```

Use the runner refresh input when the production AMI, base-task-image or other
runner policy changed without a corresponding tracked source change:

```sh
gh workflow run release.yml --repo "$repo" --ref development -f refresh_runner_images=true
```

If `gh` does not return a run ID, use `gh run list --repo "$repo" --workflow
release.yml --branch development --event workflow_dispatch` to find your run.
Inspect the candidate SHA, runner image decision and CI results before approving:

```sh
run_id='REPLACE_WITH_RUN_ID'
gh run view "$run_id" --repo "$repo" --json headSha,headBranch,event,jobs,url \
  --jq '{headSha,headBranch,event,url,jobs:[.jobs[]|{name,status,conclusion}]}'
```

Before approving a database upgrade, confirm the host has
`MOONHUB_POSTGRES_CONFIG_DIR` configured and verify independent PostgreSQL
recovery coverage for the deployment window. See [production backup and
rollback](production.md#rollback).

When `Publish to production` is waiting, any user in the configured reviewer
list, including the workflow trigger user, approves using their own `gh` authentication. The review API
accepts an OAuth/classic token with the `repo` scope or a fine-grained token with
Actions read and Deployments write permissions. The query below returns an ID only if this account
can approve the waiting `production` job. Use the SHA reviewed above in the comment.

```sh
candidate='REPLACE_WITH_REVIEWED_FULL_SHA'
pending="repos/$repo/actions/runs/$run_id/pending_deployments"
run_sha=$(gh run view "$run_id" --repo "$repo" --json headSha,headBranch,event,workflowName \
  --jq 'select(.headBranch == "development" and .event == "workflow_dispatch" and .workflowName == "Release") | .headSha')
if [ -n "$run_sha" ] && [ "$run_sha" = "$candidate" ]; then
  environment_id=$(gh api "$pending" --jq \
    '.[] | select(.environment.name == "production" and .current_user_can_approve) | .environment.id')
  if [ -n "$environment_id" ]; then
    gh api --method POST "$pending" -F "environment_ids[]=$environment_id" \
      -f state=approved -f "comment=Reviewed full release CI for $candidate"
  else
    echo 'No pending production approval available to this reviewer.' >&2
  fi
else
  echo 'The run does not match the reviewed development release SHA.' >&2
fi
```

Monitor the approved run and verify the deployment and Release:

```sh
gh run watch "$run_id" --repo "$repo" --exit-status
gh run view "$run_id" --repo "$repo" --log | grep -F "MOONHUB_DEPLOY_OK:$candidate"
gh api "repos/$repo/git/ref/tags/moonhub-release-$candidate" --jq '.object.sha'
gh release view "moonhub-release-$candidate" --repo "$repo" \
  --json isDraft,isImmutable,tagName,url
```

The deployment marker confirms the controller, public login endpoint, and the
Web and SSH containers' health and exact image revision. When the candidate job
selects or the dispatch requests a runner refresh, also verify
`MOONHUB_RUNNERS_OK:<SHA>:<MANIFEST>` in
the logs. That marker confirms the manifest checksum, applied ASG versions and
checkout canaries on the intended AMIs and DinD digests. Check that `isDraft` is
false and `isImmutable` is true. A published Release records
that deployment and the Mooncakes stage completed. The module publication order
is shared types, domain, API, diff protocol, I/O, runner protocol, runner runtime, runner/provider, then CLI. The skill
has its own version and registry validation. See the
[CI and version checks](../docs/github-ci.md#full-release-ci).

## One-time cutover

1. Identify the last actually deployed revision from a successful SSM health
   marker and the live Web/SSH image labels. Set `RELEASE_BASELINE_SHA` to this
   commit. The latest completed MoonHub GitHub Release supplies the baseline on
   later runs. The last verified run before this migration was
   [49072869231](https://github.com/moonbitlang/moonhub/actions/runs/49072869231)
   for `791c0ebb542395c65da24c2a68cf7c73206d1bf8`. Check for a newer deployment
   before applying that value.

   ```sh
   gh variable set RELEASE_BASELINE_SHA --repo "$repo" --body "$deployed_sha"
   gh api --method PUT "repos/$repo/immutable-releases"
   gh api "repos/$repo/immutable-releases" --jq '.enabled'
   ```

2. Disable the former production push workflow and wait for any existing
   deployments to reach a terminal state, including their SSM commands. The
   workflow file still exists on the old branch even after the migration PR is
   merged. Disable it by ID before or during the cutover:

   ```sh
   gh workflow disable 432450532 --repo "$repo"
   gh api "repos/$repo/actions/workflows/432450532" --jq '.state'
   gh api --paginate "repos/$repo/actions/workflows/432450532/runs" \
     --jq '.workflow_runs[] | select(.status != "completed") | {id,status,html_url}'
   ```

3. Configure the `production` environment to accept exactly the `development`
   branch, require the release reviewers designated by the repository owner,
   allow reviewer self-approval and disable administrator bypass. The environment PUT replaces the reviewer settings,
   so inspect the existing rules and include the full approved reviewer list.
   For example, with a designated GitHub team ID:

   ```sh
   gh api "repos/$repo/environments/production"
   jq -n --argjson id "$reviewer_team_id" '{can_admins_bypass:false,
     prevent_self_review:false, reviewers:[{type:"Team",id:$id}],
     deployment_branch_policy:{protected_branches:false,custom_branch_policies:true}}' |
     gh api --method PUT "repos/$repo/environments/production" --input -
   gh api --method POST "repos/$repo/environments/production/deployment-branch-policies" \
     -f name=development -f type=branch
   gh api "repos/$repo/environments/production/deployment-branch-policies"
   ```

   Remove the former `production` branch entry by its ID at cutover with `gh api
   --method DELETE "repos/$repo/environments/production/deployment-branch-policies/$policy_id"`.
   Check the final branch policy and reviewer settings with the GET endpoints.

4. Copy `AWS_RELEASE_IMAGE_ROLE_ARN` and `RELEASE_ECR_PREFIX` from `release-images`
   into the `production` environment using `gh variable set --env production`.
   Keep the ECR publishing and deployment IAM roles separate. The ECR role's
   OIDC trust must include `repo:moonbitlang/moonhub:environment:production` with
   audience `sts.amazonaws.com`, while its permissions remain scoped to the ECR
   release repositories. Inspect the trust with `aws iam get-role` and replace
   the old `release-images` subject with the `production` subject using
   `aws iam update-assume-role-policy --policy-document file://...` before the
   first release. The deployment role already uses the `production` subject.

   The `production` environment also holds `MOONCAKES_CREDENTIALS`. Use the
   complete credentials file for an account authorized to publish all nine
   modules and the skill, and set it through standard input if it needs rotation:

   ```sh
   gh secret set MOONCAKES_CREDENTIALS --repo "$repo" \
     --env production < /private/path/mooncakes-credentials.json
   ```

5. The release workflow uses the built-in `GITHUB_TOKEN` with Actions read and
   Contents write permissions. No additional GitHub App credentials are
   required. Keep GitHub's immutable Release setting enabled as configured in
   step 1.

6. Install the reviewed `deploy/github-deploy.sh` as root on `moonhub-web` at
   `/usr/local/sbin/moonhub-github-deploy` with mode `0755`, using an existing
   authorized SSM session or Run Command. Compare its checksum with the reviewed
   file. Complete the [runner release setup](runner-releases.md#one-time-setup).
   Publish [the tracked SSM document](github-deploy-document.json) as version `5`
   of `MoonHub-Deploy`. It accepts an empty runner manifest for application-only
   releases, a verified manifest checksum for runner updates, and a separate
   drain-only operation before deployment:

   ```sh
   aws ssm update-document --region us-west-2 --name MoonHub-Deploy \
     --document-version '$LATEST' --document-format JSON \
     --content file://deploy/github-deploy-document.json \
     --query 'DocumentDescription.DocumentVersion' --output text
   aws ssm get-document --region us-west-2 --name MoonHub-Deploy --document-version 5
   ```

   If version 5 already exists, compare its content and use the reviewed version
   pinned by `scripts/github-deploy.cjs`. Keep versions 1 through 3 available.
   The updated wrapper handles their original arguments.

7. After the release workflow reaches `development` and the first approved run
   completes and passes validation, retire the old release branch/PR path,
   the `RELEASE_IMAGE_PUBLISH` variable and the former `release-images` branch
   access. The new workflow and host need no `production` branch. Treat the old
   ref as recovery information until the first release and its retry path have
   been verified. Deleting the protected ref is a separate cleanup step.

## CI image batches

The approved job loads the checksum-verified archive from Docker SSH and pushes
the application image to `moonhub-release/web` with an immutable
`SHA-RUN_ID-RUN_ATTEMPT` tag. A runner update adds the controller and three
runner images in `moonhub-release/controller` and `moonhub-release/runner`.
Ubuntu runner variants append `-ubuntu-22.04` or `-ubuntu-24.04`. Keep the
scoped ECR permissions, immutable tags and digests needed for rollback.

`PRODUCTION_IMAGE_SOURCE=ci` (the default) passes the published batch to SSM.
The host uses `MOONHUB_RELEASE_ECR_PREFIX` from `production.env`, resolves each
image by digest, verifies Linux AMD64, the full revision and recorded build
arguments, and records the set in the controller state's `release-images`
directory. `deploy/production.sh status RUN_ID-RUN_ATTEMPT` checks its installed
state. Preserve the digest receipts with the controller state. An earlier
verified deployment of the same SHA keeps its original batch on retry.
`PRODUCTION_IMAGE_SOURCE=ec2` selects the existing host build route while the
approved job still publishes the tested batch to ECR.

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
- GitHub environment `production`, allowing the approved `development` release run.
- Environment variables `AWS_REGION`, `AWS_DEPLOY_INSTANCE_ID` and
  `AWS_DEPLOY_ROLE_ARN`; no stored AWS access keys.
- SSM command document `MoonHub-Deploy`, version `5` for approved releases.
  The role can send only this document to this Web instance and read command
  invocation status. It cannot send arbitrary shell documents or modify IAM.
- Root-owned `/usr/local/sbin/moonhub-github-deploy`, installed from
  `deploy/github-deploy.sh` during setup. Changing that tracked script requires
  an operator to reinstall it through SSM; a source push does not replace it.
- Host-only `/etc/moonhub/github_ed25519`, registered as a read-only deploy key
  for this repository, with GitHub's verified host key in
  `/etc/moonhub/github_known_hosts`.

The host wrapper locks deployment, checks the checkout and its origin, fetches
the requested full SHA, and switches to it with detached HEAD. It compares the
candidate to the local checkout to prevent backward or divergent updates. It
preserves the Compose volumes, secrets and existing upgrade path. After health
checks it records the verified SHA and image batch in the checkout's Git
directory so a retry can verify an already healthy deployment in place.

The Release workflow first runs a separate SSM drain command, which waits up to
95 minutes for active pipeline attempts across repositories. It verifies
`MOONHUB_DRAIN_OK:<SHA>` before starting deployment. The deployment also checks
for newly active attempts with a short deadline and pauses every provider,
including any Docker/DinD provider, waits for cleanup, and restores each original
pause state on success or failure. Ready workers in unchanged secondary providers
can remain paused through the Web update; they do not have to be destroyed.
On a timeout or refusal, let tasks finish and rerun the original release.

An installed standalone DinD controller participates in that switch as well.
Deployment loads the matching image into its dedicated daemon and updates its
binary, startup image and saved provider image together. The tracked `status`
command verifies its release and configuration acknowledgement, so an older
independent executor prevents `MOONHUB_DEPLOY_OK` even when Web/SSH are healthy.
See the local DinD upgrade and recovery procedure in [production.md](production.md).

## CI checkout transport upgrade

The server and runner must switch together when a release removes
`/source-bundle`. Drain and pause affected providers during the switch. Update
both the worker and its task image for independently managed pools, including
`linux-vm-asg`, before resuming those pools. Roll back the server and runner
versions together if the switch fails.

Verify `/-/ci-source/` reaches Web with the Authorization header and streams
Git responses through the reverse proxy. Rerun a previously failing MoonHub
job on the updated pool and verify checkout fetches the run's recorded SHA.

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

The SSM drain command and deployment command can each run for up to 120 minutes.
GitHub tracks their sequential execution within the 360-minute publish job. If
Actions is interrupted, inspect the original SSM command before retrying. Host
locking serializes deployments even if the workflow is canceled. GitHub workflow
cancellation does not undo a deployment.

After checking the previous SSM command, use `gh run rerun "$run_id" --repo
"$repo" --failed` to retry a failed release. The original run retains its SHA.
The approved job uses a fresh ECR batch tag, re-verifies a healthy deployment
of the same SHA, and resumes Mooncakes publication. Existing module packages
and skills from a previous attempt must match the packaged content before the
workflow accepts them. After approval, the eligibility check reads existing
release records. A new draft is created after the images are ready and the
drain succeeds, immediately before sending the production deployment command.
Failures in image preparation or drain leave no new draft. Once reserved, the
release blocks a newer SHA until the original run finishes. The draft links to
the workflow that created it. If the OCI image archive expired, or the Windows
bundle expired before an AMI manifest was saved, rerun the entire original
workflow with `gh run rerun
"$run_id" --repo "$repo"`. This rebuilds and retests the same candidate.
A reviewer may need to approve the retry through the same CLI steps. The retry
uses the original pinned SHA and the same runner input comparison.

To stop future deployments, run `gh workflow disable release.yml --repo "$repo"`.
For rollback, use the matching PostgreSQL, Web and controller backups described in
[production.md](production.md). Resolve any pending draft and partial registry
publication before starting a different release.

Older workflows created the draft before image preparation. If one of those
drafts blocks a newer release, inspect every attempt for its SHA. A draft can
be removed if the production deployment and Mooncakes publication never ran
and no release tag exists. If any attempt reached deployment, inspect the SSM
command and resume the original run.

If the final step reports a mutable Release, enable immutable releases and
remove only the failed, mutable release record while retaining its exact tag.
Then rerun the original workflow to recheck deployment and republish the record.
The previous successful Release remains the version baseline.

Local clones use GitHub as their development remote. The production checkout
fetches GitHub with its host-only read key. Retiring the outbound mirror must
not revoke this production key. Neither SSH key is an AWS credential.

Validate changes with `node --test scripts/github-deploy-test.cjs` and
`node --test scripts/production-deploy-test.cjs scripts/production-dind-test.cjs`.
These deployment regressions also run in release CI. Every release produces
`MOONHUB_DEPLOY_OK:SHA`. A release with runner input changes also produces
`MOONHUB_RUNNERS_OK:SHA:MANIFEST`.

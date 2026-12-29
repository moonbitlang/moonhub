# GitHub continuous deployment

GitHub is this repository's development entry point for code, PRs, Issues,
merges and CI. See [CI configuration](../docs/github-ci.md).

## Publish from the CLI

A manual `Release` run on `development` pins its trigger SHA. Its candidate job
compares runner build inputs against the last successful release. A dispatch
can also explicitly request a refresh after changing the external runner AMI
policy. The approved job builds and cold-tests selected AMIs, creates immutable
numeric launch template versions and sets their defaults through the runner
image role. Runner AMI publication does not depend on the Web deployment,
PostgreSQL, or SSM. Existing workers keep their numeric template versions.
Controllers read the default version when they need additional capacity and use it
for newly launched workers. Application changes in the same candidate continue
through the regular Web and SSH deployment. Full release CI precedes the
`production` approval. Runner-only releases skip application image publication,
Web, SSM and PostgreSQL. Mixed runner/application releases deploy and health-check
the pinned application SHA before setting Launch Template defaults. Application
images are published only when that deployment is needed. The release builds and
tests AMIs for
the Linux or Windows pools whose inputs changed, or for all pools on a manual
refresh. The workflow publishes changed Mooncakes modules and the MoonHub skill,
followed by an immutable GitHub Release tagged `moonhub-release-<full SHA>` for
application releases.

Start the run and capture its ID and URL from `gh`:

```sh
repo=moonbitlang/moonhub
gh workflow run release.yml --repo "$repo" --ref development
```

For a reviewed, compatible Web-only upgrade on a host with the
[blue-green upstream configured](production.md#blue-green-web-upgrades), dispatch
with the Web option. The release still runs full CI, requires production approval,
and publishes the verified image set. Existing tasks can continue calling the same
MoonHub API origin throughout the switch.

```sh
gh workflow run release.yml --repo "$repo" --ref development -f web_blue_green=true
```

Use the runner refresh input when the production AMI, VM bundle or other
runner policy changed without a corresponding tracked source change:

```sh
gh workflow run release.yml --repo "$repo" --ref development -f refresh_runner_images=true
```

For an application-only recovery release, dispatch with `skip_runner_images=true`.
Full release CI still runs. To catch up deferred runner changes, dispatch with
`refresh_runner_images=true` after the application release completes.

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

The deployment marker confirms the public login endpoint, the pinned Web image
and healthy SSH. A blue-green release also verifies the retained SSH image and
the selected HTTPS upstream. When AMIs are selected, verify
the runner publication summary for their AMI IDs and numeric Launch Template
versions. Existing instances can continue on earlier versions while their
jobs finish. A pure runner release does not contact Web or SSM. Check
that the completed GitHub Release has `isDraft=false` and `isImmutable=true`.
Application releases also require the Mooncakes stage to complete. The module
publication order is shared types, domain, API, diff protocol, I/O, runner
protocol, runner runtime, runner/provider, then CLI. The skill has its own
version and registry validation. See the
[CI and version checks](../docs/github-ci.md#full-release-ci).

If runner AMI cold testing fails after the pinned application SHA passes
production health verification, dispatch a new Release after fixing the runner
image issue. The workflow can resume the existing untagged release draft when
the failed release run is complete, the old candidate is an ancestor of the new
candidate, and the old run failed during runner AMI cold testing after health
verification. The new run still requires full CI and production approval. It
retargets the draft to the newly tested SHA and publishes the AMIs through their
Launch Template defaults before finishing the immutable release. Other pending
drafts continue to block publication.

## Release configuration

Use immutable releases. The latest completed MoonHub GitHub Release supplies
the baseline for version checks. Verify the setting with
`gh api "repos/$repo/immutable-releases" --jq '.enabled'`.

1. Configure the `production` environment to accept exactly the `development`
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

2. Set `AWS_RELEASE_IMAGE_ROLE_ARN` and `RELEASE_ECR_PREFIX` in `production`.
   Keep the ECR publishing and deployment IAM roles separate. The ECR role's
   OIDC trust must include `repo:moonbitlang/moonhub:environment:production` with
   audience `sts.amazonaws.com`, while its permissions remain scoped to the ECR
   release repositories.

   The `production` environment also holds `MOONCAKES_CREDENTIALS`. Use the
   complete credentials file for an account authorized to publish all nine
   modules and the skill, and set it through standard input if it needs rotation:

   ```sh
   gh secret set MOONCAKES_CREDENTIALS --repo "$repo" \
     --env production < /private/path/mooncakes-credentials.json
   ```

3. The release workflow uses the built-in `GITHUB_TOKEN` with Actions read and
   Contents write permissions. No additional GitHub App credentials are
   required. Keep GitHub's immutable Release setting enabled.

4. Install the reviewed `deploy/github-deploy.sh` as root on `moonhub-web` at
   `/usr/local/sbin/moonhub-github-deploy` with mode `0755`, using an existing
   authorized SSM session or Run Command. Compare its checksum with the reviewed
   file. Complete the [runner release setup](runner-releases.md#one-time-setup).
   Keep version `6` of `MoonHub-Deploy` for standard releases. It accepts an empty
   runner manifest for application-only
   releases, a verified manifest checksum for runner updates, and a separate
   drain-only operation before deployment. The blue-green option uses version
   `7` of the same document, with the existing inputs and the added
   `WebBlueGreen` and `WebBlueGreenPreflight` flags. Install the updated wrapper
   before publishing version `7`.

   ```sh
   aws ssm update-document --region us-west-2 --name MoonHub-Deploy \
     --document-version '$LATEST' --document-format JSON \
     --content file://deploy/github-deploy-document.json \
     --query 'DocumentDescription.DocumentVersion' --output text
   aws ssm get-document --region us-west-2 --name MoonHub-Deploy --document-version 7
   ```

   Verify the document against the version pinned by `scripts/github-deploy.cjs`.

## CI image batches

The approved job loads the checksum-verified application archive from Docker SSH and pushes Web and controller images to their immutable ECR tags. VM runner bundles are uploaded as workflow artifacts and become AMIs through the independent runner release step.

`PRODUCTION_IMAGE_SOURCE=ci` (the default) passes the published application batch to SSM.
The host uses `MOONHUB_RELEASE_ECR_PREFIX` from `production.env`, resolves each
image by digest, verifies Linux AMD64, the full revision and recorded build
arguments, and records the set in the controller state's `release-images`
directory. `deploy/production.sh status RUN_ID-RUN_ATTEMPT` checks its installed
state. Preserve the digest receipts with the controller state. An earlier
verified deployment of the same SHA keeps its original batch on retry.
`PRODUCTION_IMAGE_SOURCE=ec2` selects the existing host build route while the
approved job still publishes the tested batch to ECR.

## Repository access

Keep the production read-only key separate. Keep outbound mirroring and
push CI disabled for `compiler/moonhub` and the `moonhub-outbound-mirror`
write key revoked. Leave other repositories and their providers unchanged.

## Provisioned production integration

- AWS account `242126390740`, region `us-west-2`.
- Web instance `i-0deb710f732cea73c` (`moonhub-web`).
- IAM role `moonhub-github-deploy`, trusting only the GitHub repository's
  `production` environment through the existing GitHub OIDC provider.
- GitHub environment `production`, allowing the approved `development` release run.
- Environment variables `AWS_REGION`, `AWS_DEPLOY_INSTANCE_ID` and
  `AWS_DEPLOY_ROLE_ARN`; no stored AWS access keys.
- SSM command document `MoonHub-Deploy`, version `6` for standard releases and
  version `7` for an approved blue-green Web release.
  The role can send only this document to this Web instance and read command
  invocation status. It cannot send arbitrary shell documents or modify IAM.
- Root-owned `/usr/local/sbin/moonhub-github-deploy`, installed from
  `deploy/github-deploy.sh` during setup. Changing that tracked script requires
  an operator to reinstall it through SSM; a source push does not replace it.
- Host-only `/etc/moonhub/github_ed25519`, registered as a read-only deploy key
  for this repository, with GitHub's verified host key in
  `/etc/moonhub/github_known_hosts`.

The host wrapper locks deployment, checks the checkout and its origin, fetches
the requested full SHA, and switches to it with detached HEAD for application
deployments. It compares the candidate to the local checkout to prevent backward
or divergent updates. It preserves the Compose volumes, secrets and existing
upgrade path. After health checks it records the verified SHA and image batch
in the checkout's Git directory so a retry can verify an already healthy
deployment in place. Runner-only refreshes preserve the installed Web checkout
and use the approved candidate source for runner scripts and image release data.

Standard application releases run a separate SSM drain command, which waits up to
95 minutes for active pipeline attempts across repositories. It verifies
`MOONHUB_DRAIN_OK:<SHA>` before starting deployment. The deployment also checks
for newly active attempts with a short deadline and pauses every provider,
including managed VM providers, waits for cleanup, and restores each original
pause state on success or failure. Ready workers in unchanged secondary providers
can remain paused through the Web update; they do not have to be destroyed.
Runner-only releases do not invoke this drain operation or SSM. The ASG
controller reads the Launch Template default when it needs capacity and drains
old-version instances after their active jobs finish. On an application drain
timeout or refusal, let tasks finish and rerun the original release.

Blue-green releases run an approved SSM preflight and verify the pinned SHA
marker before reserving a draft. The switch verifies the new Web image, the
existing SSH image and the HTTPS upstream on the job API routes. The deployment
receipt records the retained SSH image ID for a
retry or a subsequent runner-only release. Schema migrations and incompatible
runner, repository lock or controller changes use the standard drained release.

Standard application GitHub Releases deploy Web and SSH. The runner image role publishes
ASG AMIs and Launch Template defaults in its independent release step. The
VM controllers and AMI bundles use the independent runner release step.

## CI checkout transport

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
backup, draining, locking and health-verification steps. Preserve `<repository-root>/.locks`,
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

If a release CI check fails, its matrix cancels the remaining parallel checks.
Rerun the entire workflow to recheck the same candidate and rebuild its tested
artifacts. Use a new dispatch on `development` when the fix is in a later SHA.

After checking the previous SSM command, use `gh run rerun "$run_id" --repo
"$repo" --failed` to retry a failed production publish job. The original run retains its SHA.
The approved job uses a fresh ECR batch tag, re-verifies a healthy deployment
of the same SHA, and resumes Mooncakes publication. Existing module packages
and skills from a previous attempt must match the packaged content before the
workflow accepts them. After approval, the eligibility check reads existing
release records. A new draft is created after the images are ready and the
drain or blue-green preflight succeeds, immediately before sending the production
deployment command. Failures before this point leave no new draft. Once reserved, the
release blocks a newer SHA while its original run is active. After that run
finishes, only the runner AMI cold-test recovery described above can retarget
the untagged draft to a descendant candidate. The draft links to the workflow
that created it. If the OCI image archive expired, or the Windows
bundle expired before an AMI manifest was saved, rerun the entire original
workflow with `gh run rerun
"$run_id" --repo "$repo"`. This rebuilds and retests the same candidate.
A reviewer may need to approve the retry through the same CLI steps. The retry
uses the original pinned SHA and the same runner input comparison.

To stop future deployments, run `gh workflow disable release.yml --repo "$repo"`.
For rollback, use the matching PostgreSQL, Web and controller backups described in
[production.md](production.md). Resolve any pending draft and partial registry
publication before starting a different release, except for the verified runner
AMI cold-test recovery described above.

If the final step reports a mutable Release, enable immutable releases and
remove only the failed, mutable release record while retaining its exact tag.
Then rerun the original workflow to recheck deployment and republish the record.
The previous successful Release remains the version baseline.

Local clones use GitHub as their development remote. The production checkout
fetches GitHub with its host-only read key. Keep that key read-only.

Validate changes with `node --test scripts/github-deploy-test.cjs` and
`node --test scripts/production-deploy-test.cjs`.
These deployment regressions also run in release CI. Every release produces
`MOONHUB_DEPLOY_OK:SHA`. A release with runner input changes also produces
`MOONHUB_RUNNERS_OK:SHA:MANIFEST`.

# Production runner releases

The current production MoonHub service is `https://moonhub-dev.mooncakes.io`.
The runner acceptance repository is stored under the dedicated `runner-release`
team, while its canary jobs are dispatched to and verified by this production
MoonHub service. It provides a private, isolated checkout target for each active
release-managed runner pool.

The `Release` workflow compares runner inputs with the last successful release
before requesting its existing `production` approval. Full release CI always
tests runner code. After approval, the workflow publishes OCI images and builds
AMIs for the selected Linux or Windows pools. It extracts the Linux runtime
from the tested Ubuntu images in the verified release archive and uses the
checksum-verified Windows bundle for Windows builds. Each selected pool gets
a private, encrypted AMI that passes a test on a fresh EC2 instance.
The Linux test starts the task image through its configured entrypoint and
requires its Docker daemon and runner probe to start within the job lease.
It also runs `xxd` as the task user in the assembled image.

The production deploy checks the AMI manifest checksum before updating Web/SSH.
The existing deployment pause holds release-managed ASGs across that switch.
The deploy creates numeric launch template versions for new AMIs, changes the
selected provider bindings and waits for controller acknowledgements and ASG
configuration. It records the currently applied AMIs and template versions
for the other pools in the deployment journal. Paused pools apply the new
template while paused. Every unpaused updated pool then runs its matching job
from the dedicated runner acceptance repository on MoonHub. Deployment checks
the pinned workflow commit, attempt conclusion, provider ID, successful
`checkout` and `verify-head` steps, and actual EC2 AMI. A failed canary restores
the previous provider bindings. Publication to Mooncakes and GitHub requires
`MOONHUB_DEPLOY_OK`. Runner updates also require `MOONHUB_RUNNERS_OK` after all
canaries pass.

The candidate job selects AMIs by platform based on tracked build inputs.
Changes to the runner binary, shared dependencies, protocol, or shared
toolchain select both platforms. Ubuntu image and Linux AMI inputs select
Linux, and Windows bundle and install inputs select Windows. Application and
cleanup-only changes keep existing runner bindings. A selected rollout verifies
the managed ASG pools. DinD images are updated through the standalone host
procedure. If only the external `RUNNER_RELEASE_POLICY` or its base AMIs
changed, dispatch Release with `refresh_runner_images=true` to rebuild all pools.

## One-time setup

1. Inventory the production Linux and Windows disposable pools, including any
   Ubuntu 22.04 or project-specific Linux providers and both ASGs of a Spot
   provider. Identify each provider ID, ASG name, numeric launch template and
   its independently prepared base AMI. Standalone providers, DinD and macOS
   use their own lifecycle. Preflight rejects enabled
   Linux and Windows ASG providers missing from the release policy.
2. Set up a private S3 bucket in the AWS release region with public access
   blocked. Use the `moonhub-runner-releases/` prefix. The release builder
   uploads by SHA and checksum using conditional writes. The workflow retains
   runner release objects for 90 days. Create dedicated
   EC2 Image Builder infrastructure configurations in isolated subnets with no
   inbound access and automatic termination on failure. Use Image Builder's
   service role and instance profiles with managed-image build and SSM access,
   plus read access to the runner bundle prefix. Build/test instances should
   have no production host, provider, or registry-write credentials. Allow
   outbound S3, SSM and the installer dependencies required by the base AMIs.
   Check the regional Image Builder and EC2 quotas for one concurrent build
   per configured pool.
3. Prepare trusted, never-enrolled base AMIs. A Linux base needs AMD64 Ubuntu,
   Docker, AWS CLI and SSM. Grant the builder instance role read access to the
   pool's `linux-ci-v1` task image in ECR.
   Image Builder authenticates to the account's regional ECR repository, pulls
   the configured image reference and verifies its image ID before building
   the runner AMI.
   Pull the exact ECR reference on the Linux AMD64 base AMI before running
   `docker image inspect --format '{{.Id}}' IMAGE` to record `base_task_id`.
   Docker's containerd image store can report the registry image digest as
   the image ID. The release overlays the runner, step launcher, Actions runtime,
   and `xxd` from the selected Ubuntu image onto this base. Use a
   runtime `selector` no newer than either the host or the container distribution.
   A Windows base needs Windows Server 2025 x64, EC2Launch v2, SSM Agent,
   AWS CLI 2.38.6 and Visual Studio Build Tools 17.14.37906.3 with SDK 26100.
   The release build verifies those pinned versions and reuses them when present.
   It installs AWS CLI or Build Tools only when the base does not have the pinned
   version. Size each image's
   root disk for its base snapshot and installation. Leave the production launch
   template's root snapshot ID unset so the root comes from the new AMI. Set the
   disk size to at least the resulting snapshot size if overriding it.
4. Create a GitHub OIDC role with the same `production` trust as the ECR
   publishing role and a two-hour session limit. Give it `s3:GetObject`,
   `s3:PutObject` on the runner release prefix and `s3:ListBucket` with
   `s3:prefix` scoped to `moonhub-runner-releases/*` for bundle and manifest
   lookup. Manifests are stored under a key derived from their checksum so a
   refreshed external policy can publish a new immutable manifest for the same
   source SHA. Grant Image Builder `CreateComponent`, `CreateImageRecipe`,
   `CreateImage`, `TagResource`, `GetComponent`, `GetImageRecipe`, `GetImage`,
   `ListImages`, `ListImageBuildVersions`, `CancelImageCreation`, `DeleteImage`,
   `DeleteImageRecipe` and `DeleteComponent` on the applicable `moonhub-*`
   resources. Grant the runner image role `autoscaling:DescribeAutoScalingGroups`,
   `autoscaling:DescribeLaunchConfigurations`, `autoscaling:DescribeWarmPool` and EC2 `DescribeImages`,
   `DescribeInstances`, `DescribeFleets`,
   `DescribeSpotFleetRequests`, `DescribeLaunchTemplates`,
   `DescribeLaunchTemplateVersions` and `DescribeSnapshots`. These read actions
   require `Resource: "*"`. Scope `DeleteLaunchTemplateVersions` to the runner
   pools' configured launch template ARNs. Scope `DeregisterImage` to AMIs with
   a configured `MoonHubRunnerPool`, valid `MoonHubRelease` and
   `MoonHubRuntimeSHA256` tags. Scope `DeleteSnapshot` to snapshots tagged
   `MoonHubRunnerManaged=true`. Scope `CreateTags` to snapshots referenced by
   the candidate AMI ARNs, requiring `MoonHubRunnerManaged=true` and
   `MoonHubRunnerSnapshot=true` in the requested tags. Scope Image Builder delete
   actions to the generated `moonhub-*` image, recipe and component ARNs. Grant
   `s3:DeleteObject` on the runner release prefix for expiry cleanup.
   `s3:GetBucketVersioning` on the bucket selects the cleanup mode. If the
   bucket uses versioning, include `s3:ListBucketVersions` on the bucket and
   `s3:DeleteObjectVersion` on the prefix so expired object versions and delete
   markers can be removed.
   Grant `GetInfrastructureConfiguration` only on the infrastructure ARNs
   in the release policy. Provision the Image Builder service-linked role
   separately. The Web instance role needs `s3:GetObject` on release
   manifests, EC2 image, template and instance reads, ASG reads, and
   `ec2:CreateLaunchTemplateVersion` on the configured templates. The ASG
   controllers retain their existing update and launch permissions. Ensure
   their `ec2:RunInstances` AMI grants use `arn:aws:ec2:REGION::image/ami-*`
   with `ec2:Owner` set to the release account, `ec2:Public` set to `false`,
   and `ec2:ResourceTag/MoonHubRunnerPool` set to the allowed pool. EC2
   evaluates AMI resource ARNs with an empty account segment when Auto
   Scaling validates a launch template update. Keep the existing scoped
   subnet, instance, volume and PassRole conditions. The
   GitHub deployment role continues to invoke only the existing MoonHub SSM
   document on the Web instance.
5. In GitHub `production`, set `AWS_RUNNER_IMAGE_ROLE_ARN` and
   `RUNNER_RELEASE_POLICY`. Use the same pool keys as the host settings below.
   The policy has this shape, with example values replaced by live IDs.

   ```json
   {
     "bucket": "moonhub-runner-release-example",
     "pools": {
       "ubuntu24": {
         "platform": "Linux",
         "base_ami": "ami-00000000000000001",
         "infrastructure": "arn:aws:imagebuilder:us-west-2:123456789012:infrastructure-configuration/moonhub-linux-ami",
         "root_device": "/dev/sda1",
         "disk_gib": 40,
         "selector": "ubuntu-24.04",
         "base_task_image": "123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release/runner-base:ubuntu24",
         "base_task_id": "sha256:0000000000000000000000000000000000000000000000000000000000000000"
       },
       "windows": {
         "platform": "Windows",
         "base_ami": "ami-00000000000000002",
         "infrastructure": "arn:aws:imagebuilder:us-west-2:123456789012:infrastructure-configuration/moonhub-windows-ami",
         "disk_gib": 120
       }
     }
   }
   ```

   ```sh
   gh variable set AWS_RUNNER_IMAGE_ROLE_ARN --repo moonbitlang/moonhub --env production --body "$role_arn"
   gh variable set RUNNER_RELEASE_POLICY --repo moonbitlang/moonhub --env production < runner-image-policy.json
   ```

6. Create a dedicated `runner-release` team and its private
   `runner-checkout` repository for runner acceptance. Keep it separate from
   application teams. Grant this same repository to every active release
   acceptance group. Each group must contain only its intended provider. The
   existing `release-openseek` and `release-windows` groups cover the OpenSeek
   and Windows pools. Both groups must grant `runner-release/runner-checkout`.

   The release host uses an account token with `execute` permission to dispatch
   and cancel checks. Keep the token in the root-private file named by
   `token_file` with mode `0600`. The host policy pins the workflow commit.
   Keep `contents: read`, disable persisted checkout credentials, and retain
   the `checkout` and `verify-head` step IDs.

   Include one workflow job for each active provider that the release host
   manages. Use the host policy job IDs exactly. The current active pools use
   `ubuntu24` for OpenSeek and `windows` for Windows. The revoked `ubuntu24`
   and `ubuntu22` provider records remain in the host policy for AMI manifest
   and cleanup accounting. Release excludes them from canary dispatch.

   ```yaml
   name: Runner release checkout
   on: workflow_dispatch
   permissions:
     contents: read
   jobs:
     ubuntu24:
       runs-on:
         group: release-openseek
         labels: [self-hosted, linux, x64, ubuntu-24.04]
       timeout-minutes: 3
       steps:
         - id: checkout
           uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09
           with: {persist-credentials: false}
         - id: verify-head
           run: test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
     windows:
       runs-on:
         group: release-windows
         labels: [self-hosted, windows, x64, windows-2025, windows-vm]
       timeout-minutes: 3
       steps:
         - id: checkout
           uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09
           with: {persist-credentials: false}
         - id: verify-head
           shell: bash
           run: test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
   ```

   Keep the repository grants and group memberships aligned with the host
   policy below. Confirm each job dispatches and reaches its intended provider
   before enabling the production rollout.

   The host policy retains revoked provider records for AMI accounting. Canary
   jobs cover the active `openseek24` and `windows` providers.

   ```json
   {
     "bucket": "moonhub-runner-releases-242126390740-us-west-2",
     "canary": {
       "repository": "runner-release/runner-checkout",
       "branch": "main",
       "commit": "f55b06460aa9b91bf07588764867f5c0a3bf8c02",
       "workflow": ".github/workflows/checkout.yml",
       "token_file": "/etc/moonhub/runner-canary-token"
     },
     "pools": {
       "openseek24": {
         "id": "6", "name": "openseek-linux-4cpu-asg", "template": "lt-0b232dd7a69af62fd",
         "groups": ["moonhub-openseek-linux-vm-Group-kGSrDw9DGCyB"], "group": "release-openseek", "job": "ubuntu24"
       },
       "ubuntu24": {
         "id": "5", "name": "linux-vm-asg", "template": "lt-0efa78086af1b889a",
         "groups": ["moonhub-linux-vm-Group-E48CYYBEIIyT"], "group": "release-linux24", "job": "ubuntu24"
       },
       "ubuntu22": {
         "id": "7", "name": "linux-ubuntu22-vm-asg", "template": "lt-01645c6934eb19565",
         "groups": ["moonhub-ubuntu22-linux-vm-Group-0QlwSBVYgzqm"], "group": "release-linux22", "job": "linux22"
       },
       "windows": {
         "id": "4", "name": "windows-vm-asg", "template": "lt-040b2420c68342fce",
         "groups": ["moonhub-windows-vm-Group-cODuoGrTFrUy"], "group": "release-windows", "job": "windows"
       }
     }
   }
   ```

7. Install the reviewed `deploy/github-deploy.sh` on the Web host and publish
   document version 5 as described in [GitHub CD](github-cd.md#release-configuration).
   Verify SSM Agent supports `ENV_VAR` document parameters. Application-only
   releases use the same document with an empty manifest and retain current
   runner AMIs and DinD digests. Runner source, dependencies, userspace, toolchain or image recipe
   changes automatically select the runner rollout path. Set
   `refresh_runner_images=true` when only the external runner image policy or
   base AMIs changed. The candidate summary shows the selected pools before
   approval.
   Successful selected rollouts run a commit-pinned checkout through their
   dedicated team repository before returning the SSM markers.

## Retry and recovery

The source-SHA and manifest-checksum-scoped S3 object pins the built AMIs,
bundle checksums and the names of retained pools. A retry reuses the manifest
for the same candidate, selected pools and AWS release policy. The production
journal pins which AMI each retained pool was using at deployment preparation.
Before publication,
Image Builder can resume an in-progress build for the same recipe or reuse its
`AVAILABLE` AMI. If the AWS
build failed, inspect its image-build ARN in the Actions log and rerun the
failed publish job after resolving the underlying error.

The Web receipt and runner receipt are separate. An already verified Web
revision is reused while a failed runner rollout retries. The root-private
`MOONHUB_RUNNER_RELEASE_STATE` directory holds the runner journal and verified
receipts. The journal records the old and new configuration revisions, template
versions, AMIs and canary runs. A changed AMI manifest requires a fresh
verification. A failed checkout rollout cancels outstanding canaries, pauses
the affected ASGs, drains attempts and reapplies their previous bindings. A
failed Web health check after handoff also restores the ASG bindings
and claim state. DinD retains its independently verified deployment. A recovery conflict
leaves the journal for inspection and blocks the next production checkout.
If Web has already changed across an incompatible protocol boundary, restore the
matching Web/controller deployment from the production backup before resuming
old runners. Use the original approved release run to resume interrupted work.

The controller owns live ASG bindings. CloudFormation continues to own pool
infrastructure. After the production health check passes, Release removes runner
AMIs and Image Builder build records older than 90 days while retaining the two
newest AMIs per pool, the just-deployed manifest AMIs, active/default/latest
launch template references, and AMIs used by live or warm-pool instances. ASG,
EC2 Fleet, Spot Fleet and Launch Configuration references are considered. It removes only
MoonHub-created launch template versions after their AMIs become eligible for
retention cleanup. It also removes expired snapshots after checking AMI and
ASG-instance references. Runner release objects expire after 90 days once no retained
AMI refers to their source revision. Failed or interrupted releases skip cleanup.
The cleanup uses the runner image role. Its step reports failures to the job
summary and runner releases retry cleanup, while preserving a healthy deployment.
Add the permissions described above to `AWS_RUNNER_IMAGE_ROLE_ARN` for cleanup.

Treat a pool base AMI change as an operator provisioning change. Keep the
runner acceptance repository and its group grants under the dedicated
`runner-release` team.

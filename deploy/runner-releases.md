# Production runner releases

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

The release job validates AMI provenance, stages numeric launch template
versions for every selected pool, then sets each template's default version.
That AWS publication completes independently of Web, PostgreSQL and SSM.
Existing ASG instances continue using their recorded numeric version. When
capacity demand exceeds current instances, the controller reads the published
default once for that demand increase, pins the ASG to that numeric version and
launches new instances from it. The controller drains obsolete instances only
after their active jobs finish. When application code changes in the same
candidate, its normal deployment proceeds separately.

The candidate job selects pools by platform based on tracked build inputs.
Changes to the runner binary, shared dependencies, protocol, or shared
toolchain select both platforms. Ubuntu image and Linux AMI inputs select
Linux, and Windows bundle and install inputs select Windows. Application and
cleanup-only changes keep existing runner AMIs. DinD images are updated through
the standalone host procedure. If only the external `RUNNER_RELEASE_POLICY` or
its base AMIs changed, dispatch Release with `refresh_runner_images=true` to
rebuild all pools.

## One-time setup

1. Inventory the production Linux and Windows disposable pools, including each
   ASG and its independently prepared base AMI. A Spot pool can use separate
   On-Demand and Spot ASGs with the same launch template. Standalone providers,
   DinD and macOS use their own lifecycle. Add every managed Linux and Windows
   pool to the release policy.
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
   require `Resource: "*"`. Scope `CreateLaunchTemplateVersion` and
   `ModifyLaunchTemplate` to the runner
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
   markers can be removed. `DeleteLaunchTemplateVersions` is optional cleanup
   access and can be granted after AMI publication is enabled.
   Grant `GetInfrastructureConfiguration` only on the infrastructure ARNs
   in the release policy. Provision the Image Builder service-linked role
   separately. Add `ec2:DescribeLaunchTemplates` with `Resource: "*"` to the
   Linux and Windows ASG controller role. Retain their existing update and
   launch permissions. Ensure their `ec2:RunInstances` AMI grants use
   `arn:aws:ec2:REGION::image/ami-*`
   with `ec2:Owner` set to the release account, `ec2:Public` set to `false`,
   and `ec2:ResourceTag/MoonHubRunnerPool` set to the allowed pool. EC2
   evaluates AMI resource ARNs with an empty account segment when Auto
   Scaling validates a launch template update. Keep the existing scoped
   subnet, instance, volume and PassRole conditions. The
   GitHub deployment role continues to invoke only the existing MoonHub SSM
   document on the Web instance.
5. In GitHub `production`, set `AWS_RUNNER_IMAGE_ROLE_ARN` and
   `RUNNER_RELEASE_POLICY`. Use the same pool keys as the host settings below.
   Give every pool entry its own launch template. A pool's On-Demand and Spot
   ASGs share that pool's template ID. The policy has this shape, with example
   values replaced by live IDs.

   ```json
   {
     "bucket": "moonhub-runner-release-example",
     "pools": {
       "ubuntu24": {
         "platform": "Linux",
         "template": "lt-00000000000000001",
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
         "template": "lt-00000000000000002",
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

6. Runner AMI publication uses GitHub OIDC and the runner image role. It reads
   only the S3 release manifest and AWS image/launch-template resources. It does
   not require a provider ID, provider token, database update, Web request or
   SSM command. Runner-only releases skip application image publication and
   deployment. When application code also changes, the application follows its
   regular deployment path and AMI publication remains a separate AWS step.
   Set `refresh_runner_images=true` when only the external runner image policy
   or base AMIs changed. The candidate summary shows the selected pools before
   approval. After approval, check the published numeric launch-template
   defaults in the workflow summary.

## Retry and recovery

The source-SHA and manifest-checksum-scoped S3 object pins the built AMIs,
bundle checksums and the names of retained pools. A retry reuses the manifest
for the same candidate, selected pools and AWS release policy. Image Builder can
resume an in-progress build for the same recipe or reuse its `AVAILABLE` AMI.
The publish step stages or reuses the matching numeric Launch Template version
and completes setting the default if an earlier attempt stopped after staging.

The controller owns live ASG bindings. CloudFormation continues to own pool
infrastructure. After AMI publication, Release removes runner
AMIs and Image Builder build records older than 90 days while retaining the two
newest AMIs per pool, the just-deployed manifest AMIs, active/default/latest
launch template references, and AMIs used by live or warm-pool instances. ASG,
EC2 Fleet, Spot Fleet and Launch Configuration references are considered. It removes only
MoonHub-created launch template versions after their AMIs become eligible for
retention cleanup. It also removes expired snapshots after checking AMI and
ASG-instance references. Runner release objects expire after 90 days once no retained
AMI refers to their source revision. Failed or interrupted releases skip cleanup.
The cleanup uses the runner image role. Its step reports failures to the job
summary. Add the permissions described above to `AWS_RUNNER_IMAGE_ROLE_ARN`
for cleanup.

Treat a pool base AMI change as an operator provisioning change.

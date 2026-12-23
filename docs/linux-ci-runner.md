# Single-use Linux VM runner

The Linux ASG profile consumes at most one job per EC2 instance. On a Linux VM
AMI, MoonHub starts the Runner directly in the Ubuntu guest as `moonhub-job`, a
non-root account with passwordless sudo. The Runner uses the VM's local Docker
Engine for job containers, services, and Docker actions. Its workspace paths
resolve identically for shell steps and Docker bind mounts. Shell steps, Docker
containers and image builds share a systemd slice with the provider's CPU and
memory limits and a 512-task cap. The outside ASG controller retires the
instance after the job.

The job account can administer the guest, so the EC2 instance and its externally
enforced IAM and VPC policies are the isolation boundary. The profile requires a
dedicated instance, AMI, role, ASG, launch template and bootstrap prefix. Scope
provider grants to the intended repositories. Enroll as `--mode asg --linux-ci`
and advertise the selectors that match the guest OS.

## Images and enrollment

Prepare a never-enrolled Ubuntu 22.04 or 24.04 AMD64 base with systemd, a running
local Docker Engine using the systemd cgroup driver with cgroup v2, a Unix socket
owned by the `docker` group, AWS CLI, SSM Agent, sudo, Git and the job tools
your workflows use. Include any compiler, browser libraries and MoonBit
toolchain needed by existing workloads. The native release bundle supplies the Runner, step launcher, Node 20/24, npm, `xxd` and
the Actions runtime. It installs the bootstrap entrypoint and job account.

For managed pools, set `execution` to `vm` in the [runner release policy](../deploy/runner-releases.md).
For separate pools, run `deploy/ubuntu/install-vm-runtime.sh BUNDLE SELECTOR` as
root on the clean base, using the matching verified release bundle and selector.
Build the encrypted AMI from that base. Provision the pool with
`deploy/asg-vm-pool.yml`, `GuestPlatform=linux`, IMDSv2 with hop limit 1, no
inbound management ports, and encrypted DeleteOnTermination disks.

Existing Linux CI AMIs continue using their baked task image during the transition.
Record the previous numeric launch-template default before switching a pool. Verify
the native AMI on a staging pool that accepts only its canary workflows, then promote
the verified AMI through the release path. To roll back, restore the previous
launch-template default. The controller reads it the next time the pool needs
more capacity. Drain idle workers on the newer AMI if the rollback needs to take
effect before demand increases. Let active jobs finish before their workers retire.

## Bootstrap and credentials

1. The outside controller registers a new worker identity and creates a
   SecureString parameter tagged with `MoonHubInstanceArn` for that exact EC2.
2. SSM downloads that parameter to `/run/moonhub-runner/bootstrap.json` and
   starts the installed CI host service. The service waits; it cannot claim
   work yet.
3. After confirming SSM bootstrap completion, the controller disables the EC2
   metadata endpoint and waits for `State=applied`. It detaches the bootstrap
   instance profile, removes the parameter and records the disposable EBS
   volumes before it arms the claim gate.
4. Only that live controller can arm the worker's current configuration revision
   through `POST /-/runner-api/v1/workers/:id/isolation`. Worker credentials
   cannot arm themselves. Both worker readiness and the server claim transaction
   require this acknowledgement.
5. The host stops SSM Agent, removes cached ECR login and reads/removes its tmpfs
   bootstrap file. Only the instance-scoped worker token and current attempt
   credentials remain in memory. The server permanently marks the worker draining
   in the first successful claim transaction. Claim retries are idempotent;
   another job cannot be claimed after process restart or identity reenrollment.

Disabling IMDS prevents new metadata retrieval. It does not revoke previously
issued instance-role credentials. Use a dedicated permissions boundary based on
`deploy/ubuntu/ci-worker-boundary.example.json`, substituting the actual account,
region, ECR repository and bootstrap prefix. In addition to identity policies,
that boundary must limit parameter reads to a resource whose
`aws:ResourceTag/MoonHubInstanceArn` equals `${ec2:SourceInstanceARN}`. The role
must have no GetParameters/ByPath/History bypass, parameter writes/tagging,
EC2 metadata modification, role assumption, production storage or controller
permissions. Use the default SSM key unless a narrowly scoped KMS permission is
explicitly required. Validate own-instance reads and denied other-instance reads
with the real policy before enabling a provider. The example boundary does not
grant permissions by itself.

The controller additionally needs scoped `ssm:AddTagsToResource`,
`ssm:GetCommandInvocation`, `ec2:DescribeInstances`,
`ec2:DescribeLaunchTemplates`,
`ec2:ModifyInstanceMetadataOptions`, `ec2:DescribeIamInstanceProfileAssociations`,
`ec2:DisassociateIamInstanceProfile`, `ec2:DescribeVolumes` and
`ssm:DescribeParameters`. A local retirement journal survives controller
interruption and verifies parameter and storage cleanup after EC2 termination.
The journal is created before publishing bootstrap credentials, so unexpected
Spot interruption or ASG health replacement also triggers cleanup.

## Network and retirement

Configure a dedicated subnet/security group and externally enforced ACL,
firewall or egress gateway before enrollment. Deny access to production private
networks, management endpoints and other workers, including public addresses
where relevant. Permit only the required MoonHub HTTPS endpoint, package/image
registries and dependencies. No inbound access or host-management socket is
needed. Do not rely on iptables inside a root-controlled EC2. Security groups and
NACLs do not filter IMDS; the external metadata-disable gate handles it separately.

The coordinator records single-use consumption atomically when a job is leased,
before any untrusted step runs. The outside controller waits until the attempt
has completed or its fixed lease/deadline expires, then terminates the instance
even if a compromised guest refuses cleanup acknowledgement. It deletes the
bootstrap parameter and its local worker credential. It never waits for the
ordinary idle timeout to reuse a consumed instance. Disk deletion must be checked
through EC2; a database state of drained alone is not cloud cleanup evidence.

An immutable local consumption marker also refuses an accidental worker-service
restart. An unarmed/failed bootstrap remains unable to claim and is retired after
the bounded startup lease. Configuration revisions invalidate prior arming.

Jobs can change guest kernel settings through commands such as `sudo sysctl`.
Retiring the EC2 discards those changes.
Success reports do not independently establish that arbitrary job code was honest.

## Validation and rollout

Use the matching coordinator, controller and AMI runtime when validating a rollout.

```sh
moon -C moonhub_server test --strip database pipeline
moon -C moonhub_runner_runtime test --strip runner
moon -C moonhub_runner test --strip provider
moon -C moonhub_runner build --strip cmd/moonhub-runner
node scripts/linux-ci-lifecycle.cjs
# On a fresh Ubuntu 24.04 AMD64 VM with a local Docker Engine
bash scripts/managed-images-ci.sh
bash scripts/linux-vm-ci.sh
```

The lifecycle fixture runs the real controller with strict AWS/HTTP adapters and
checks bootstrap ordering, external metadata disable before arming, saved image
selection, terminal guest behavior and outside termination. The service tests
exercise authorization, revision changes, idempotent claims and refusal of a
second job. The VM smoke checks native execution, sudo, Docker build/run,
workspace bind mounts, host networking, job and service containers, Docker
actions, and cancellation. The smoke changes the guest and requires a disposable Ubuntu VM.

Before production acceptance, verify the dedicated IAM boundary/network policy,
cold AMI bootstrap, fixed job deadline, success/failure/cancellation and EC2/root
volume/parameter removal. Then execute pinned application workflows without
editing their YAML. Local smoke success alone does not claim production rollout
or complete openseek workflow acceptance.

# Runner provider migration inventory

This inventory tracks the repository-side migration work for issue #400. It is
based on a read-only scan of GitHub's `moonbitlang` organization on 2026-12-24.
The scan covered all 147 repositories returned by the organization API, including
53 private repositories and 131 unarchived repositories. It inspected 271 YAML
workflow files on each repository's default branch for `runs-on` entries using
self-hosted runners or the VM execution labels.

The scan found four workflow files in three unarchived repositories with
self-hosted selectors, plus three archived Gitea workflows using a Docker-named
namespace profile. The `llvm-project` self-hosted label is scoped to the LLVM
organization's own workflow and is not included as a MoonHub provider migration.

## Active repository workflows

| Repository | Workflow | Current runner selector | Workload notes | VM target | Provider, grants and owner |
| --- | --- | --- | --- | --- | --- |
| `openseek-api` | `.github/workflows/deploy.yml` | `seekmoon-production`, `seekmoon-production-cn` | Production and China deployment jobs run on separate labelled Linux hosts. The workflow checks workspace separation from deployment directories and app mounts. | Linux VM ASG providers. Preserve the region-specific labels and deployment isolation checks. | Production provider IDs, mode, grants, ASG/template, operator and active attempts are not verified. |
| `cloud-agents` | `.github/workflows/ci.yml` | `cloud-agents-ci-04` | Source checks, packaged image tests and validation use service containers, Docker builds and `docker run` on the labelled runner. | Linux VM ASG provider with guest Docker Engine. Preserve the label and exercise the complete image workflow on the VM guest. | Production provider ID, mode, grants, ASG/template, operator and active attempts are not verified. |
| `cloud-agents` | `.github/workflows/deploy.yml` | `cloud-agents-ci-04`, `seekmoon-production`, `seekmoon-production-cn` | Image resolution uses the CI label. Regional deployment jobs use the two production labels and execute Docker Compose deployment commands. | Linux VM ASG providers for CI and both regional deployment labels. | Production provider IDs, grants, ASGs/templates, operators and active attempts are not verified. |

The separate jobs in a workflow are listed together by selector. Confirm the
actual provider assignment for each label before changing grants or labels.

## Historical and externally owned labels

| Repository | Workflow | Selector | Disposition |
| --- | --- | --- | --- |
| `gitea` (archived) | Three release workflows | `namespace-profile-gitea-release-docker` | Archived repository. Confirm that its workflow and namespace profile are inactive before considering removal. |
| `llvm-project` | `.github/workflows/libcxx-build-and-test.yaml` | `libcxx-self-hosted-linux` | LLVM-owned infrastructure label under the fork's upstream workflow. No MoonHub provider migration is inferred from the selector alone. |

## Live production inventory

Read-only inventory was collected on 2026-12-24 from the production MoonHub
database through SSM and from AWS in `us-west-2`. Provider tokens and database
configuration values were not read. All providers use `repository_scope=all`
and have no individual repository bindings. Runner-group grants are listed
where present.

| Provider ID | Name and mode | Revoked / paused | Labels or runner groups | Worker and attempt state | AWS mapping and disposition |
| --- | --- | --- | --- | --- | --- |
| 1 | `dind`, Docker | Yes / yes | `release-dind`; group had no repository grants or jobs | 150 historical workers, all failed/drained; 547 attempts, all completed | The production `moonhub-dind.service` is inactive and masked. The provider is paused and revoked. The provider row, worker history and attempt history remain for auditability. No live DinD claims remain. |
| 2 | `asg`, legacy Linux ASG | Yes / yes | `self-hosted, linux, x64, ubuntu-24.04, ubuntu-latest, moonhub-build` | 47 historical workers, all failed/drained; 25 attempts, all completed | `moonhub-runner-on-demand` and `moonhub-runner-spot`, launch template `lt-0299386785a8bfe70`. Both ASGs had zero capacity, no instances, scaling policies or lifecycle hooks. Deleted both ASGs, disabled controller unit and private controller token/state. Retained launch template and DB history. |
| 3 | `windows-asg`, legacy Windows ASG | Yes / yes | `self-hosted, windows, x64, windows-2025, windows-asg` | 25 historical workers, all failed/drained; 12 attempts, all completed | `moonhub-runner-windows-on-demand`, launch template `lt-0df480b3c17c79253`. ASG had zero capacity, no instances, scaling policies or lifecycle hooks. Deleted the ASG, disabled controller unit and private controller/worker tokens/state. Retained launch template and DB history. |
| 4 | `windows-vm-asg`, Windows VM ASG | No / no | `windows-vm`; runner group `release-windows` grants `runner-release/runner-checkout` | Final check: 1 busy worker, 104 drained and 16 failed; 1 active attempt | Active VM pool. ASG `moonhub-windows-vm-Group-cODuoGrTFrUy`, launch template `lt-040b2420c68342fce` numeric version 16. ASG had one running instance in the final cloud check. Kept. |
| 5 | `linux-vm-asg`, Linux VM ASG | Yes / no | `linux-vm`, `ubuntu-24.04`, `ubuntu-latest` | 334 historical workers, 46 failed and 288 drained; 260 attempts, all completed | Shares `moonhub-linux-vm-Group-E48CYYBEIIyT` and launch template `lt-0efa78086af1b889a` with active provider 8. Six stale worker keys mapped to absent EC2 instances, no bootstrap parameters or attached volumes, and zero attempts. Marked them drained in a guarded transaction. Removed the disabled legacy controller unit and its state files while preserving release manifests. Kept the shared ASG and DB history. |
| 6 | `openseek-linux-4cpu-asg`, legacy/replay Linux VM ASG | Yes / yes | Includes `openseek-replay-20261202` | 590 historical workers, all failed/drained; 343 attempts, all completed | No separate live ASG mapping in the provider config or current ASG inventory. Kept provider and worker history pending workflow-owner confirmation. |
| 7 | `linux-ubuntu22-vm-asg`, legacy Linux VM ASG | Yes / yes | `self-hosted, linux, x64, ubuntu-22.04` | 11 drained workers; one completed attempt | No separate live ASG mapping in provider config or current ASG inventory. Kept provider and worker history pending workflow-owner confirmation. |
| 8 | `linux-vm-asg`, active Linux VM ASG | No / no | Runner groups `openseek-linux-ci` grants `compiler/openseek`; `release-openseek` grants `runner-release/runner-checkout`; `release-linux24` has no repository grant | Final check: 1 busy, 2 ready, 1 starting, 6 drained and 21 failed; 1 active attempt | Shared ASG `moonhub-linux-vm-Group-E48CYYBEIIyT`, launch template `lt-0efa78086af1b889a` version 18. ASG had 9 running instances in the final cloud check. Kept active. |

The GitHub production `RUNNER_RELEASE_POLICY` currently references only
`lt-0efa78086af1b889a` for Ubuntu 24.04 and
`lt-040b2420c68342fce` for Windows. The Linux on-demand/spot and legacy Windows
launch templates are not in that policy. No GitHub organization runner-group
API data was available because the current GitHub token lacks `admin:org`.

The three empty legacy ASGs for provider IDs 2 and 3 and the stale retired-provider
group memberships were cleaned up after confirming no instances,
active attempts, repository grants, scaling policies, lifecycle hooks or group
jobs. Six stale worker rows for revoked provider 5 were marked drained after
confirming their EC2 instances, SSM parameters and attached volumes were absent.
Four disabled revoked-provider controller units and 31 cloud-verified worker
token/state files were removed. The old Windows provider registration state and
credential were removed. Current Linux registration material, release image
manifests and Windows operation backups were preserved. No provider row, worker
history or attempt history was deleted. Final live checks showed the shared
Linux VM pool at desired capacity 9 and the Windows VM pool at desired capacity
1. Their active providers and jobs were left running. The production Web/controller Docker deployment remains installed for application hosting.

## External repository verification

On 2026-12-25, a repeatable read-only query against production schema 86 found no
MoonHub repository rows for `moonbitlang/cloud-agents` or
`moonbitlang/openseek-api`. The only repository row whose name is
`cloud-agents` is `leizhengyu/cloud-agents`, and it has no runner-group grant.
The active MoonHub Linux provider instead has the `openseek-linux-ci` grant for
`compiler/openseek` and the `release-openseek` grant for
`runner-release/runner-checkout`. The active Windows provider has the
`release-windows` grant for `runner-release/runner-checkout`.

The GitHub runner API still reports `cloud-agents-ci-04`,
`seekmoon-production`, and `seekmoon-production-cn` runners for the two
`moonbitlang` repositories. Since those repositories are absent from the
MoonHub repository and runner-group tables, these labels are externally owned
GitHub runner configuration and are outside this provider migration. The
organization runner-group API remains unavailable to the current token because
it lacks `admin:org` permission.

The remaining retired provider IDs 1, 5, 6 and 7 still need owner and workflow
confirmation before any further release, controller, IAM, AMI, EBS, or provider
history cleanup. Provider 1 is revoked and retains only historical records. Provider 5 shares its cloud ASG
with active provider 8.

## Scan method and limitations

- The scan used the repository default branch only. It did not enumerate
  workflow files on non-default branches. Live runner-group memberships and
  repository grants were read from the MoonHub database. GitHub organization
  runner-group visibility remains unavailable without `admin:org`.
- `runs-on` values were collected from YAML workflow source. Reusable workflows,
  dynamically generated labels and organization runner-group configuration may
  add further dependencies.
- A Docker command in a workflow is recorded as workload behavior. It does not
  by itself prove that the current runner is a Docker-backed MoonHub provider.
- This inventory is a migration planning aid. The live provider table must be
  completed before changing production provider grants or retiring a pool.

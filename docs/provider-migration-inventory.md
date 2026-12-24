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

## Required live inventory

The workflow scan cannot identify provider IDs, repository grants, provider
mode, active jobs, worker state, ASG names, launch-template versions, regions,
or rollback AMIs. Add one row per configured production provider after reading
the live MoonHub provider list and AWS inventory.

| Provider ID and name | Current mode | Repository grants | Matching workflows and labels | Active attempts/workers | ASG, region and launch-template version | Target VM provider | Owner and cutover status |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Pending live provider and AWS inventory | Unknown | Unknown | `cloud-agents-ci-04`, `seekmoon-production`, `seekmoon-production-cn` | Unknown | Unknown | Linux VM ASG | Unknown |

Production provider retirement, grant movement, release-policy changes and
DinD removal remain blocked on confirming this table against live control-plane
and AWS state. The local AWS CLI session was expired during this inventory pass.

## Scan method and limitations

- The scan used the repository default branch only. It did not enumerate
  workflow files on non-default branches or inspect GitHub runner-group grants.
- `runs-on` values were collected from YAML workflow source. Reusable workflows,
  dynamically generated labels and organization runner-group configuration may
  add further dependencies.
- A Docker command in a workflow is recorded as workload behavior. It does not
  by itself prove that the current runner is a Docker-backed MoonHub provider.
- This inventory is a migration planning aid. The live provider table must be
  completed before changing production provider grants or retiring a pool.

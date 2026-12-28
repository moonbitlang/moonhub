# Alibaba Cloud application deployment

The Alibaba Cloud target serves `https://moonhub-dev.moonbit365.cn` on a single Linux AMD64 ECS instance. Web and Git SSH use the tested CI image through Docker Compose. PostgreSQL runs on the same host, with its own database, credentials and storage. Start with an empty database and test repositories.

## Prepare the host

1. Install Docker Engine and Compose, Git, Bash, flock, jq, Python 3, the Alibaba Cloud CLI, PostgreSQL 16 or later with ICU, and the PostgreSQL client tools for the server's major version. Enable Cloud Assistant on the ECS instance. Configure a dedicated MoonHub PostgreSQL database owned by its application role. For host PostgreSQL, listen on loopback and the ECS private address, restrict PostgreSQL access to the host and Compose subnet, and keep port 5432 out of public security groups. Verify connectivity from both the host and Docker. Use the verified TLS hostname and put the CA in `root.crt` alongside `postgres.json`. See the [database configuration](../db/postgres/README.md).
2. Reserve public port 22 for MoonHub Git SSH and use Cloud Assistant or a separate management listener for ECS administration. Point the new DNS record at the ECS endpoint. Configure a TLS reverse proxy for the hostname on public port 443 and forward to `127.0.0.1:18080`. Preserve the original host, HTTPS scheme and authorization headers. Use the streaming and upload settings in [Git over HTTPS](README.md#git-over-https).
3. Clone the GitHub `development` branch to `/srv/moonhub/source` as root after this setup lands. Use the GitHub HTTPS origin or the SSH origin with a read-only deploy key and verified GitHub host key. Install [aliyun-deploy.sh](aliyun-deploy.sh) as `/usr/local/sbin/moonhub-aliyun-deploy`, owned by root with mode `0755`. Copy [aliyun.env.example](aliyun.env.example) to `/etc/moonhub/aliyun.env` with mode `0600`, fill in the actual values, create the root password file and SSH import directory, and keep the checkout and settings writable only by the operator. Reinstall the reviewed wrapper when it changes.
4. Create a private ACR Enterprise repository with immutable tags. Enable a public registry endpoint reachable by GitHub-hosted runners and a VPC endpoint for ECS. Use the same ACR instance and repository path at both endpoints. Give the ECS instance a pull-only RAM role and configure the host's `moonhub-pull` CLI profile using ECS RAM-role authentication. The host obtains a temporary ACR login when it needs to pull an image.
5. Create a Cloud Assistant command from [aliyun-deploy-command.sh](aliyun-deploy-command.sh) using `RunShellScript`, custom parameters and a timeout of 1800 seconds. The GitHub job invokes it once with `Revision` and `Digest` and requests process-tree termination. The saved command invokes the installed wrapper as root. Confirm the command can run on the target Linux instance.

## Configure GitHub

Create the `aliyun` environment in `moonbitlang/moonhub`. Allow deployments from `development` and configure the rollout reviewers. Create a RAM OIDC provider for `https://token.actions.githubusercontent.com` with audience `sts.aliyuncs.com`. Restrict role trust to that audience and subject `repo:moonbitlang/moonhub:environment:aliyun`. Limit the deploy role to ACR authorization and pushing to the single Web/SSH repository, invoking the saved Cloud Assistant command against the one ECS instance, and reading its invocation results. The job uses temporary credentials through the [Alibaba Cloud credentials action](https://github.com/aliyun/configure-aliyun-credentials-action).

Set these environment variables in GitHub's `aliyun` environment.

| Variable | Value |
| --- | --- |
| `ALIYUN_REGION` | Region shared by ACR and ECS |
| `ALIYUN_ACR_INSTANCE_ID` | ACR Enterprise instance ID |
| `ALIYUN_ACR_REPOSITORY` | Public registry hostname plus `namespace/repository` |
| `ALIYUN_ECS_INSTANCE_ID` | Target ECS instance ID |
| `ALIYUN_COMMAND_ID` | Saved Cloud Assistant command ID |
| `ALIYUN_OIDC_PROVIDER_ARN` | GitHub OIDC provider ARN |
| `ALIYUN_DEPLOY_ROLE_ARN` | GitHub deployment RAM role ARN |

## Release and verify

Dispatch `Release` on `development`. The default target is `aws`. Use `deployment_target=aliyun` for the first rollout or `deployment_target=both` to deploy an application release to both sites. With `both`, each cloud uses the same CI-tested archive and has its own job result. AWS runner-only releases still run only on AWS. GitHub Releases and Mooncakes publication are owned by the AWS release job.

Inspect the Alibaba Cloud job for the exact commit, ACR digest and Cloud Assistant invocation ID. The workflow checks that Web and SSH use the expected image, public login returns HTTP 200 and the public Git SSH key matches the container. Then create a disposable repository, push over SSH, clone it, and publish a subsequent SHA from `development`. Verify the same refs and SSH fingerprint after the upgrade. Rerun a failed Alibaba Cloud job while the tested CI artifact is retained. If the same image is already healthy, the host verifies it in place. If a later commit has already reached the host checkout, dispatch a forward release.

Before each upgrade of an existing site, the wrapper stops Web and Git SSH and writes `postgres.dump` into the checksummed recovery bundle alongside the data and SSH volumes. Copy the bundle to restricted off-host storage. For rollback, restore the matching dump into a dedicated database, then restore the same bundle with [the standard restore procedure](README.md#network-and-operations). Use the recovered PostgreSQL directory, data-volume name, SSH keys volume and restored bindings from `upgrade.env` when updating `aliyun.env`. Resume publication with a verified forward release. Keep the original recovery bundle if a failed switch needs intervention.

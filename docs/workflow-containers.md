# Workflow containers

Job `container`, `services` and `docker://` steps require an administrator-configured Linux VM provider. The Linux guest runs the MoonHub Runner directly and uses its local Docker Engine for workflow containers, services and Docker actions. Windows and macOS VM providers cannot claim these jobs.

```yaml
on: workflow_dispatch
jobs:
  database:
    runs-on: [self-hosted, linux, linux-vm]
    container: postgres:16-bookworm
    services:
      postgres:
        image: postgres:16-bookworm
        env: {POSTGRES_PASSWORD: fixture-password}
        options: --health-cmd "pg_isready -U postgres" --health-interval 5s --health-retries 10
    steps:
      - run: PGPASSWORD=fixture-password psql -h postgres -U postgres -c 'SELECT 1'
      - uses: docker://busybox:1.37
        with:
          entrypoint: sh
          args: -ec 'echo done >> "$GITHUB_STEP_SUMMARY"'
```

Container mappings support `image`, public `env`, `ports` and bounded `options`. Every created container, network and built action image carries the execution identity. Cleanup runs outside the cancelled step group before completion, including success, failure, cancellation, timeout and failed startup. The Linux VM is disposable for ASG jobs, which removes any guest state after the attempt.

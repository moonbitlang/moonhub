# Linux VM environments

Choose a pool for each supported guest distribution and architecture. Register
its providers with labels that describe the guest, such as `self-hosted`,
`linux`, `x64` and `ubuntu-24.04`. The runner checks the guest distribution and
architecture before executing a job. Saved environment definitions remain in
historical runs and attempts.

The `-slim` selectors are retired. Use the matching regular VM label. New
workflows requesting a retired selector receive a migration error.

```yaml
jobs:
  build:
    runs-on: ubuntu-24.04
    steps:
      - run: cat /etc/os-release
```

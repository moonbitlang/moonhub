# Windows VM runner

Windows jobs run on disposable Windows VM providers. The guest executes the native Runner directly with the prepared Windows job account. The worker does not use a Docker-backed provider or task container.

## Guest bundle

Build the native bundle on Windows x64 with Visual Studio C++ Build Tools and the production MoonBit pin.

```powershell
moon update
node scripts/resolve-dependencies.cjs
./scripts/build-windows-runner.ps1
```

The bundle contains the Runner, step launcher, Node 20/24 runtimes, Actions runtime, Git, PowerShell and the Windows VM host scripts. The Image Builder installer verifies checksums and installs the bundle on a clean Server 2025 x64 AMI. The VM provider uses labels `self-hosted,windows,x64,windows-2025` and the repository grants configured by the administrator.

## VM lifecycle

The ASG controller enrolls one worker per EC2 instance and consumes one assignment. The worker reports ready only after the host bundle and job account pass their probes. After completion, cancellation or lease expiry, the controller drains and terminates the instance. Rollouts update the launch-template default after a checkout canary succeeds. Restore the previous numeric version to roll back.

Windows VM jobs run directly on the guest. Job tools and Actions runtimes come from the bundle or workflow setup steps. Keep credentials in the external bootstrap path and never put them in workflow configuration or bundle arguments.

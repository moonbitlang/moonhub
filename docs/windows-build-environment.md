# Windows VM build environment

Windows VM runner bundles are built on Windows x64 with Visual Studio C++ Build Tools and the production MoonBit pin. The native bundle contains the Runner, step launcher, Node 20/24 runtimes, Git, PowerShell and Actions runtime.

```powershell
moon update
node scripts/resolve-dependencies.cjs
./scripts/build-windows-runner.ps1
```

The Windows Server 2025 AMI installer verifies the bundle checksum, installs the job account and validates the guest probe. Image Builder cold-boot checks verify the required Runner capabilities, Actions runtime and job tools. Workflows select the resulting VM with `self-hosted,windows,x64,windows-2025`.

The VM worker executes jobs directly and retires the disposable guest after one assignment. A persistent Docker-backed provider is not part of the supported Windows path.

# Shared by development and release CI. Leave the pinned compiler available
# to later steps in the Windows runner job.
$ErrorActionPreference = 'Stop'
$pin = [regex]::Match((Get-Content deploy/base.Dockerfile -Raw), '(?m)^ARG MOONBIT_VERSION=(\S+)\r?$').Groups[1].Value
if (-not $pin) { throw 'Missing production MoonBit pin' }
$env:MOONBIT_INSTALL_VERSION = $pin
Invoke-WebRequest https://cli.moonbitlang.com/install/powershell.ps1 -OutFile "$env:RUNNER_TEMP/install-moonbit.ps1"
& "$env:RUNNER_TEMP/install-moonbit.ps1"
if (-not $?) { throw 'MoonBit installation failed' }
"$env:USERPROFILE/.moon/bin" >> $env:GITHUB_PATH
$env:PATH = "$env:USERPROFILE\.moon\bin;$env:PATH"
$actual = & moonc -v
if ($LASTEXITCODE -ne 0 -or ($actual -split '\s+')[0] -ne "v$pin") { throw "Expected MoonBit $pin, got $actual" }

moon update
if ($LASTEXITCODE -ne 0) { throw 'Mooncakes index failed' }
node scripts/resolve-dependencies.cjs
if ($LASTEXITCODE -ne 0) { throw 'Dependency resolution failed' }

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'Visual Studio C++ Build Tools are required' }
Import-Module "$vs\Common7\Tools\Microsoft.VisualStudio.DevShell.dll"
Enter-VsDevShell -VsInstallPath $vs -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'

foreach ($target in 'native', 'wasm') {
  moon -C moonhub build --target $target --strip --deny-warn cmd/moonhub
  if ($LASTEXITCODE -ne 0) { throw "$target CLI build failed" }
  moon -C moonhub test --target $target --strip --deny-warn cli
  if ($LASTEXITCODE -ne 0) { throw "$target CLI tests failed" }
}
node scripts/cli-wasm-smoke.cjs
if ($LASTEXITCODE -ne 0) { throw 'Wasm CLI smoke failed' }
node scripts/cli-wasm-smoke.cjs --native
if ($LASTEXITCODE -ne 0) { throw 'Native CLI smoke failed' }

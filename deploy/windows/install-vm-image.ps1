# Run on a clean Windows Server 2025 x64 AMI builder with AWS CLI and SSM Agent.
[CmdletBinding()]
param(
  [string]$Bundle = $PSScriptRoot,
  [switch]$BuildToolsInstalled
)
$ErrorActionPreference = 'Stop'
$os = Get-CimInstance Win32_OperatingSystem
if ($os.BuildNumber -ne '26100' -or $os.ProductType -ne 3 -or
    $env:PROCESSOR_ARCHITECTURE -ne 'AMD64' -or
    (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name ContainerType -ErrorAction SilentlyContinue)) {
  throw 'The Windows VM image must be prepared on Server 2025 x64'
}
if ((Test-Path 'C:/moonhub') -or (Test-Path 'C:/ProgramData/MoonHub') -or
    (Get-LocalUser -Name 'MoonHubJob' -ErrorAction SilentlyContinue) -or
    (Get-ScheduledTask -TaskName 'MoonHubRunnerWorker' -ErrorAction SilentlyContinue)) {
  throw 'Start with a clean, unenrolled Windows instance'
}
Get-Command aws.exe -ErrorAction Stop | Out-Null
Get-Service AmazonSSMAgent -ErrorAction Stop | Out-Null
foreach ($file in @('bin/moonhub-runner.exe','bin/moonhub-runner-step.exe',
    'pwsh/pwsh.exe','git/cmd/git.exe','actions/runtime.mjs',
    'ci-host.ps1','install-vc-runtime.ps1','vc_redist.x64.exe')) {
  if (!(Test-Path (Join-Path $Bundle $file) -PathType Leaf)) {
    throw "Incomplete Windows bundle ($file)"
  }
}
Copy-Item $Bundle C:/moonhub -Recurse
& 'C:/moonhub/install-vc-runtime.ps1'
Remove-Item 'C:/moonhub/vc_redist.x64.exe'
Copy-Item 'C:/Windows/System32/tar.exe' 'C:/moonhub/bin/tar.exe'
$pins = Get-Content 'C:/moonhub/build-tools.json' -Raw | ConvertFrom-Json
$vswhere = "${env:ProgramFiles(x86)}/Microsoft Visual Studio/Installer/vswhere.exe"
$installed = @()
if (Test-Path $vswhere) {
  $installed = @(& $vswhere -products Microsoft.VisualStudio.Product.BuildTools -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -format json | ConvertFrom-Json)
  $vswhereExitCode = $LASTEXITCODE
} else {
  $vswhereExitCode = 1
}
$sdk = Get-ChildItem "${env:ProgramFiles(x86)}/Windows Kits/10/Lib" -Directory -ErrorAction SilentlyContinue |
  Where-Object Name -Like '10.0.26100.*'
$buildToolsReady = ($vswhereExitCode -eq 0 -and $installed.Count -eq 1 -and
  $installed[0].installationVersion -eq $pins.visual_studio_version -and
  (Test-Path 'C:/BuildTools/Common7/Tools/VsDevCmd.bat') -and $sdk)
if (!$buildToolsReady) {
  & 'C:/moonhub/install-build-tools.ps1'
}
$Probe = & 'C:/moonhub/bin/moonhub-runner.exe' execute --probe-environment | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $Probe.assignment_version -ne 20) { throw 'The staged Windows runner lacks V20 support' }
foreach ($Capability in @('scripts','actions','checkout','moonbit','oidc','api','dependencies','secrets','reports')) {
  if ($Probe.capabilities -notcontains $Capability) { throw "Missing runner capability $Capability" }
}

# Run on a clean Windows Server 2025 x64 AMI builder with AWS CLI and SSM Agent.
[CmdletBinding()]
param(
  [string]$Bundle = $PSScriptRoot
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
$runtime = Get-Content (Join-Path $Bundle 'runtime.json') -Raw | ConvertFrom-Json
$nsisPackageName = "nsis.$($runtime.nsis.version).nupkg"
$nsisInstallerPackageName = "nsis.install.$($runtime.nsis_install.version).nupkg"
foreach ($name in 'nsis', 'nsis_install') {
  $fileName = if ($name -eq 'nsis') { $nsisPackageName } else { $nsisInstallerPackageName }
  $packagePath = Join-Path $Bundle $fileName
  $metadataDirectory = Join-Path $env:TEMP ("moonhub-$name-" + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory $metadataDirectory | Out-Null
  try {
    $metadataArchive = Join-Path $metadataDirectory 'package.zip'
    Copy-Item $packagePath $metadataArchive
    Expand-Archive -LiteralPath $metadataArchive -DestinationPath (Join-Path $metadataDirectory 'contents')
    $nuspec = $name.Replace('_', '.') + '.nuspec'
    [xml]$metadata = Get-Content (Join-Path $metadataDirectory "contents/$nuspec") -Raw
    if ($metadata.package.metadata.version -ne $runtime.$name.version) {
      throw "Windows package version differs from its pin: $name"
    }
  } finally {
    Remove-Item $metadataDirectory -Recurse -Force
  }
}
foreach ($file in @('bin/moonhub-runner.exe','bin/moonhub-runner-step.exe',
    'pwsh/pwsh.exe','git/cmd/git.exe','actions/runtime.mjs',
    'ci-host.ps1','install-vc-runtime.ps1','vc_redist.x64.exe',
    'cmake/bin/cmake.exe','ninja/ninja.exe','chocolatey.nupkg',$nsisPackageName,
    $nsisInstallerPackageName)) {
  if (!(Test-Path (Join-Path $Bundle $file) -PathType Leaf)) {
    throw "Incomplete Windows bundle ($file)"
  }
}
foreach ($name in 'chocolatey','nsis','nsis_install') {
  $fileName = switch ($name) {
    chocolatey { 'chocolatey.nupkg' }
    nsis { $nsisPackageName }
    nsis_install { $nsisInstallerPackageName }
  }
  $file = Join-Path $Bundle $fileName
  if ((Get-FileHash $file -Algorithm SHA256).Hash.ToLowerInvariant() -ne $runtime.$name.sha256) {
    throw "Windows tool package checksum mismatch: $name"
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
$packageSource = 'C:/moonhub/packages'
$chocolateyPackage = 'C:/moonhub/chocolatey.nupkg'
$nsisPackages = @((Join-Path 'C:/moonhub' $nsisPackageName), (Join-Path 'C:/moonhub' $nsisInstallerPackageName))
New-Item -ItemType Directory $packageSource | Out-Null
try {
  $chocolateyRoot = Join-Path $env:ProgramData 'chocolatey'
  $env:ChocolateyInstall = $chocolateyRoot
  $choco = Join-Path $chocolateyRoot 'bin/choco.exe'
  if (!(Test-Path $choco -PathType Leaf)) {
    # The verified package contains its own installer. Use Windows PowerShell
    # for its .NET Framework modules, as Chocolatey's bootstrap script does.
    $chocoArchive = Join-Path $packageSource 'chocolatey.zip'
    New-Item -ItemType Directory $chocolateyRoot -Force | Out-Null
    Copy-Item $chocolateyPackage $chocoArchive
    Expand-Archive -LiteralPath $chocoArchive -DestinationPath $packageSource
    & "$env:SystemRoot/System32/WindowsPowerShell/v1.0/powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$packageSource/tools/chocolateyInstall.ps1"
    if ($LASTEXITCODE -ne 0) { throw 'Chocolatey installation failed' }
    Copy-Item $chocolateyPackage (Join-Path $chocolateyRoot 'lib/chocolatey/chocolatey.nupkg')
  }
  $version = (& $choco --version | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or $version -ne $runtime.chocolatey.version) {
    throw 'Chocolatey installation does not match the pinned version'
  }
  Copy-Item $nsisPackages $packageSource
  & $choco install nsis --version $runtime.nsis.version --yes --no-progress --source $packageSource
  if ($LASTEXITCODE -notin 0, 3010) { throw "NSIS installation failed: $LASTEXITCODE" }
} finally {
  Remove-Item $packageSource -Recurse -Force
  Remove-Item (@($chocolateyPackage) + $nsisPackages) -Force
}
$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
foreach ($directory in @(
    "$env:ProgramData/chocolatey/bin",
    (Split-Path 'C:/moonhub/cmake/bin/cmake.exe' -Parent),
    'C:/moonhub/ninja',
    "${env:ProgramFiles(x86)}/NSIS")) {
  $normalized = $directory.Replace('/', '\').TrimEnd('\')
  if (-not ($machinePath -split ';' | Where-Object { $_.Replace('/', '\').TrimEnd('\') -ieq $normalized })) {
    $machinePath += ";$directory"
  }
}
[Environment]::SetEnvironmentVariable('Path', $machinePath, 'Machine')
$Probe = & 'C:/moonhub/bin/moonhub-runner.exe' execute --probe-environment | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $Probe.assignment_version -ne 20) { throw 'The staged Windows runner lacks V20 support' }
foreach ($Capability in @('scripts','actions','checkout','moonbit','oidc','api','dependencies','secrets','reports')) {
  if ($Probe.capabilities -notcontains $Capability) { throw "Missing runner capability $Capability" }
}

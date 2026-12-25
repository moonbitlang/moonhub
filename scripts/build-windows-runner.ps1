# Build on Windows x64 with Visual Studio C++ Build Tools and the production
# MoonBit version on PATH. The output is used to build the runner AMI.
[CmdletBinding()]
param([string]$Output = '.tmp/windows-runner')
$ErrorActionPreference = 'Stop'
if (-not [Environment]::Is64BitProcess -or $env:OS -ne 'Windows_NT') { throw 'Build on Windows x64' }
$root = Split-Path $PSScriptRoot -Parent
Set-Location $root
$pin = [regex]::Match((Get-Content deploy/base.Dockerfile -Raw), '(?m)^ARG MOONBIT_VERSION=(\S+)\r?$').Groups[1].Value
$actual = & moonc -v
if ($LASTEXITCODE -ne 0 -or ($actual -split '\s+')[0] -ne "v$pin") { throw "Expected MoonBit $pin; got $actual" }
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'Visual Studio C++ Build Tools are required' }
Import-Module "$vs\Common7\Tools\Microsoft.VisualStudio.DevShell.dll"
Enter-VsDevShell -VsInstallPath $vs -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'
& moon -C moonhub_runner build --target native --strip --deny-warn cmd/moonhub-runner
if ($LASTEXITCODE -ne 0) { throw 'Windows runner build failed' }
$outputRoot = [IO.Path]::GetFullPath($Output, $root)
if (Test-Path $outputRoot) { throw 'Output must be a new directory' }
New-Item -ItemType Directory -Path "$outputRoot/bin", "$outputRoot/actions", "$outputRoot/licenses" | Out-Null
Copy-Item '_build/native/debug/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe' "$outputRoot/bin/"
& cl.exe /nologo /W4 /WX /O2 /MT moonhub_runner_runtime/runner/step-launcher.c "/Fe:$outputRoot/bin/moonhub-runner-step.exe" "/Fo:$outputRoot/bin/step-launcher.obj"
if ($LASTEXITCODE -ne 0) { throw 'Windows launcher build failed' }
Remove-Item "$outputRoot/bin/step-launcher.obj"
# Keep the host worker self-contained. The AMI also installs the runtime
# system-wide for downloaded tools whose setup scripts replace PATH.
$crt = Get-ChildItem "$env:VCToolsRedistDir/x64/Microsoft.VC*.CRT" -Directory | Select-Object -First 1
if (-not $crt) { throw 'MSVC x64 redistributable directory is missing' }
Copy-Item "$($crt.FullName)/*.dll" "$outputRoot/bin/"
& npm.cmd ci --prefix moonhub_runner_runtime/runner/actions --omit=dev --ignore-scripts --no-audit --no-fund
if ($LASTEXITCODE -ne 0) { throw 'Action dependencies failed' }
Copy-Item moonhub_runner_runtime/runner/actions/*.mjs "$outputRoot/actions/"
Copy-Item moonhub_runner_runtime/runner/actions/node_modules "$outputRoot/actions/" -Recurse
Copy-Item LICENSE "$outputRoot/licenses/MoonHub.txt"
Copy-Item deploy/windows/runtime.json "$outputRoot/runtime.json"
Copy-Item deploy/windows/install-vc-runtime.ps1 $outputRoot
Copy-Item deploy/windows/build-tools.json, deploy/windows/install-build-tools.ps1 $outputRoot
Copy-Item deploy/windows/ci-host.ps1, deploy/windows/install-vm-image.ps1 $outputRoot
$downloads = Join-Path $outputRoot '.downloads'
New-Item -ItemType Directory $downloads | Out-Null
try {
  $pins = Get-Content deploy/windows/runtime.json -Raw | ConvertFrom-Json
  foreach ($name in 'node24', 'node20', 'powershell', 'git', 'vcredist', 'cmake', 'ninja', 'chocolatey', 'nsis', 'nsis_install') {
    $dependency = $pins.$name
    $extension = if ($name -in 'git','vcredist') { 'exe' } else { 'zip' }
    $archive = Join-Path $downloads "$name.$extension"
    for ($attempt = 1; ; $attempt++) {
      try {
        Invoke-WebRequest $dependency.url -OutFile $archive -TimeoutSec 300
        break
      } catch {
        if ($attempt -ge 3) { throw }
        Write-Warning "Dependency download failed ($name), retrying attempt $($attempt + 1)/3"
        Start-Sleep -Seconds 2
      }
    }
    if ((Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $dependency.sha256) { throw "Checksum mismatch: $name" }
    if ($name -in 'nsis', 'nsis_install') {
      $manifest = Join-Path $downloads "$name-metadata"
      Expand-Archive -LiteralPath $archive -DestinationPath $manifest
      $nuspec = Join-Path $manifest ($name.Replace('_', '.') + '.nuspec')
      [xml]$metadata = Get-Content $nuspec -Raw
      if ($metadata.package.metadata.version -ne $dependency.version) { throw "Version pin mismatch: $name" }
      Remove-Item $manifest -Recurse -Force
    }
    switch ($name) {
      cmake {
        Expand-Archive $archive "$downloads/cmake"
        $cmake = Get-ChildItem "$downloads/cmake" -Directory | Select-Object -First 1
        New-Item -ItemType Directory "$outputRoot/cmake" | Out-Null
        Copy-Item "$($cmake.FullName)/*" "$outputRoot/cmake/" -Recurse
      }
      ninja { Expand-Archive $archive "$outputRoot/ninja" }
      chocolatey { Copy-Item $archive "$outputRoot/chocolatey.nupkg" }
      nsis { Copy-Item $archive "$outputRoot/nsis.$($dependency.version).nupkg" }
      nsis_install { Copy-Item $archive "$outputRoot/nsis.install.$($dependency.version).nupkg" }
      node24 {
        Expand-Archive $archive "$downloads/node24"
        $directory = Get-ChildItem "$downloads/node24" -Directory | Select-Object -First 1
        Copy-Item "$($directory.FullName)/*" "$outputRoot/bin/" -Recurse
      }
      node20 {
        Expand-Archive $archive "$downloads/node20"
        $directory = Get-ChildItem "$downloads/node20" -Directory | Select-Object -First 1
        Copy-Item "$($directory.FullName)/node.exe" "$outputRoot/bin/node20.exe"
      }
      powershell { Expand-Archive $archive "$outputRoot/pwsh" }
      vcredist { Copy-Item $archive "$outputRoot/vc_redist.x64.exe" }
      git {
        & $archive -y "-o$outputRoot/git" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Portable Git extraction failed' }
      }
    }
  }
} finally { Remove-Item $downloads -Recurse -Force }
Write-Host "Windows runner bundle: $outputRoot"

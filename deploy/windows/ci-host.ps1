[CmdletBinding(DefaultParameterSetName='Isolate')]
param(
  [Parameter(Mandatory,ParameterSetName='Bootstrap')]
  [ValidatePattern('^/moonhub-runner/[a-zA-Z0-9/_-]+/i-[0-9a-f]+$')][string]$BootstrapParameter,
  [Parameter(Mandatory,ParameterSetName='Bootstrap')]
  [ValidatePattern('^[a-z0-9-]+$')][string]$Region,
  [Parameter(Mandatory,ParameterSetName='Isolate')][switch]$Isolate,
  [Parameter(Mandatory,ParameterSetName='Prepare')][switch]$PrepareJobAccount,
  [Parameter(Mandatory,ParameterSetName='Start')]
  [ValidatePattern('^[1-9][0-9]{0,18}$')][string]$StartJob,
  [Parameter(Mandatory,ParameterSetName='Run')]
  [ValidatePattern('^[1-9][0-9]{0,18}$')][string]$RunJob,
  [Parameter(Mandatory,ParameterSetName='Probe')][switch]$ProbeJobTools
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = 'C:\ProgramData\MoonHub'
$runner = 'C:\moonhub\bin\moonhub-runner.exe'
$shell = 'C:\moonhub\pwsh\pwsh.exe'
$script = 'C:\moonhub\ci-host.ps1'
$marker = "$root\vm\isolated"
$task = 'MoonHubWindowsVmJob'
$bootstrap = "$root\private\bootstrap.json"
$jobPassword = "$root\private\job-account"

if ($PSCmdlet.ParameterSetName -in 'Run','Probe') {
  $toolPaths = @('C:\moonhub\bin', 'C:\moonhub\pwsh', 'C:\moonhub\git\cmd',
    'C:\moonhub\git\usr\bin', 'C:\moonhub\cmake\bin', 'C:\moonhub\ninja',
    "$env:ProgramData\chocolatey\bin", "${env:ProgramFiles(x86)}\NSIS")
  $env:Path = ($toolPaths -join ';') + ";$env:Path"
}
if ($ProbeJobTools) {
  $runtime = Get-Content 'C:/moonhub/runtime.json' -Raw | ConvertFrom-Json
  $chocolateyVersion = (& choco.exe --version | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or $chocolateyVersion -ne $runtime.chocolatey.version) { throw 'Chocolatey does not match the AMI pin' }
  $nsisVersion = (& makensis.exe /VERSION | Out-String).Trim() -replace '^v', ''
  $shortNsisVersion = $runtime.nsis.version -replace '\.0$', ''
  if ($LASTEXITCODE -ne 0 -or $nsisVersion -notin $runtime.nsis.version, $shortNsisVersion) { throw 'NSIS does not match the AMI pin' }
  $nsisProbe = Join-Path $env:TEMP ('moonhub-nsis-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory $nsisProbe | Out-Null
  try {
    $nsisScript = Join-Path $nsisProbe 'probe.nsi'
    $nsisOutput = Join-Path $nsisProbe 'probe.exe'
    @('OutFile "probe.exe"', 'Section', 'SectionEnd') | Set-Content $nsisScript -Encoding ascii
    Push-Location $nsisProbe
    try { & makensis.exe /V1 /NOCD $nsisScript }
    finally { Pop-Location }
    if ($LASTEXITCODE -ne 0 -or !(Test-Path $nsisOutput -PathType Leaf)) { throw 'NSIS could not compile a Windows installer' }
  } finally {
    Remove-Item $nsisProbe -Recurse -Force
  }
  $buildTools = Get-Content 'C:/moonhub/build-tools.json' -Raw | ConvertFrom-Json
  $vswhere = "${env:ProgramFiles(x86)}/Microsoft Visual Studio/Installer/vswhere.exe"
  $installed = @(& $vswhere -products Microsoft.VisualStudio.Product.BuildTools -requires $buildTools.components[0] -format json | ConvertFrom-Json)
  if ($LASTEXITCODE -ne 0 -or $installed.Count -ne 1 -or $installed[0].installationVersion -ne $buildTools.visual_studio_version) {
    throw 'Visual Studio C++ Build Tools do not match the AMI pin'
  }
  if (!(Test-Path 'C:/BuildTools/Common7/Tools/VsDevCmd.bat') -or
      !(Get-ChildItem "${env:ProgramFiles(x86)}/Windows Kits/10/Lib" -Directory | Where-Object Name -Like '10.0.26100.*')) {
    throw 'Visual Studio C++ environment or Windows SDK 26100 is missing'
  }
  $msvcProbe = Join-Path $env:TEMP ('moonhub-msvc-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory $msvcProbe | Out-Null
  try {
    $msvcSource = Join-Path $msvcProbe 'probe.c'
    $msvcOutput = Join-Path $msvcProbe 'probe.exe'
    $msvcBatch = Join-Path $msvcProbe 'probe.cmd'
    'int main(void) { return 0; }' | Set-Content $msvcSource -Encoding ascii
    @(
      '@echo off',
      'call "C:\BuildTools\Common7\Tools\VsDevCmd.bat" -arch=x64 -host_arch=x64 >nul',
      'if errorlevel 1 exit /b 1',
      "cl.exe /nologo /W4 /WX /Fe:`"$msvcOutput`" `"$msvcSource`""
    ) | Set-Content $msvcBatch -Encoding ascii
    & cmd.exe /d /c $msvcBatch
    if ($LASTEXITCODE -ne 0 -or !(Test-Path $msvcOutput -PathType Leaf)) {
      throw 'MSVC could not compile a Windows executable'
    }
  } finally {
    Remove-Item $msvcProbe -Recurse -Force
  }
  & git.exe lfs version
  if ($LASTEXITCODE -ne 0) { throw 'Cannot run Git LFS from the Windows job PATH' }
  foreach ($tool in 'git.exe', 'bash.exe', 'tar.exe', 'curl.exe', 'pwsh.exe', 'node.exe', 'node20.exe', 'npm.cmd', 'npx.cmd', 'cmake.exe', 'ninja.exe') {
    $executable = Get-Command $tool -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $expectedVersion = $null
    if ($tool -eq 'cmake.exe') {
      $expected = 'C:\moonhub\cmake\bin\cmake.exe'
      if ($executable.Source -ine $expected) { throw 'CMake is not the pinned AMI copy' }
      $expectedVersion = $runtime.cmake.version
    }
    if ($tool -eq 'ninja.exe') {
      $expected = 'C:\moonhub\ninja\ninja.exe'
      if ($executable.Source -ine $expected) { throw 'Ninja is not the pinned AMI copy' }
      $expectedVersion = $runtime.ninja.version
    }
    $toolVersion = (& $executable.Source --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw "Cannot run $tool from the Windows job PATH" }
    if ($expectedVersion -and $toolVersion -notmatch [regex]::Escape($expectedVersion)) {
      throw "$tool does not match the AMI version pin"
    }
  }
  return
}

if ($PSCmdlet.ParameterSetName -eq 'Run') {
  $job = "$root\workspace\$RunJob"
  $dispatch = Get-Content "$job\dispatch.json" -Raw | ConvertFrom-Json
  Remove-Item "$job\dispatch.json" -Force
  $start = [Diagnostics.ProcessStartInfo]::new($runner)
  $start.UseShellExecute = $false
  $start.RedirectStandardInput = $true
  $start.RedirectStandardOutput = $true
  foreach ($argument in @('execute','--windows-vm','--server',$dispatch.server,
      '--assignment',"$job\assignment.json",'--workspace',"$job\job")) {
    $start.ArgumentList.Add($argument)
  }
  if ($dispatch.allow_http) { $start.ArgumentList.Add('--allow-http') }
  $executor = [Diagnostics.Process]::Start($start)
  try {
    $executor.StandardInput.WriteLine($dispatch.token)
    $executor.StandardInput.Close()
    # Drain stdout even on overflow. Only a single bounded completion can
    # cross the scheduled task boundary. Never copy stderr to the result.
    $bytes = [byte[]]::new(65537)
    $stream = $executor.StandardOutput.BaseStream
    $count = 0
    while ($count -lt $bytes.Length) {
      $read = $stream.Read($bytes, $count, $bytes.Length - $count)
      if (!$read) { break }
      $count += $read
    }
    if ($count -gt 65536) { $stream.CopyTo([IO.Stream]::Null) }
    $executor.WaitForExit()
    $result = @{executor_code=$executor.ExitCode; error='invalid'}
    if (!$count) { $result.error = 'missing' }
    elseif ($count -le 65536) {
      try {
        $result.completion = [Text.Encoding]::UTF8.GetString($bytes, 0, $count) | ConvertFrom-Json -AsHashtable -Depth 16
        $result.Remove('error')
      } catch { $result.error = 'invalid' }
    }
    [IO.File]::WriteAllText("$job\executor.json", ($result | ConvertTo-Json -Compress -Depth 20))
    exit $executor.ExitCode
  } finally {
    $executor.Dispose()
  }
}

if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-18') {
  throw 'Windows VM bootstrap and dispatch require the guest SYSTEM service'
}

if ($PSCmdlet.ParameterSetName -eq 'Bootstrap') {
  $os = Get-CimInstance Win32_OperatingSystem
  if ($os.BuildNumber -ne '26100' -or $os.ProductType -ne 3 -or
      $env:PROCESSOR_ARCHITECTURE -ne 'AMD64' -or
      (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name ContainerType -ErrorAction SilentlyContinue)) {
    throw 'Expected a native Windows Server 2025 x64 guest'
  }
  if ((Test-Path $marker) -or (Test-Path "$root\workspace\ci-consumed")) {
    throw 'This guest has already been commissioned'
  }
  New-Item -ItemType Directory -Path "$root\private" -Force | Out-Null
  & icacls.exe "$root\private" /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'Cannot secure the guest bootstrap directory' }
  if ((Get-ScheduledTask -TaskName 'MoonHubWindowsVmWorker' -ErrorAction SilentlyContinue).State -eq 'Running') { return }
  $json = & aws.exe ssm get-parameter --region $Region --name $BootstrapParameter --with-decryption --query Parameter.Value --output text
  if ($LASTEXITCODE -ne 0) { throw 'Cannot retrieve the guest bootstrap' }
  [IO.File]::WriteAllText($bootstrap, ($json -join [Environment]::NewLine))
  $action = New-ScheduledTaskAction -Execute $runner -Argument "worker --bootstrap-file $bootstrap"
  $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
  Register-ScheduledTask -TaskName 'MoonHubWindowsVmWorker' -Action $action -User 'SYSTEM' -RunLevel Highest -Settings $settings -Force | Out-Null
  Start-ScheduledTask -TaskName 'MoonHubWindowsVmWorker'
  return
}

if ($Isolate -or $PrepareJobAccount) {
  if ($Isolate) {
    if (Test-Path $bootstrap) { throw 'The worker still has a bootstrap file' }
    $agent = Get-Service -Name AmazonSSMAgent
    Set-Service -InputObject $agent -StartupType Disabled
    if ($agent.Status -ne 'Stopped') {
      Stop-Service -InputObject $agent -Force -NoWait
      $agent.WaitForStatus([ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromMinutes(2))
    }
    foreach ($directory in @("$env:SystemRoot\System32\config\systemprofile\.aws",
        "$env:SystemRoot\System32\config\systemprofile\.docker",
        "$env:ProgramFiles\Amazon\SSM\credentials")) {
      if (Test-Path $directory) { Remove-Item $directory -Recurse -Force }
    }
  }
  $password = [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)) + 'a!A9'
  $user = New-LocalUser -Name 'MoonHubJob' -Password (ConvertTo-SecureString $password -AsPlainText -Force)
  Add-LocalGroupMember -SID 'S-1-5-32-544' -Member $user
  [IO.File]::WriteAllText($jobPassword, $password)
  if ($PrepareJobAccount) { return }
  New-Item -ItemType Directory -Path "$root\vm" -Force | Out-Null
  & icacls.exe "$root\vm" /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-11:(OI)(CI)RX' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'Cannot protect the guest isolation marker' }
  New-Item -ItemType File -Path $marker -Force | Out-Null
  return
}

if (!(Test-Path $marker -PathType Leaf) -or (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue)) {
  throw 'Expected an isolated guest which has never executed a job'
}
$job = "$root\workspace\$StartJob"
$password = [IO.File]::ReadAllText($jobPassword)
Remove-Item $jobPassword -Force
New-Item -ItemType Directory -Path "$job\job" | Out-Null
$action = New-ScheduledTaskAction -Execute $shell -Argument "-NoProfile -NonInteractive -File $script -RunJob $StartJob"
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $task -Action $action -User "$env:COMPUTERNAME\MoonHubJob" -Password $password -RunLevel Highest -Settings $settings | Out-Null
$password = $null
$initial = (Get-ScheduledTaskInfo -TaskName $task).LastRunTime
Start-ScheduledTask -TaskName $task
while ($true) {
  Start-Sleep -Milliseconds 500
  $state = (Get-ScheduledTask -TaskName $task).State
  if ($state -in 'Running','Queued') { continue }
  $info = Get-ScheduledTaskInfo -TaskName $task
  # State and last result are separate queries. Ignore the scheduler's
  # SCHED_S_TASK_RUNNING and SCHED_S_TASK_QUEUED status codes here.
  if ($info.LastRunTime -eq $initial -or $info.LastTaskResult -in 0x41301,0x41325) { continue }
  $result = @{}
  $path = "$job\executor.json"
  if ((Test-Path $path -PathType Leaf) -and (Get-Item $path).Length -le 65536) {
    try { $result = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable -Depth 20 }
    catch { $result = @{} }
  }
  # Preserve the DWORD bit pattern even when the scheduler reports a UInt32.
  $result.task_result = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$info.LastTaskResult), 0)
  $result | ConvertTo-Json -Compress -Depth 22
  return
}

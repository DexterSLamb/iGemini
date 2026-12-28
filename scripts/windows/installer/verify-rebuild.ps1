param(
  [ValidateSet('Driver','Cold','OfflineCheck','Offline')][string]$Phase = 'Driver',
  [string]$ProbeAddress,
  [string]$ExpectedSid
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1 -or
    -not [Environment]::Is64BitProcess) {
  throw 'Run with Windows PowerShell 5.1 x64'
}
if ($Phase -in 'OfflineCheck','Offline') {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = [Security.Principal.WindowsPrincipal]::new($identity)
  if ($identity.User.Value -ne $ExpectedSid -or $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Expected the isolated non-administrator account'
  }
  if (-not $env:SystemRoot -or -not $env:ProgramFiles -or -not $env:USERPROFILE -or
      $env:USERPROFILE -ne [Environment]::GetFolderPath('UserProfile') -or
      $env:GITHUB_WORKSPACE -or $env:GITHUB_SHA -or $env:RUNNER_TEMP) {
    throw 'Missing Windows profile or inherited runner environment'
  }
}
$source = (Resolve-Path "$PSScriptRoot\..\..\..").Path
$version = (Get-Content "$PSScriptRoot\VERSION" -Raw).Trim()
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid version' }
$binary = "iGemini-Setup-x64-v$version.exe"

function Test-Egress([bool]$Blocked) {
  $socket = [Net.Sockets.TcpClient]::new()
  try {
    $socket.Connect([ipaddress]::Parse($ProbeAddress), 443)
    if ($Blocked) { throw 'Offline network isolation failed' }
  } catch {
    $failure = $_.Exception.GetBaseException()
    if (-not $Blocked -or $failure -isnot [Net.Sockets.SocketException] -or
        $failure.SocketErrorCode -ne [Net.Sockets.SocketError]::AccessDenied) { throw }
    Write-Host 'Outbound network blocked by OS policy'
  } finally { $socket.Dispose() }
}

if ($Phase -in 'OfflineCheck','Offline') { Test-Egress $true }
$compiler = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Inno Setup 6\ISCC.exe'
$probeScript = @('[Setup]', 'AppName=iGemini', 'AppVersion=1', 'DefaultDirName={autopf}\iGemini')
$probeOutput = $probeScript | & $compiler '/O-' '-'
$probeExit = $LASTEXITCODE
$engine = @($probeOutput | Where-Object { $_ -match '^\s*Compiler engine version:' })
if ($probeExit -ne 0 -or $engine.Count -ne 1 -or $engine[0] -cne 'Compiler engine version: Inno Setup 6.7.1') {
  throw "Expected Inno Setup 6.7.1 (ISCC exit=$probeExit, version lines=$($engine.Count))"
}

if ($Phase -eq 'OfflineCheck') {
  [Console]::Out.WriteLine('OfflineCheck verified')
  exit 0
}

if ($Phase -ne 'Driver') {
  $work = Split-Path $source
  Set-Location $source
  $env:HOME = $env:USERPROFILE = Join-Path $work 'home'
  $env:LOCALAPPDATA = Join-Path $work 'local'
  $env:APPDATA = Join-Path $work 'roaming'
  $env:TMP = $env:TEMP = Join-Path $work 'tmp'
  $env:IGEMINI_CACHE = Join-Path $work 'inputs'
  $env:IGEMINI_OFFLINE = if ($Phase -eq 'Offline') { '1' } else { '0' }
  $env:Path = "$(Split-Path $compiler);$env:ProgramFiles\Git\cmd;$env:Path"
  $env:HTTP_PROXY = $env:HTTPS_PROXY = $env:ALL_PROXY = $null
  foreach ($folder in $env:HOME,$env:LOCALAPPDATA,$env:APPDATA,$env:TEMP) {
    New-Item -ItemType Directory -Path $folder | Out-Null
  }
  if ((Test-Path $env:IGEMINI_CACHE) -ne ($Phase -eq 'Offline')) { throw 'Incorrect initial cache state' }
  Test-Egress ($Phase -eq 'Offline')
  & "$PSScriptRoot\build-installer.ps1"
  Test-Egress ($Phase -eq 'Offline')
  foreach ($target in "$PSScriptRoot\Output\$binary","$PSScriptRoot\staging\shell\iGemini.exe") {
    $info = (Get-Item -LiteralPath $target).VersionInfo
    if ("$($info.FileMajorPart).$($info.FileMinorPart).$($info.FileBuildPart).$($info.FilePrivatePart)" -ne "$version.0") {
      throw "Wrong file version: $target"
    }
  }
  [Console]::Out.WriteLine("$Phase verified")
  exit 0
}

function Invoke-OfflinePhase([ValidateSet('OfflineCheck','Offline')][string]$Mode) {
  $start = [Diagnostics.ProcessStartInfo]::new()
  $start.FileName = $ps
  $start.Arguments = '-NoProfile -NonInteractive -File "{0}" -Phase {1} -ProbeAddress {2} -ExpectedSid {3}' -f
    "$offline\$entry", $Mode, $ProbeAddress, $sid
  $start.WorkingDirectory = $offline
  $start.UseShellExecute = $false
  $start.UserName = $account
  $start.Domain = $env:COMPUTERNAME
  $start.Password = $password
  $start.LoadUserProfile = $true
  $start.RedirectStandardInput = $true
  $start.RedirectStandardOutput = $true
  $start.RedirectStandardError = $true
  $process = [Diagnostics.Process]::Start($start)
  try {
    $process.StandardInput.Close()
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $lines = ($stdout.GetAwaiter().GetResult() -replace '\x00','') -split '\r?\n'
    $diagnostics = ($stderr.GetAwaiter().GetResult() -replace '\x00','') -split '\r?\n'
    $lines | Select-Object -Last 24
    if ($process.ExitCode -ne 0 -or $lines -cnotcontains "$Mode verified") {
      $diagnostics | Select-Object -Last 24
      throw "$Mode failed or missing verification (exit=$($process.ExitCode))"
    }
  } finally { $process.Dispose() }
}

if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:GITHUB_EVENT_NAME -ne 'workflow_dispatch' -or $env:GITHUB_WORKSPACE -ne $source) {
  throw 'The driver only runs on a disposable GitHub-hosted runner'
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or
    (Get-Service MpsSvc).Status -ne 'Running') { throw 'Offline isolation unavailable' }
Get-Command New-LocalUser,New-NetFirewallRule,Remove-LocalUser,Remove-NetFirewallRule -ErrorAction Stop | Out-Null
if ((git rev-parse HEAD) -ne $env:GITHUB_SHA -or (git status --porcelain)) {
  throw 'Expected a clean checkout at the dispatched SHA'
}
$nonce = [guid]::NewGuid().ToString('N').Substring(0,8)
$root = Join-Path ([IO.Path]::GetPathRoot($env:RUNNER_TEMP)) "ig-$nonce"
$cold = Join-Path $root 'cold'
$offline = Join-Path $root 'offline'
$entry = 'src\scripts\windows\installer\verify-rebuild.ps1'
$ProbeAddress = ([Net.Dns]::GetHostAddresses('registry.npmjs.org') |
  Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1).IPAddressToString
if (-not $ProbeAddress) { throw 'No IPv4 address for network control' }
New-Item -ItemType Directory -Path $root | Out-Null
foreach ($work in $cold,$offline) {
  New-Item -ItemType Directory -Path "$work\src" | Out-Null
  git checkout-index --all "--prefix=$($work.Replace('\','/'))/src/"
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path "$work\$entry")) { throw 'Source export failed' }
}
function Copy-OfflineInputs {
  $cache = "$cold\inputs\win-x64"
  $transfer = "$offline\inputs\win-x64"
  New-Item -ItemType Directory -Path "$transfer\npm" | Out-Null
  foreach ($item in Get-ChildItem -LiteralPath $cache -Force) {
    if ($item.Name -eq 'npm') { continue }
    if ($item.PSIsContainer -and $item.Name -match '^cp312-[a-f0-9]{64}$') {
      New-Item -ItemType Directory -Path "$transfer\$($item.Name)" | Out-Null
      Copy-Item "$($item.FullName)\*.whl" "$transfer\$($item.Name)"
    } elseif (-not $item.PSIsContainer -and $item.Name -match '^(?:[a-f0-9]{64}|[a-f0-9]{128})$') {
      Copy-Item -LiteralPath $item.FullName -Destination $transfer
    } else { throw 'Unexpected build cache entry' }
  }
  Copy-Item -LiteralPath "$cache\npm\_cacache" -Destination "$transfer\npm" -Recurse
}
$ps = "$PSHOME\powershell.exe"
Test-Egress $false
$account = "ig-$nonce"
$rule = "ig-offline-$nonce"
$password = ConvertTo-SecureString ([guid]::NewGuid().ToString('N') + 'aA1!') -AsPlainText -Force
$user = New-LocalUser -Name $account -Password $password -UserMayNotChangePassword
try {
  $sid = $user.SID.Value
  $usersGroup = 'S-1-5-32-545'
  if ($sid -notin (Get-LocalGroupMember -SID $usersGroup).SID.Value) {
    Add-LocalGroupMember -SID $usersGroup -Member $user
  }
  icacls $offline /grant "*$($sid):(OI)(CI)M" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'Offline workspace ACL failed' }
  New-NetFirewallRule -Name $rule -DisplayName $rule -Profile Any -Action Block -Direction Outbound -LocalUser "D:(A;;CC;;;$sid)" | Out-Null
  Invoke-OfflinePhase OfflineCheck
  & $ps -NoProfile -NonInteractive -File "$cold\$entry" -Phase Cold -ProbeAddress $ProbeAddress
  if ($LASTEXITCODE -ne 0) { throw 'Cold build failed' }
  Copy-OfflineInputs
  Invoke-OfflinePhase Offline
} finally {
  $password.Dispose()
  try { Remove-LocalUser -SID $user.SID } finally {
    Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue | Remove-NetFirewallRule
  }
}

python -IB "$PSScriptRoot\verify-installer.py" "$cold\src" "$offline\src"
if ($LASTEXITCODE -ne 0) { throw 'Installer comparison failed' }
"installer=$offline\src\scripts\windows\installer\Output\$binary" | Out-File -FilePath $env:GITHUB_OUTPUT -Encoding utf8 -Append

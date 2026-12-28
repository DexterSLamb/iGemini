param([switch]$NoDownloads)
$InputManifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'downloads.lock.json') -Raw | ConvertFrom-Json
$CliRelease = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\common\claude-code-release.json') -Raw | ConvertFrom-Json
if ($env:IGEMINI_OFFLINE -and $env:IGEMINI_OFFLINE -notin '0','1') { throw 'IGEMINI_OFFLINE must be 0 or 1' }
$OfflineBuild = $NoDownloads -or $env:IGEMINI_OFFLINE -eq '1'
$InputRoot = $env:IGEMINI_CACHE
if (-not $InputRoot) { $InputRoot = Join-Path $env:LOCALAPPDATA 'iGemini-build' }
if ($env:OS -eq 'Windows_NT' -and $InputRoot -notmatch '^[a-z]:[\\/]') { throw 'IGEMINI_CACHE must be a full local path' }
if (-not [IO.Path]::IsPathRooted($InputRoot)) { throw 'IGEMINI_CACHE must be absolute' }
$InputRoot = Join-Path ([IO.Path]::GetFullPath($InputRoot)) 'win-x64'

function Get-IgeminiInput([string]$Name) {
  $algorithm = 'SHA256'
  if ($Name -in 'native','wrapper') {
    $spec = if ($Name -eq 'wrapper') { $CliRelease.wrapper } else { $CliRelease.platforms.'win32-x64' }
    $algorithm = 'SHA512'
    if ($spec.integrity -cnotmatch '^sha512-') { throw "Missing hash: $Name" }
    $bytes = [Convert]::FromBase64String($spec.integrity.Substring(7))
    $hash = [BitConverter]::ToString($bytes).Replace('-','').ToLowerInvariant()
    $archive = $spec.package.Split('/')[-1] + '-' + $CliRelease.version + '.tgz'
    $url = "https://registry.npmjs.org/$($spec.package)/-/$archive"
  } else {
    $hash = $InputManifest.$Name.sha256
    $url = $InputManifest.$Name.url
  }
  $digits = if ($algorithm -eq 'SHA512') { 128 } else { 64 }
  if (-not $hash -or $hash.Length -ne $digits -or $hash -cnotmatch '^[a-f0-9]+$') { throw "Invalid hash: $Name" }
  if ($url -cnotmatch '^https://') { throw "Invalid URL: $Name" }
  $file = Join-Path $InputRoot $hash
  if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
    if ($OfflineBuild) { throw "Missing offline dependency: $Name" }
    [IO.Directory]::CreateDirectory($InputRoot) | Out-Null
    $tempFile = "$file.$([Guid]::NewGuid().ToString('N')).part"
    try {
      Invoke-WebRequest -Uri $url -OutFile $tempFile -TimeoutSec 900 -UseBasicParsing
      if ((Get-FileHash -LiteralPath $tempFile -Algorithm $algorithm).Hash -ne $hash) {
        throw "Download checksum mismatch: $Name"
      }
      [IO.File]::Move($tempFile, $file)
    } finally {
      if (Test-Path -LiteralPath $tempFile) { [IO.File]::Delete($tempFile) }
    }
  }
  if (((Get-Item -LiteralPath $file).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      (Get-FileHash -LiteralPath $file -Algorithm $algorithm).Hash -ne $hash) {
    throw "Invalid cache entry: $Name"
  }
  return $file
}

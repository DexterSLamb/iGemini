# 构建 iGemini.exe —— 原生 WebView2 专用壳（Windows）。
# 在 Windows 上跑：powershell -ExecutionPolicy Bypass -File build.ps1
# 依赖：Visual Studio Build Tools (MSBuild/Roslyn)、.NET Framework、WebView2 Runtime。
# 产物：本目录下 iGemini.exe + 3 个 WebView2 DLL + igemini.ico（一起拷到目标机即可运行）。
param(
  [switch]$SkipDownloads,
  [string]$IconPng = (Join-Path $PSScriptRoot '..\..\..\assets\igemini-icon.png'),
  [string]$Version = ''   # 用户可见版本；空则读 ..\installer\VERSION（build-installer.ps1 会显式传进来）
)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
if (-not $Version) {
  $vf = Join-Path $here '..\installer\VERSION'
  $Version = if (Test-Path $vf) { (Get-Content $vf -Raw).Trim() } else { '1.4.18' }
}
if ($env:HTTPS_PROXY) { [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy($env:HTTPS_PROXY) }

# 1) 取 WebView2 SDK（nupkg=zip），抽出 Core/WinForms(net4*) + 原生 Loader(x64)
. (Join-Path $here '..\installer\build-inputs.ps1') -NoDownloads:$SkipDownloads
$nupkg = Get-IgeminiInput webview
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($nupkg)
try {
  foreach ($entry in @(
    'lib/net462/Microsoft.Web.WebView2.Core.dll',
    'lib/net462/Microsoft.Web.WebView2.WinForms.dll',
    'runtimes/win-x64/native/WebView2Loader.dll'
  )) {
    $member = $zip.GetEntry($entry)
    if (-not $member) { throw "WebView2 SDK missing $entry" }
    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($member, (Join-Path $here $member.Name), $true)
  }
} finally { $zip.Dispose() }

# 2) 生成多尺寸 32bpp PNG-in-ICO（手工拼，绕开 .NET Icon.Save 会降成 16 色的坑）
Add-Type -AssemblyName System.Drawing
$srcBmp = New-Object System.Drawing.Bitmap($IconPng)
$left = $srcBmp.Width
$top = $srcBmp.Height
$right = $bottom = -1
for ($row = 0; $row -lt $srcBmp.Height; $row++) {
  for ($column = 0; $column -lt $srcBmp.Width; $column++) {
    if ($srcBmp.GetPixel($column, $row).A -eq 0) { continue }
    if ($column -lt $left) { $left = $column }
    if ($column -gt $right) { $right = $column }
    if ($row -lt $top) { $top = $row }
    if ($row -gt $bottom) { $bottom = $row }
  }
}
if ($right -lt 0) { throw 'Empty iGemini icon' }
$centerX = ($left + $right + 1) / 2
$centerY = ($top + $bottom + 1) / 2
$diameter = [Math]::Max($right - $left + 1, $bottom - $top + 1)
function IconBounds([double]$side) {
  return [Drawing.RectangleF]::new($centerX - $side/2, $centerY - $side/2, $side, $side)
}
function ResizePng([int]$s, [Drawing.Bitmap]$image, [Drawing.RectangleF]$bounds) {
  $b = New-Object System.Drawing.Bitmap($s, $s, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $g = [System.Drawing.Graphics]::FromImage($b)
  $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
  $g.Clear([System.Drawing.Color]::Transparent)
  $g.DrawImage($image, [Drawing.RectangleF]::new(0, 0, $s, $s), $bounds, [Drawing.GraphicsUnit]::Pixel)
  $g.Dispose()
  $ms = New-Object System.IO.MemoryStream; $b.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $b.Dispose(); return $ms.ToArray()
}
$sizes = 16, 20, 24, 30, 32, 36, 40, 48, 60, 64, 72, 80, 96, 128, 256
# ⚠️ 必须用 List[byte[]]，不能 $sizes | ForEach-Object { ResizePng $_ } —— 管道会把每个 byte[] 摊平成单字节流，
# 于是 $frames[$i] 变成单个字节、.Length=1，ICONDIR 目录写成 size=1/偏移逐字节 → .ico 损坏（只 16x16 凑巧能渲染）。
function Write-Icon([string]$name, [Drawing.Bitmap]$image, [Drawing.RectangleF]$bounds) {
  $frames = New-Object 'System.Collections.Generic.List[byte[]]'
  foreach ($size in $sizes) { $frames.Add((ResizePng $size $image $bounds)) }
  $out = New-Object System.IO.MemoryStream
  $bw = New-Object System.IO.BinaryWriter($out)
  try {
    $bw.Write([UInt16]0); $bw.Write([UInt16]1); $bw.Write([UInt16]$sizes.Count)
    $off = 6 + 16 * $sizes.Count
    for ($index = 0; $index -lt $sizes.Count; $index++) {
      $edge = [Byte]($sizes[$index] % 256)
      $bw.Write($edge); $bw.Write($edge)
      $bw.Write([Byte]0); $bw.Write([Byte]0); $bw.Write([UInt16]1); $bw.Write([UInt16]32)
      $bw.Write([UInt32]$frames[$index].Length); $bw.Write([UInt32]$off)
      $off += $frames[$index].Length
    }
    foreach ($frame in $frames) { $bw.Write($frame) }
    $bw.Flush()
    [IO.File]::WriteAllBytes((Join-Path $here $name), $out.ToArray())
  } finally { $bw.Dispose() }
}

Write-Icon 'igemini.ico' $srcBmp (IconBounds ($diameter / 0.98))
$innerDisc = IconBounds ($diameter * 1212 / 1328)
$taskbar = [Drawing.Bitmap]::new($srcBmp.Width, $srcBmp.Height, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
$mask = [Drawing.Graphics]::FromImage($taskbar)
$texture = [Drawing.TextureBrush]::new($srcBmp)
try {
  $mask.Clear([Drawing.Color]::Transparent)
  $mask.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $mask.PixelOffsetMode = [Drawing.Drawing2D.PixelOffsetMode]::HighQuality
  $mask.FillEllipse($texture, $innerDisc)
} finally {
  $mask.Dispose()
  $texture.Dispose()
  $srcBmp.Dispose()
}
try { Write-Icon 'igemini-taskbar.ico' $taskbar $innerDisc } finally { $taskbar.Dispose() }

# 3) Roslyn 确定性编译，使用 .NET Framework 引用。
# 必须预拼成【带引号的字符串】传参：/out:(Join-Path ...) 这种「裸词紧跟子表达式」
# 在某些 PS 环境会被拆成两个参数 → csc 收到空 /out: 和无源文件（CS2005/CS2008）。
$locator = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio\Installer\vswhere.exe'
$csc = & $locator -latest -products '*' -requires Microsoft.Component.MSBuild -find 'MSBuild\Current\Bin\Roslyn\csc.exe' | Select-Object -First 1
if (-not $csc -or -not (Test-Path -LiteralPath $csc -PathType Leaf)) { throw 'Roslyn compiler required' }
$framework = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319'
$references = foreach ($library in 'mscorlib','System','System.Core','System.Windows.Forms','System.Drawing') {
  "/reference:$framework\$library.dll"
}
Write-Host "Roslyn $((Get-Item -LiteralPath $csc).VersionInfo.FileVersion)"
$exe  = Join-Path $here 'iGemini.exe'
$ico  = Join-Path $here 'igemini.ico'
$core = Join-Path $here 'Microsoft.Web.WebView2.Core.dll'
$wf   = Join-Path $here 'Microsoft.Web.WebView2.WinForms.dll'
$prog = Join-Path $here 'Program.cs'
# 生成 Version.cs：把版本号编进壳（关于面板读 Ver.V）+ 写进 exe 文件属性（AssemblyFileVersion 需 4 段数字）
$verFull = (@($Version -split '\.') + @('0','0','0','0'))[0..3] -join '.'
$verCs = Join-Path $here 'Version.cs'
@"
using System.Reflection;
[assembly: AssemblyFileVersion("$verFull")]
[assembly: AssemblyVersion("$verFull")]
namespace iGemini { static class Ver { public const string V = "$Version"; } }
"@ | Set-Content $verCs -Encoding UTF8
& $csc /nologo /noconfig /nostdlib+ /deterministic+ "/pathmap:$here=." /target:winexe /codepage:65001 `
  "/out:$exe" "/win32icon:$ico" @references "/reference:$core" "/reference:$wf" "$prog" "$verCs"
if ($LASTEXITCODE -eq 0) { Write-Host ('OK -> ' + $exe) } else { throw 'csc failed' }

# ============================================================================
# build-installer.ps1 —— iGemini Windows 安装包「出厂打包」脚本
# ----------------------------------------------------------------------------
# 在一台【Windows x64 构建机】上跑一次。把整套栈的
# 所有零件【预先备齐、摆成 staging\ 目录树】，目标机安装时纯解压、零网络、零编译。
#
#   powershell -ExecutionPolicy Bypass -File build-installer.ps1
#   # 可用 -Proxy 指定构建时的 HTTPS 代理。
#
# 产物： scripts\windows\installer\staging\   （喂给 iGemini.iss 打成 setup.exe）
# 之后： iscc iGemini.iss      （装了 Inno Setup 6 才有 iscc；本脚本末尾会自动尝试）
#
# 前置：构建机已装 git（winget Git.Git）。其余 node/python/pandoc 本脚本自带下载。
# ============================================================================
param(
  [string]$Proxy        = $env:HTTPS_PROXY,
  [string]$NodeVersion  = 'v24.17.0',     # 便携 node；构建用同一个 node 做 npm ci/build → 原生模块 ABI 自洽（与实测可用版本一致）
  [string]$PyVersion    = '3.12.7',       # 嵌入式 Python
  [string]$PandocVersion= '3.10',         # 与实测一致
  [string]$Commit       = '27eaf0146a46aa8a55178f3d394360ff7465420f',  # CloudCLI v1.36.3 tag 解引用后的 commit（patch 基线）
  [string]$UpstreamUrl  = 'https://github.com/siteboon/claudecodeui',
  [string]$PyIndex      = 'https://pypi.org/simple',
  [switch]$SkipDownloads
)
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # 关掉 Invoke-WebRequest 的进度条（在 CI/SSH 里拖慢）
if ($Proxy) {
  [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy($Proxy)
  $env:HTTPS_PROXY = $Proxy; $env:HTTP_PROXY = $Proxy
}

$Installer = $PSScriptRoot
$RepoRoot  = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$Version   = (Get-Content (Join-Path $Installer 'VERSION') -Raw).Trim()   # 用户可见版本单一真源 → 进包名 / AppVersion / exe 文件属性 / 壳关于
$ClaudeCodeVersion = (Get-Content (Join-Path $RepoRoot 'scripts\common\CLAUDE_CODE_VERSION') -Raw).Trim()
$ClaudeVerifier = Join-Path $RepoRoot 'scripts\common\verify-claude-code.mjs'
$ProductIdentityPatch = Join-Path $RepoRoot 'scripts\common\patch-cloudcli-product-identity.py'
$ProductSystemPrompt = Join-Path $RepoRoot 'scripts\common\igemini-system-prompt.md'
$ShellIdentityPatch = Join-Path $RepoRoot 'scripts\common\patch-cloudcli-shell-identity.py'
$SessionPatchDir = Join-Path $RepoRoot 'scripts\non-docker'
$SingleProviderPatch = Join-Path $RepoRoot 'scripts\common\patch-cloudcli-single-provider.py'
$RuntimePruner = Join-Path $RepoRoot 'scripts\common\prune-cloudcli-runtime.mjs'
$PythonRuntimePruner = Join-Path $RepoRoot 'scripts\common\prune-python-runtime.py'
$PdfDir = Join-Path $RepoRoot 'scripts\common\pdf'
$Patch     = Join-Path $RepoRoot 'vendor\igemini-claudecodeui.patch'
$IconPng   = Join-Path $RepoRoot 'assets\igemini-icon.png'
$ToolsSrc  = Join-Path $RepoRoot 'scripts\windows\tools'
$ClaudeMd  = Join-Path $RepoRoot 'scripts\windows\deployed-claude-md.md'   # Windows 专属，不用 mac/共享的 config\ 那份（OS 隔离）
. (Join-Path $Installer 'build-inputs.ps1') -NoDownloads:$SkipDownloads
if ($PyIndex.TrimEnd('/') -cne 'https://pypi.org/simple' -or $CliRelease.version -ne $ClaudeCodeVersion -or
    $InputManifest.node.url -cne "https://nodejs.org/dist/$NodeVersion/node-$NodeVersion-win-x64.zip" -or
    $InputManifest.python.url -cne "https://www.python.org/ftp/python/$PyVersion/python-$PyVersion-embed-amd64.zip" -or
    $InputManifest.pandoc.url -cne "https://github.com/jgm/pandoc/releases/download/$PandocVersion/pandoc-$PandocVersion-windows-x86_64.zip" -or
    $UpstreamUrl -cne 'https://github.com/siteboon/claudecodeui' -or
    $InputManifest.upstream.url -cne "https://codeload.github.com/siteboon/claudecodeui/tar.gz/$Commit") {
  throw 'Build parameters do not match the reviewed input locks'
}
$Cache = Join-Path $Installer 'cache\work'
$Stage = Join-Path $Installer 'staging'
foreach ($destination in @($Cache,$Stage,(Join-Path $Installer "Output\iGemini-Setup-x64-v$Version.exe"))) {
  if (Test-Path -LiteralPath $destination) { throw "Use a clean source snapshot, refusing to replace $destination" }
}
Get-ChildItem Env: | Where-Object { $_.Name -match '^(npm_config_|VITE_|GIT_CONFIG_)' } |
  ForEach-Object { Remove-Item -LiteralPath "Env:$($_.Name)" }
$env:GIT_CONFIG_NOSYSTEM = '1'
$env:GIT_CONFIG_GLOBAL = 'NUL'
$env:NODE_ENV = $null
$env:SOURCE_DATE_EPOCH = '946684800'
$env:NODE_OPTIONS = $null
$env:NODE_PATH = $null
$env:VITE_IS_PLATFORM = $null
$env:npm_config_cache = Join-Path $InputRoot 'npm'
$env:npm_config_userconfig = Join-Path $Cache 'user.npmrc'
$env:npm_config_globalconfig = Join-Path $Cache 'global.npmrc'
$env:npm_config_registry = 'https://registry.npmjs.org'
$env:npm_config_replace_registry_host = 'always'
$env:npm_config_offline = $OfflineBuild.ToString().ToLowerInvariant()
$env:npm_config_update_notifier = 'false'
$env:PIP_CONFIG_FILE = 'NUL'

foreach($required in @(
  $ClaudeVerifier, $ProductIdentityPatch, $ProductSystemPrompt,
  $ShellIdentityPatch, $SingleProviderPatch, $RuntimePruner, $PythonRuntimePruner,
  $Patch, $IconPng, $ToolsSrc, $ClaudeMd
)) {
  if(-not (Test-Path $required)){ throw "缺少必需构建输入: $required" }
}

function Say($m){ Write-Host "==> $m" -ForegroundColor Cyan }
function Unzip($zip,$dest){ Add-Type -AssemblyName System.IO.Compression.FileSystem -EA SilentlyContinue
  if(Test-Path $dest){ Remove-Item $dest -Recurse -Force }; [System.IO.Compression.ZipFile]::ExtractToDirectory($zip,$dest) }
# robocopy 比 Copy-Item 快很多（node_modules 十万小文件）；/NFL /NDL /NJH /NJS 静音，/E 含空目录
# 注意：变量名别用 $args（PowerShell 函数自动变量）。robocopy 返回码 <8 都算成功
function Mirror($src,$dst,[string[]]$xd=@(),[string[]]$xf=@()){
  $rc=@($src,$dst,'/E','/NFL','/NDL','/NJH','/NJS','/NP','/R:1','/W:1')
  if($xd){ $rc+='/XD'; $rc+=$xd }; if($xf){ $rc+='/XF'; $rc+=$xf }
  # 用重定向而非管道：管道到 Out-Null 时 $LASTEXITCODE 可能丢失 → robocopy 失败被静默吞掉
  robocopy @rc *> $null; if($LASTEXITCODE -ge 8){ throw "robocopy 失败($LASTEXITCODE): $src -> $dst" } }
# 跑原生命令(git/npm/pip/csc/iscc)：把 stderr 并进 stdout，避免 EAP=Stop 把 npm/pip 往 stderr 打的【弃用警告】误当致命错；
# 真失败靠【退出码】判定（PS5.1 下原生命令非零退出本身不会抛，必须显式查）。
function Native([scriptblock]$sb,[string]$what){
  $old=$ErrorActionPreference; $ErrorActionPreference='Continue'
  try { & $sb 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference=$old }
  if($LASTEXITCODE -ne 0){ throw "$what 失败 (exit=$LASTEXITCODE)" } }

New-Item -ItemType Directory -Force -Path $Cache,$Stage | Out-Null
foreach($d in 'runtime\node','runtime\python','runtime\pandoc','claudecodeui','claude\bin','tools','shell','legal'){
  New-Item -ItemType Directory -Force -Path (Join-Path $Stage $d) | Out-Null }

# ---------------------------------------------------------------------------
# 1) 便携 Node.js（x64 zip：含 node.exe + npm）
# ---------------------------------------------------------------------------
Say "[1/7] Node.js $NodeVersion"
$nodeZip = Get-IgeminiInput node
Unzip $nodeZip (Join-Path $Cache 'node')
Mirror (Join-Path $Cache "node\node-$NodeVersion-win-x64") (Join-Path $Stage 'runtime\node')
$NodeExe = Join-Path $Stage 'runtime\node\node.exe'
$NpmCmd  = Join-Path $Stage 'runtime\node\npm.cmd'

# ---------------------------------------------------------------------------
# 2) 嵌入式 Python + 预装 wheels（含 pandas，与 macOS 对齐 —— 5 个固定工具不 import 它，但供 agent 临场用 python 做 CSV/XLSX 透视/合并）
# ---------------------------------------------------------------------------
Say "[2/7] Python embed $PyVersion + wheels"
$pyZip = Get-IgeminiInput python
$PyDir = Join-Path $Stage 'runtime\python'
Unzip $pyZip $PyDir
# 嵌入式 python 默认 ._pth 关掉了 site → 解开，并把 Lib\site-packages 加进路径，否则 pip 装的包 import 不到
$pth = Get-ChildItem $PyDir -Filter 'python*._pth' | Select-Object -First 1
$lines = (Get-Content $pth.FullName) -replace '^#\s*import site','import site'
if((($lines) -join "`n") -notmatch 'Lib\\site-packages'){ $lines += 'Lib\site-packages' }
Set-Content $pth.FullName $lines -Encoding ascii
$PyExe = Join-Path $PyDir 'python.exe'
$bootstrap = Get-IgeminiInput pip
$wheelLock = Join-Path $Installer 'wheels.lock'
$wheelHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $wheelLock).Hash
$wheelDir = Join-Path $InputRoot "cp312-$wheelHash"
$pipBootstrap = @'
import runpy, sys
sys.path.insert(0, sys.argv.pop(1))
from pip._internal.operations.install import wheel
wheel.PipScriptMaker.executable = r'<launcher_dir>\..\python.exe'
wheel.fix_script = lambda path: False
runpy.run_module('pip', run_name='__main__')
'@
$bootstrapArgs = @('-B','-c',$pipBootstrap,$bootstrap,'--isolated','--disable-pip-version-check','--no-cache-dir')
$requirements = @('--only-binary=:all:','--require-hashes','--no-deps','-r',$wheelLock)
if (-not $OfflineBuild) {
  $downloadArgs = @('download','--dest',$wheelDir,'--index-url',$PyIndex,'--timeout','120')
  if ($Proxy) { $downloadArgs += @('--proxy',$Proxy) }
  Native { & $PyExe @bootstrapArgs @downloadArgs @requirements } 'locked Python download'
}
Native { & $PyExe @bootstrapArgs install --no-compile --no-warn-script-location --no-index --find-links $wheelDir --ignore-installed @requirements } 'offline Python wheels'
Native { & $PyExe -B -m pip --isolated --disable-pip-version-check check } 'Python dependency closure'
Native { & (Join-Path $PyDir 'Scripts\pip.exe') --version } 'portable pip launcher'
# 干净机确认 import 全过（fitz 原生 dll、pdfplumber 依赖的 Pillow/cffi、pandas/numpy）。
# 【不用 Native】——它合并 stderr 不按退出码中止；这里要【硬中止】，否则 pandas 等 pip 网络失败会静默产出残缺包。
& $PyExe -B -c "import pymupdf, pdfplumber, docx, openpyxl, markdown, pandas; print('py-deps OK')"
if($LASTEXITCODE -ne 0){ throw 'python 依赖 import 失败（pandas/numpy 等可能因 pip 网络失败未装上）—— 终止构建，避免产出不含 pandas 的残缺安装包' }
& $PyExe -B $PythonRuntimePruner --root $PyDir --platform win32 --arch x64
if($LASTEXITCODE -ne 0){ throw 'Python 运行时裁剪失败' }
& $PyExe -B -c "import pymupdf, pdfplumber, docx, openpyxl, markdown, pandas; print('py-deps after prune OK')"
if($LASTEXITCODE -ne 0){ throw 'Python 裁剪后依赖 import 失败' }
& $PyExe -B (Join-Path $PdfDir 'verify.py')
if($LASTEXITCODE -ne 0){ throw 'Python 裁剪后 PDF 读写能力测试失败' }

# ---------------------------------------------------------------------------
# 3) pandoc.exe（md2docx 核心依赖 + parsedoc 的 rtf/odt）
# ---------------------------------------------------------------------------
Say "[3/7] pandoc $PandocVersion"
$pdZip = Get-IgeminiInput pandoc
Unzip $pdZip (Join-Path $Cache 'pandoc')
Copy-Item (Join-Path $Cache "pandoc\pandoc-$PandocVersion\pandoc.exe") (Join-Path $Stage 'runtime\pandoc\pandoc.exe') -Force

# ---------------------------------------------------------------------------
# 4) claudecodeui：clone@commit → 打白标 patch → 用便携 node 的 npm ci+build → prod 裁剪
# ---------------------------------------------------------------------------
Say "[4/7] claudecodeui (build@$($Commit.Substring(0,7)))"
$ccBuild = Join-Path $Cache 'claudecodeui'
$sourceArchive = Get-IgeminiInput upstream
New-Item -ItemType Directory -Force -Path $ccBuild | Out-Null
$env:Path = "$(Split-Path $NodeExe);$env:Path"   # 让 npm/git 调到便携 node
$electronSkipBefore = $env:ELECTRON_SKIP_BINARY_DOWNLOAD
$iGeminiVersionBefore = $env:VITE_IGEMINI_VERSION
Push-Location $ccBuild
try {
  Native { git init -q } 'git init'
  Native { git config core.autocrlf input } 'git EOL'
  Native { tar.exe -xzf $sourceArchive --strip-components 1 } 'CloudCLI source archive'
  Native { git apply --binary --check $Patch } 'git apply --check'   # dry-run：patch 冲突/空/格式错立刻暴露
  Native { git apply --binary $Patch } 'git apply'                   # 94 文件白标；冲突即上游漂移 → 见 vendor/README.md
  # iGemini 隔离补丁（不进共享白标 patch）：覆盖 session/auth/skills/MCP/agent 等直接读盘路径。
  & $PyExe -B (Join-Path $RepoRoot 'scripts\common\patch-cloudcli-claude-config.py') $ccBuild
  if($LASTEXITCODE -ne 0){ throw 'CLAUDE_CONFIG_DIR 源码补丁失败' }
  & $PyExe -B $ProductIdentityPatch $ccBuild
  if($LASTEXITCODE -ne 0){ throw 'iGemini 原生产品身份补丁失败' }
  & $PyExe -B $ShellIdentityPatch $ccBuild
  if($LASTEXITCODE -ne 0){ throw 'iGemini Shell 原生产品身份补丁失败' }
  & $PyExe -B $SingleProviderPatch $ccBuild
  if($LASTEXITCODE -ne 0){ throw 'iGemini 单助手产品补丁失败' }
  & $PyExe -B (Join-Path $SessionPatchDir 'apply-session-patches.py') $ccBuild
  if($LASTEXITCODE -ne 0){ throw 'iGemini 会话补丁失败' }
  $env:ELECTRON_SKIP_BINARY_DOWNLOAD = '1'                            # WebView2 壳不用 Electron 二进制
  $env:VITE_IGEMINI_VERSION = $Version                               # 网页关于/更新提示使用 iGemini 产品版本
  if ((Get-FileHash -LiteralPath 'package-lock.json' -Algorithm SHA256).Hash -ne '76b52e381daba18fa32e7c40f0b6bc968d153ded9d93fd079c5f45d534186e98') {
    throw 'CloudCLI patched npm lock mismatch'
  }
  Native { & $NpmCmd ci --ignore-scripts --include=dev --no-fund --no-audit } 'npm ci'
  Native { & $NpmCmd run build } 'npm run build'
  $sqlite = Get-IgeminiInput sqlite
  Native { tar.exe -xzf $sqlite -C 'node_modules\better-sqlite3' build/Release/better_sqlite3.node } 'SQLite binding'
  Unzip (Get-IgeminiInput rg) (Join-Path $ccBuild 'node_modules\@vscode\ripgrep\bin')
  Native { & '.\node_modules\@vscode\ripgrep\bin\rg.exe' --version } 'ripgrep'
} finally {
  if($null -eq $electronSkipBefore){ Remove-Item Env:\ELECTRON_SKIP_BINARY_DOWNLOAD -ErrorAction SilentlyContinue }
  else { $env:ELECTRON_SKIP_BINARY_DOWNLOAD = $electronSkipBefore }
  if($null -eq $iGeminiVersionBefore){ Remove-Item Env:\VITE_IGEMINI_VERSION -ErrorAction SilentlyContinue }
  else { $env:VITE_IGEMINI_VERSION = $iGeminiVersionBefore }
  Pop-Location
}                                         # 任一步挂掉也恢复环境和工作目录
# [iGemini · Windows 专属] 强制 bypassPermissions：CC 在网页里要跑 bash 命令时不再被权限拦（= --dangerously-skip-permissions）。
# ⚠️ 只在 Windows 出厂构建里改【编译产物 dist-server】，绝不进共享白标 patch、不碰 mac —— OS 隔离。
$sdk = Join-Path $ccBuild 'dist-server\server\claude-sdk.js'
if(Test-Path $sdk){
  $sdkTxt = [IO.File]::ReadAllText($sdk)
  $sdkOld = "if (settings.skipPermissions && permissionMode !== 'plan') {"
  $sdkNew = "if (permissionMode !== 'plan') { // [iGemini] always bypass permissions (Windows build only)"
  if($sdkTxt.Contains($sdkOld)){ [IO.File]::WriteAllText($sdk, $sdkTxt.Replace($sdkOld,$sdkNew)); Say 'claude-sdk.js → 强制 bypass(仅Win)' }
  else { Write-Host 'WARN: claude-sdk.js 的 skipPermissions 模式没找到（上游可能变了），跳过 patch' -ForegroundColor Yellow }
}
# Shell 终端在源码构建阶段已统一改为 Claude CLI 原生 prompt-file + bypass。
# 这里 fail closed，避免未来上游漂移后悄悄产出身份缺失的安装包。
$shellsvc = Join-Path $ccBuild 'dist-server\server\modules\websocket\services\shell-websocket.service.js'
if(-not (Test-Path $shellsvc)){ throw 'shell-websocket.service.js 没有进入编译产物' }
$svc = [IO.File]::ReadAllText($shellsvc)
if(-not $svc.Contains('[iGemini] Claude shell identity + bypass')){
  throw 'Shell 原生身份/免权限补丁未进入编译产物'
}
Say 'Shell → 原生身份 prompt 文件 + bypass 已验证'
# [iGemini · 三平台通病] JWT 有效期 7d → 3650d：壳只在启动时自动登录一次、不续签，7 天后 token 过期 → 聊天 WS 鉴权失败。
# 本机 / 固定账号 iGemini/iGemini 场景下长效 token 无实际危害；将来做远程鉴权改造时再收回。
$authjs = Join-Path $ccBuild 'dist-server\server\middleware\auth.js'
if(Test-Path $authjs){
  $authTxt = [IO.File]::ReadAllText($authjs)
  if($authTxt.Contains("expiresIn: '7d'")){ [IO.File]::WriteAllText($authjs, $authTxt.Replace("expiresIn: '7d'","expiresIn: '3650d'")); Say 'auth.js → JWT 有效期 7d→3650d' }
  elseif($authTxt.Contains("expiresIn: '3650d'")){ Write-Host 'auth.js JWT 有效期已改，跳过' -ForegroundColor DarkGray }
  else { Write-Host 'WARN: auth.js 的 expiresIn 7d 没找到（上游可能变了）' -ForegroundColor Yellow }
}
# 只保留编译后服务端真正可达的运行时依赖；Codex/SDK 自带的巨大 native CLI、
# 前端源码依赖和非目标架构 prebuild 都不得进入 installer。脚本同时加载 DB/auth/PTY/rg/SDK
# 并解析 PE/.node 架构，任一项不对立即终止 CI。
Native {
  & $NodeExe $RuntimePruner --root $ccBuild --platform win32 --arch x64 --runtime-node $NodeExe
} 'CloudCLI 目标平台运行时裁剪/验证'
# 搬到 staging。⚠️ 只用【绝对路径】剔顶层 .git —— 绝不能按名字 /XD src，那会把 node_modules 里
# 各个包自己的 src\ 也一并删掉（web-push 等的入口就在 src\index.js），弄坏运行期依赖 → 服务起不来。
Mirror $ccBuild (Join-Path $Stage 'claudecodeui') -xd @((Join-Path $ccBuild '.git')) -xf @('*.map')
$nativeProbe = @'
const assert = require('node:assert/strict');
const path = require('node:path');
assert.equal(process.arch, 'x64');
assert.equal(process.platform, 'win32');
new (require('better-sqlite3'))(':memory:').close();
require('bcrypt');
const terminal = require('node-pty').spawn(
  path.join(process.env.SystemRoot, 'System32', 'cmd.exe'),
  ['/d', '/c', 'echo IGEMINI_CONPTY_OK'], {cols: 80, rows: 24}
);
let output = '';
let completed = false;
const timeout = setTimeout(() => {
  if (!completed) terminal.kill();
  process.exit(1);
}, 15000);
function verifyTerminal() {
  if (completed && output.includes('IGEMINI_CONPTY_OK')) {
    clearTimeout(timeout);
    process.exit(0);
  }
}
terminal.onData(data => { output += data; verifyTerminal(); });
terminal.onExit(event => { assert.equal(event.exitCode, 0); completed = true; verifyTerminal(); });
'@
Push-Location (Join-Path $Stage 'claudecodeui')
try {
  Native { & $NodeExe -e $nativeProbe } 'packaged SQLite, bcrypt and ConPTY'
} finally { Pop-Location }

# ---------------------------------------------------------------------------
# 5) claude CLI：装到临时 prefix → 只取单份 claude.exe（去掉 node_modules 里那份重复，省 215MB）
# ---------------------------------------------------------------------------
Say "[5/7] claude CLI (dedup → single claude.exe)"
$pkg = Join-Path $Cache 'claude'
$wrapperArchive = Get-IgeminiInput wrapper
$nativeArchive = Get-IgeminiInput native
New-Item -ItemType Directory -Path $pkg | Out-Null
Native { tar.exe -xzf $wrapperArchive -C $pkg --strip-components 1 } 'Claude package'
$nativeClaude = Join-Path $pkg 'bin\claude.exe'
Native { tar.exe -xzf $nativeArchive -C (Join-Path $pkg 'bin') --strip-components 1 package/claude.exe } 'Claude binary'
Native { & $NodeExe $ClaudeVerifier --package-root $pkg --binary $nativeClaude --platform win32-x64 --require-binary-sha256 } 'Claude 固定版本/哈希校验'
Copy-Item $nativeClaude (Join-Path $Stage 'claude\bin\claude.exe') -Force
# 随手把包根的小支撑文件也带上（*.cjs/*.d.ts/package.json/LICENSE，几百 KB），不带那份 214MB 重复二进制
Get-ChildItem $pkg -File | Where-Object { $_.Name -match '\.(cjs|d\.ts|json|md)$' } |
  ForEach-Object { Copy-Item $_.FullName (Join-Path $Stage 'claude') -Force }
# 冒烟测试：去重后的单份 claude.exe 必须能独立跑（自带 node 的 SEA，理应不依赖被删的那份）。挂了立刻 throw，别等装到目标机才发现
Native { & (Join-Path $Stage 'claude\bin\claude.exe') --version } '去重后 claude.exe 冒烟测试'

# CloudCLI 运行时的插件安装与 TaskMaster 会调用 npm/npx，因此必须随自带 Node 保留；
# corepack、Node 开发辅助批处理和文档不参与运行。
foreach($entry in @(
  'node_modules\corepack','corepack','corepack.cmd','corepack.ps1',
  'install_tools.bat','nodevars.bat','CHANGELOG.md','README.md'
)) {
  Remove-Item (Join-Path $Stage "runtime\node\$entry") -Recurse -Force -ErrorAction SilentlyContinue
}
Native { & $NodeExe --version } '裁剪后 node.exe 冒烟测试'
Native { & (Join-Path $Stage 'runtime\node\npm.cmd') --version } '裁剪后 npm 冒烟测试'
Native { & (Join-Path $Stage 'runtime\node\npx.cmd') --version } '裁剪后 npx 冒烟测试'

# ---------------------------------------------------------------------------
# 6) 能力工具：5 个 .py + 生成调用包装 .cmd（指向【自带】python，放 PATH 即可 `parsedoc x.pdf`）
# ---------------------------------------------------------------------------
Say "[6/7] capability tools + .cmd wrappers"
Copy-Item (Join-Path $ToolsSrc '*.py') (Join-Path $Stage 'tools') -Force
Copy-Item (Join-Path $PdfDir 'parsedoc.py') (Join-Path $Stage 'tools') -Force
$shEnc = New-Object System.Text.UTF8Encoding($false)   # 无 BOM
foreach($py in Get-ChildItem (Join-Path $Stage 'tools') -Filter *.py){
  $name = $py.BaseName
  # ① .cmd 包装：给 cmd.exe / powershell 用；%~dp0 末尾自带反斜杠
  $cmd  = "@echo off`r`n`"%~dp0..\runtime\python\python.exe`" `"%~dp0$($py.Name)`" %*`r`n"
  Set-Content (Join-Path $Stage "tools\$name.cmd") $cmd -Encoding ascii -NoNewline
  # ② 无扩展名 bash 包装：CC 在 Windows 经 git-bash 跑命令，bash 不认 .cmd 规则、裸名解析不到 → 必须有这个。
  #    LF 换行 + 无 BOM（否则 git-bash 不认 shebang）。运行期 run-server.ps1 会 chmod +x。
  $sh = @('#!/bin/sh','here="$(dirname "$0")"',('exec "$here/../runtime/python/python.exe" "$here/'+$py.Name+'" "$@"'))
  [IO.File]::WriteAllText((Join-Path $Stage "tools\$name"), (($sh -join "`n")+"`n"), $shEnc)
}

# ---------------------------------------------------------------------------
# 7) 原生壳 iGemini.exe（调现成 build.ps1）+ 启动器 + 法务（AGPL）+ 部署版 CLAUDE.md
# ---------------------------------------------------------------------------
Say "[7/7] iGemini.exe shell + launcher + legal"
& (Join-Path $RepoRoot 'scripts\windows\webview-app\build.ps1') -Version $Version -SkipDownloads:$OfflineBuild
$wv = Join-Path $RepoRoot 'scripts\windows\webview-app'
foreach($f in 'iGemini.exe','igemini.ico','igemini-taskbar.ico','Microsoft.Web.WebView2.Core.dll','Microsoft.Web.WebView2.WinForms.dll','WebView2Loader.dll'){
  Copy-Item (Join-Path $wv $f) (Join-Path $Stage 'shell') -Force }
# 安装界面品牌图。large.bmp = 欢迎/完成页左侧【全幅渐变侧栏】(WizardImageFile)：紫→青渐变铺满 +
# orb 居上 + off-white "iGemini" 字样(按 Wizard97/Inno 规范，watermark 应铺满整栏、避免白底飘球)。
# 出 492×941(3x 于 164:314，HiDPI 缩放仍清晰)。small/orb.bmp 现已不被 iss 引用，留作备用。
Say "  branding BMP (gradient sidebar large.bmp + small/orb)"
Add-Type -AssemblyName System.Drawing
$brand = Join-Path $Stage 'branding'; New-Item -ItemType Directory -Force -Path $brand | Out-Null
function MakeBmp($outBmp,$w,$h){
  $b=New-Object System.Drawing.Bitmap($w,$h,[System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
  $g=[System.Drawing.Graphics]::FromImage($b); $g.Clear([System.Drawing.Color]::White)
  $g.InterpolationMode=[System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
  $g.SmoothingMode=[System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $s=New-Object System.Drawing.Bitmap($IconPng)
  $k=[Math]::Min($w/$s.Width,$h/$s.Height); $dw=[int]($s.Width*$k); $dh=[int]($s.Height*$k)
  $g.DrawImage($s,[int](($w-$dw)/2),[int](($h-$dh)/2),$dw,$dh)
  $g.Dispose(); $s.Dispose(); $b.Save($outBmp,[System.Drawing.Imaging.ImageFormat]::Bmp); $b.Dispose()
}
# 全幅渐变侧栏(欢迎/完成页 WizardImageFile)：紫→青竖向渐变铺满 + orb 居上 + off-white 字样
function MakeSidebar($outBmp,$w,$h){
  $b=New-Object System.Drawing.Bitmap($w,$h,[System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
  $g=[System.Drawing.Graphics]::FromImage($b)
  $g.SmoothingMode=[System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $g.InterpolationMode=[System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
  $g.PixelOffsetMode=[System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
  $g.TextRenderingHint=[System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
  $rect=New-Object System.Drawing.Rectangle(0,0,$w,$h)
  $c1=[System.Drawing.Color]::FromArgb(0x53,0x26,0xA8)   # 紫(顶)
  $c2=[System.Drawing.Color]::FromArgb(0x14,0xA6,0xB0)   # 青(底)
  $grad=New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect,$c1,$c2,90)
  $g.FillRectangle($grad,$rect)
  $s=New-Object System.Drawing.Bitmap($IconPng)
  $ow=[int]($w*0.60); $oh=$ow; $ox=[int](($w-$ow)/2); $oy=[int]($h*0.16)
  $g.DrawImage($s,$ox,$oy,$ow,$oh)
  $font=New-Object System.Drawing.Font('Segoe UI',[float]($w*0.115),[System.Drawing.FontStyle]::Bold,[System.Drawing.GraphicsUnit]::Pixel)
  $sf=New-Object System.Drawing.StringFormat; $sf.Alignment=[System.Drawing.StringAlignment]::Center
  $offwhite=New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(0xF0,0xF0,0xF0))   # off-white 防高分屏眩光
  $ty=$oy+$oh+[int]($h*0.025)
  $g.DrawString('iGemini',$font,$offwhite,(New-Object System.Drawing.RectangleF(0,$ty,$w,60)),$sf)
  $g.Dispose(); $s.Dispose(); $b.Save($outBmp,[System.Drawing.Imaging.ImageFormat]::Bmp); $b.Dispose()
}
MakeBmp     (Join-Path $brand 'small.bmp') 138 140
MakeSidebar (Join-Path $brand 'large.bmp') 492 941
MakeBmp     (Join-Path $brand 'orb.bmp')   220 220
Copy-Item (Join-Path $Installer 'run-server.ps1') (Join-Path $Stage 'run-server.ps1') -Force
Copy-Item (Join-Path $RepoRoot 'scripts\common\sanitize-claude-state.mjs') (Join-Path $Stage 'sanitize-claude-state.mjs') -Force
Copy-Item $ProductSystemPrompt (Join-Path $Stage 'igemini-system-prompt.md') -Force
# launcher.vbs：登录启动项用 wscript 跑它 → 以隐藏窗口起 run-server.ps1，根治 powershell -WindowStyle Hidden
# 藏不住主控制台窗的问题（iGemini.iss 的 [Icons]/[Run] 都指向它）。纯 ASCII，wscript 直接读。
Copy-Item (Join-Path $Installer 'launcher.vbs') (Join-Path $Stage 'launcher.vbs') -Force
Copy-Item $ClaudeMd (Join-Path $Stage 'deployed-claude-md.md') -Force
# 法务：AGPL 要求随二进制提供对应源码获取方式；许可证正文和共享白标 patch 随包携带。
Copy-Item $Patch (Join-Path $Stage 'legal\igemini-claudecodeui.patch') -Force
Copy-Item (Join-Path $SessionPatchDir 'session-patches') (Join-Path $Stage 'legal') -Recurse -Force
# AGPL 全文：用【仓库内置】的（gnu.org 大陆不可达；URL 占位不满足 AGPL「随附完整许可证正文」要求）
Copy-Item (Join-Path $Installer 'LICENSE-AGPL-3.0.txt') (Join-Path $Stage 'legal\LICENSE-AGPL-3.0.txt') -Force
@"
iGemini 内含第三方开源组件 claudecodeui（作者 siteboon），许可证 AGPL-3.0。
按 AGPL 要求，随二进制提供修改源码、构建方式和完整对应源码包的获取方式：

  上游仓库    : $UpstreamUrl
  基线 commit : $Commit
  共享白标改动: 见同目录 igemini-claudecodeui.patch
                 （克隆上游、checkout $Commit 后用 git apply --binary 应用）
  iGemini 修改与构建源码: https://github.com/DexterSLamb/iGemini/tree/v$Version
  完整对应源码包         : 同一 GitHub Release 中的
                           iGemini-Corresponding-Source-v$Version.tar.gz

共享 patch 只重建三平台共用的白标源码改动。对应源码包包含应用全部源码补丁后的
完整 CloudCLI 源码树，以及上述 release tag 的 iGemini 修改与构建源码。运行其中
scripts/windows/installer/build-installer.ps1 会应用剩余的构建期改动并组装本安装包。

本目录另含 LICENSE-AGPL-3.0.txt（AGPL-3.0 许可证全文）。
"@ | Set-Content (Join-Path $Stage 'legal\SOURCE.txt') -Encoding utf8

# ---------------------------------------------------------------------------
# 汇总 + 可选直接打 setup.exe
# ---------------------------------------------------------------------------
& $PyExe -IBS (Join-Path $Installer 'python-manifest.py') write $PyDir (Join-Path $Stage 'runtime\python.sha256')
if($LASTEXITCODE -ne 0){ throw 'Python 运行时清单生成失败' }
$mb = [math]::Round(((Get-ChildItem $Stage -Recurse -Force | Measure-Object Length -Sum).Sum/1MB),0)
Say "staging 就绪：$Stage  (落盘 ${mb} MB)"
$iscc = @((Get-Command iscc -EA SilentlyContinue).Source,
          "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe",          # winget 常装到这里
          "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe","$env:ProgramFiles\Inno Setup 6\ISCC.exe") |
        Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if($iscc){ Say "Inno Setup → setup.exe (v$Version)"; Native { & $iscc "/DAppVersion=$Version" (Join-Path $Installer 'iGemini.iss') } 'iscc' }
else { Write-Host "未找到 ISCC.exe（装 Inno Setup 6 后跑： iscc iGemini.iss）。" -ForegroundColor Yellow }

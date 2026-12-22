#!/usr/bin/env pwsh
<#
.SYNOPSIS
  gemini-app-cli Windows（x64 / ARM64）一键安装、升级与卸载脚本。

.DESCRIPTION
  一键安装命令：
    powershell -c "irm https://raw.githubusercontent.com/lzhshen/gemini-app-releases/main/install.ps1 | iex"

  支持通过参数或环境变量控制：
    -Version / $env:GEMINI_APP_VERSION           指定版本（例如 v0.7.0）
    -Uninstall / $env:GEMINI_APP_UNINSTALL=1     卸载 gemini-app-cli
    -Force / $env:GEMINI_APP_FORCE=1             强制停止活跃任务并覆盖/卸载
    -Yes / $env:GEMINI_APP_YES=1                 非交互模式，自动采用默认选项
    -NoSetup / $env:GEMINI_APP_NO_SETUP=1        安装后跳过 gemini-app-cli setup
    -NoModifyPath / $env:GEMINI_APP_NO_MODIFY_PATH=1
                                                 不自动修改用户 PATH
    -GeminiApp / $env:GEMINI_APP_GEMINI_ACTION   原生 Gemini App 版本策略：auto|install|skip|downgrade
    -Archive / $env:GEMINI_APP_ARCHIVE           从本地 .zip 压缩包安装（用于离线或本地验证）
    -Repo / $env:GEMINI_APP_REPO                 GitHub 分发仓库（默认 lzhshen/gemini-app-releases）
    $env:GITHUB_TOKEN / $env:GH_TOKEN            私有仓库鉴权 Token（未设置时自动尝试 gh CLI）
    $env:GEMINI_APP_INSTALLER_URL                覆盖原生 Gemini App 安装包 URL 或本地 .exe 路径
    $env:GEMINI_APP_INSTALLER_SHA256             覆盖原生 Gemini App 安装包 SHA256
#>

param(
  [string]$Version = $env:GEMINI_APP_VERSION,
  [string]$Repo = $(if ($env:GEMINI_APP_REPO) { $env:GEMINI_APP_REPO } else { "lzhshen/gemini-app-releases" }),
  [string]$InstallDir = $(if ($env:GEMINI_APP_INSTALL_DIR) { $env:GEMINI_APP_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA "gemini-app" }),
  [string]$Archive = $env:GEMINI_APP_ARCHIVE,
  [ValidateSet("auto", "install", "skip", "downgrade")]
  [string]$GeminiApp = $(if ($env:GEMINI_APP_GEMINI_ACTION) { $env:GEMINI_APP_GEMINI_ACTION } else { "auto" }),
  [switch]$Uninstall = ($env:GEMINI_APP_UNINSTALL -eq "1"),
  [switch]$Force = ($env:GEMINI_APP_FORCE -eq "1"),
  [switch]$Yes = ($env:GEMINI_APP_YES -eq "1"),
  [switch]$NoSetup = ($env:GEMINI_APP_NO_SETUP -eq "1"),
  [switch]$NoModifyPath = ($env:GEMINI_APP_NO_MODIFY_PATH -eq "1")
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$MinNodeVersion = [version]"22.19.0"
$BinDir = Join-Path $InstallDir "bin"
# 命令名（规则 24）：gemini-app-cli 是主命令，gemini-app 是一直保留、行为相同的旧名字（待确认问题 LQ12）。
$CliName = "gemini-app-cli"
$LegacyCliName = "gemini-app"
$GhToken = if ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } elseif ($env:GH_TOKEN) { $env:GH_TOKEN } else { "" }
$Script:NodeBin = ""
$Script:SetupSucceeded = $false
$Script:InstalledCliVer = ""

# 与 install.sh 同一套前缀：==> / [OK] 写标准输出，[!] / [X] 写标准错误，不缩进。
function Write-Info([string]$Msg) { Write-Host "==> $Msg" -ForegroundColor Cyan }
function Write-Ok([string]$Msg)   { Write-Host "[OK] $Msg" -ForegroundColor Green }
# 标准错误直接连着控制台时，[Console]::Error 按系统代码页写，中文会变成 ??（Windows PowerShell 5.1，2026-12-12 实测）：
# 这时改用 Write-Host（走控制台的 Unicode 接口），与标准输出同在一块屏幕上；被重定向时照旧写标准错误。
function Write-StdErr([string]$Line, [ConsoleColor]$Color) {
  if ([Console]::IsErrorRedirected) { [Console]::Error.WriteLine($Line) } else { Write-Host $Line -ForegroundColor $Color }
}
function Write-Warn([string]$Msg) { Write-StdErr "[!] $Msg" Yellow }
function Write-Err([string]$Msg)  { Write-StdErr "[X] $Msg" Red }

# 未处理的错误一律以 [X] 写到标准错误并以退出码 1 结束（对应 install.sh 的 die）。
trap {
  Write-Err $_.Exception.Message
  exit 1
}

function Test-IsInteractive {
  return (-not $Yes) -and (-not [Console]::IsInputRedirected) -and (-not [Console]::IsOutputRedirected)
}

function Read-YesNo([string]$Question, [bool]$DefaultYes = $true) {
  if (-not (Test-IsInteractive)) { return $DefaultYes }
  $suffix = if ($DefaultYes) { "[Y/n]" } else { "[y/N]" }
  $reply = Read-Host "$Question $suffix"
  if ([string]::IsNullOrWhiteSpace($reply)) { return $DefaultYes }
  return $reply.Trim() -match "^(y|yes)$"
}

function Compare-DotVersions([string]$A, [string]$B) {
  $pa = $A.Split(".") | ForEach-Object { [int]($_ -replace '[^0-9].*', '') }
  $pb = $B.Split(".") | ForEach-Object { [int]($_ -replace '[^0-9].*', '') }
  $len = [Math]::Max($pa.Count, $pb.Count)
  for ($i = 0; $i -lt $len; $i++) {
    $va = if ($i -lt $pa.Count) { $pa[$i] } else { 0 }
    $vb = if ($i -lt $pb.Count) { $pb[$i] } else { 0 }
    if ($va -lt $vb) { return -1 }
    if ($va -gt $vb) { return 1 }
  }
  return 0
}

# 捕获原生命令的输出。gemini-app（Node.js）总是输出 UTF-8，而 Windows PowerShell 5.1 按 [Console]::OutputEncoding
# （系统 OEM 代码页）解码捕获的输出：捕获期间临时改成不带 BOM 的 UTF-8，结束后恢复。
function Invoke-NativeQuiet([string]$Exe, [string[]]$ArgsList) {
  $prevPref = $ErrorActionPreference
  $prevEncoding = [Console]::OutputEncoding
  $ErrorActionPreference = "Continue"
  try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
    $output = & $Exe @ArgsList 2>&1
    $code = $LASTEXITCODE
    # Windows PowerShell 5.1 把标准错误的每一行包成 ErrorRecord（NativeCommandError），只取原文。
    $lines = $output | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" } }
    return @{ ExitCode = $code; Output = ($lines -join "`n") }
  } finally {
    [Console]::OutputEncoding = $prevEncoding
    $ErrorActionPreference = $prevPref
  }
}

function Test-Platform {
  if (-not [Environment]::Is64BitOperatingSystem) {
    throw "${CliName} 仅支持 64 位 Windows（x64 或 ARM64）。"
  }
  $arch = $env:PROCESSOR_ARCHITECTURE
  if ($arch -and $arch -notin @("AMD64", "x64", "ARM64")) {
    throw "当前处理器架构为 $arch，${CliName} Windows Release 只提供 windows-x64（ARM64 上经系统的 x64 仿真运行）。"
  }
  $archNote = if ($arch -eq "ARM64") { "ARM64，经 x64 仿真运行" } else { "x64" }
  $osVer = [Environment]::OSVersion.Version
  Write-Ok "系统环境：Windows $($osVer.Major).$($osVer.Minor) (Build $($osVer.Build), $archNote)"
}

function Find-NodeBinary {
  $candidates = @()
  $cmd = Get-Command node.exe -ErrorAction SilentlyContinue
  if ($cmd) { $candidates += $cmd.Source }
  $candidates += @(
    (Join-Path $env:ProgramFiles "nodejs\node.exe"),
    (Join-Path $env:LOCALAPPDATA "Programs\nodejs\node.exe")
  )
  foreach ($cand in ($candidates | Select-Object -Unique)) {
    if (-not $cand -or -not (Test-Path $cand)) { continue }
    $res = Invoke-NativeQuiet $cand @("-p", "process.versions.node")
    if ($res.ExitCode -eq 0) {
      $verStr = $res.Output.Trim()
      if ($verStr -match "^\d+\.\d+\.\d+" -and (Compare-DotVersions $verStr $MinNodeVersion.ToString()) -ge 0) {
        $Script:NodeBin = $cand
        return $true
      }
    }
  }
  return $false
}

function Ensure-Node {
  if (Find-NodeBinary) {
    $ver = (Invoke-NativeQuiet $Script:NodeBin @("-v")).Output.Trim()
    Write-Ok "Node.js：$ver ($($Script:NodeBin))"
    return
  }

  Write-Warn "未找到满足要求的 Node.js（需要 >= $MinNodeVersion）。"
  if (-not $Yes -and -not (Read-YesNo "是否通过 winget 自动安装 Node.js 22 LTS？" $true)) {
    throw "请先安装 Node.js >= $MinNodeVersion（例如：winget install -e --id OpenJS.NodeJS.LTS），然后重试。"
  }

  $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
  if (-not $winget) {
    throw "未检测到 winget。请前往 https://nodejs.org 安装 Node.js 22 LTS 后重新运行安装脚本。"
  }

  Write-Info "通过 winget 安装 OpenJS.NodeJS.LTS..."
  & winget.exe install -e --id OpenJS.NodeJS.LTS --accept-package-agreements --accept-source-agreements
  if ($LASTEXITCODE -ne 0) {
    throw "winget 安装 Node.js 失败（退出码 $LASTEXITCODE）。"
  }

  # 刷新当前会话 PATH
  $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
  if (-not (Find-NodeBinary)) {
    throw "Node.js 安装后仍无法定位，请重新打开 PowerShell 窗口并重试。"
  }
  $ver = (Invoke-NativeQuiet $Script:NodeBin @("-v")).Output.Trim()
  Write-Ok "已安装 Node.js：$ver ($($Script:NodeBin))"
}

function Test-GhAuth {
  $gh = Get-Command gh.exe -ErrorAction SilentlyContinue
  if (-not $gh) { return $false }
  $res = Invoke-NativeQuiet $gh.Source @("auth", "status")
  return ($res.ExitCode -eq 0)
}

function Resolve-LatestTag {
  $apiUrl = "https://api.github.com/repos/$Repo/releases/latest"
  $headers = @{ "Accept" = "application/vnd.github+json"; "User-Agent" = "gemini-app-installer" }
  if ($GhToken) { $headers["Authorization"] = "Bearer $GhToken" }

  try {
    $resp = Invoke-RestMethod -Uri $apiUrl -Headers $headers -Method Get
    if ($resp.tag_name) { return [string]$resp.tag_name }
  } catch {
    # 私有仓库无 Token 时自动尝试 gh CLI
  }

  if (Test-GhAuth) {
    $res = Invoke-NativeQuiet "gh.exe" @("api", "repos/$Repo/releases/latest", "--jq", ".tag_name")
    if ($res.ExitCode -eq 0 -and $res.Output.Trim()) {
      return $res.Output.Trim()
    }
  }

  throw "无法获取 $Repo 的最新 Release（若仓库为私有，请先执行 gh auth login 或设置 `$env:GITHUB_TOKEN）。"
}

function Download-ReleaseAsset([string]$Tag, [string]$AssetName, [string]$DestPath) {
  $publicUrl = "https://github.com/$Repo/releases/download/$Tag/$AssetName"
  if (-not $GhToken) {
    try {
      Invoke-WebRequest -Uri $publicUrl -OutFile $DestPath -UseBasicParsing
      return $true
    } catch {
      # 继续尝试鉴权回退
    }
  }

  if ($GhToken) {
    try {
      $headers = @{ "Authorization" = "Bearer $GhToken"; "Accept" = "application/vnd.github+json"; "User-Agent" = "gemini-app-installer" }
      $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/$Tag" -Headers $headers -Method Get
      $asset = $rel.assets | Where-Object { $_.name -eq $AssetName } | Select-Object -First 1
      if ($asset -and $asset.url) {
        $dlHeaders = @{ "Authorization" = "Bearer $GhToken"; "Accept" = "application/octet-stream"; "User-Agent" = "gemini-app-installer" }
        Invoke-WebRequest -Uri $asset.url -Headers $dlHeaders -OutFile $DestPath -UseBasicParsing
        return $true
      }
    } catch {
      # 继续尝试 gh CLI
    }
  }

  if (Test-GhAuth) {
    if (Test-Path $DestPath) { Remove-Item -Force $DestPath }
    $res = Invoke-NativeQuiet "gh.exe" @("release", "download", $Tag, "-R", $Repo, "-p", $AssetName, "-O", $DestPath)
    if ($res.ExitCode -eq 0 -and (Test-Path $DestPath)) { return $true }
  }

  return $false
}

function Assert-Sha256([string]$FilePath, [string]$Expected) {
  $actual = (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
  $target = $Expected.Trim().ToLowerInvariant()
  if ($actual -ne $target) {
    throw "SHA256 校验失败：$(Split-Path -Leaf $FilePath)（期望 $target，实际 $actual）"
  }
}

# 已装好的命令入口：先找新名字，升级前的旧安装只有旧名字；都没有时交回 $null。
function Get-ExistingCliCmd {
  foreach ($name in @($CliName, $LegacyCliName)) {
    $candidate = Join-Path $BinDir "$name.cmd"
    if (Test-Path $candidate) { return $candidate }
  }
  return $null
}

function Stop-ExistingService {
  $existingCmd = Get-ExistingCliCmd
  if (-not $existingCmd) { return }
  Write-Info "检查并停止已运行的 $CliName 后台托管..."
  $argsList = @("service", "stop")
  if ($Force) { $argsList += "--force" }
  $res = Invoke-NativeQuiet $existingCmd $argsList
  if ($res.ExitCode -eq 0) {
    Write-Ok "后台托管已停止"
    Start-Sleep -Milliseconds 500
  } elseif ($res.Output -match "运行在进行") {
    throw "当前有活跃任务正在执行，已中止操作。请等待任务完成，或加 -Force 强制停止：$($res.Output)"
  }
}

function Invoke-Uninstall {
  Write-Info "开始卸载 $CliName..."
  $existingCmd = Get-ExistingCliCmd
  if ($existingCmd) {
    $argsList = @("uninstall")
    if ($Force) { $argsList += "--force" }
    & $existingCmd @argsList
    if ($LASTEXITCODE -ne 0) {
      throw "$CliName uninstall 执行失败（若有活跃任务可加 -Force），未删除程序文件。"
    }
    Start-Sleep -Milliseconds 500
  } else {
    Write-Warn "未在 $BinDir 找到 $CliName，跳过 CLI 清理步骤。"
  }

  # 两个名字的命令入口逐个删掉并说明（它们在安装目录里，下面删安装目录时也会一并删掉）。
  foreach ($name in @($CliName, $LegacyCliName)) {
    $entry = Join-Path $BinDir "$name.cmd"
    if (Test-Path $entry) {
      Remove-Item -Path $entry -Force
      Write-Ok "已删除命令入口：$entry"
    }
  }
  if (Test-Path $InstallDir) {
    Remove-Item -Path $InstallDir -Recurse -Force
    Write-Ok "已删除安装目录：$InstallDir"
  }

  # 从用户 PATH 移除 BinDir（指定了 -NoModifyPath 时不碰用户 PATH）
  $userPath = if ($NoModifyPath) { $null } else { [Environment]::GetEnvironmentVariable("Path", "User") }
  if ($userPath) {
    $parts = $userPath.Split(";") | Where-Object { $_ -and ($_ -ne $BinDir) }
    $newPath = $parts -join ";"
    if ($newPath -ne $userPath) {
      [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
      Write-Ok "已从用户 PATH 移除：$BinDir"
    }
  }
  Write-Ok "$CliName 卸载完成（原生 Gemini App 与对话数据未受影响）。"
}

function Ensure-UserPath {
  $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
  $parts = @()
  if ($userPath) { $parts = $userPath.Split(";") | Where-Object { $_ } }

  if ($parts -contains $BinDir) {
    Write-Ok "用户 PATH 已包含 $BinDir"
  } elseif ($NoModifyPath) {
    Write-Warn "$BinDir 不在 PATH 中（已指定 -NoModifyPath），请手动添加。"
  } else {
    $updated = (($parts + $BinDir) -join ";")
    [Environment]::SetEnvironmentVariable("Path", $updated, "User")
    Write-Ok "已将 $BinDir 添加到用户 PATH（新开终端生效）"
  }

  if (($env:Path.Split(";")) -notcontains $BinDir) {
    $env:Path = "$BinDir;$env:Path"
  }
}

function Install-ReleaseBundle([string]$ZipPath, [string]$ResolvedTag, [string]$WorkDir) {
  $extractDir = Join-Path $WorkDir "extracted"
  Expand-Archive -LiteralPath $ZipPath -DestinationPath $extractDir -Force

  $bundleDir = Join-Path $extractDir "gemini-app"
  $cliJs = Join-Path $bundleDir "app\bin\gemini-app.js"
  $driverExe = Join-Path $bundleDir "driver\gemini-app-driver.exe"
  if (-not (Test-Path $cliJs))     { throw "压缩包结构无效：缺少 gemini-app\app\bin\gemini-app.js" }
  if (-not (Test-Path $driverExe)) { throw "压缩包结构无效：缺少 gemini-app\driver\gemini-app-driver.exe" }

  $installedVer = (Get-Content -Path (Join-Path $bundleDir "VERSION") -Raw).Trim()
  $meta = @{
    version     = $installedVer
    tag         = $ResolvedTag
    repo        = $Repo
    nodePath    = $Script:NodeBin
    installedAt = (Get-Date).ToString("o")
  } | ConvertTo-Json -Depth 4
  Set-Content -Path (Join-Path $bundleDir "install-meta.json") -Value $meta -Encoding UTF8

  $parentDir = Split-Path -Parent $InstallDir
  if (-not (Test-Path $parentDir)) { New-Item -ItemType Directory -Path $parentDir -Force | Out-Null }

  $stagingDir = "$InstallDir.staging.$PID"
  $backupDir = "$InstallDir.prev.$PID"
  if (Test-Path $stagingDir) { Remove-Item -Recurse -Force $stagingDir }
  if (Test-Path $backupDir)  { Remove-Item -Recurse -Force $backupDir }

  Move-Item -Path $bundleDir -Destination $stagingDir
  try {
    if (Test-Path $InstallDir) {
      Move-Item -Path $InstallDir -Destination $backupDir
    }
    Move-Item -Path $stagingDir -Destination $InstallDir
  } catch {
    if (-not (Test-Path $InstallDir) -and (Test-Path $backupDir)) {
      Move-Item -Path $backupDir -Destination $InstallDir
    }
    throw "切换安装目录失败（可能有进程占用文件），已回滚原版本：$_"
  }
  if (Test-Path $backupDir) { Remove-Item -Recurse -Force $backupDir }

  # 生成干净的命令入口（内核会自动发现同级 driver\gemini-app-driver.exe）。
  # 不把 node 的调用放进括号块：块里的 %ERRORLEVEL% 在解析时就展开成 0，退出码会丢掉。
  New-Item -ItemType Directory -Path $BinDir -Force | Out-Null
  $cmdContent = @"
@echo off
setlocal
set "GA_HOME=$InstallDir"
set "GA_NODE=node"
if exist "$($Script:NodeBin)" set "GA_NODE=$($Script:NodeBin)"
"%GA_NODE%" "%GA_HOME%\app\bin\gemini-app.js" %*
exit /b %ERRORLEVEL%
"@
  # 新旧两个名字各一个命令入口，内容相同。
  foreach ($name in @($CliName, $LegacyCliName)) {
    Set-Content -Path (Join-Path $BinDir "$name.cmd") -Value $cmdContent -Encoding ASCII
  }
  $Script:InstalledCliVer = $installedVer

  Ensure-UserPath
  Write-Ok "已安装 $CliName v$installedVer 到 $InstallDir"
}

function Get-InstalledGeminiAppVersion {
  $baseDir = Join-Path $env:LOCALAPPDATA "Google\Gemini"
  if (-not (Test-Path $baseDir)) { return $null }
  $newest = $null
  foreach ($dir in (Get-ChildItem -Path $baseDir -Directory -Filter "app-*" -ErrorAction SilentlyContinue)) {
    $exe = Join-Path $dir.FullName "Gemini.exe"
    if (-not (Test-Path $exe)) { continue }
    $ver = $dir.Name.Substring(4)
    if (-not $newest -or (Compare-DotVersions $ver $newest) -gt 0) {
      $newest = $ver
    }
  }
  return $newest
}

function Stop-GeminiAppProcesses {
  $procs = Get-Process -Name "Gemini" -ErrorAction SilentlyContinue
  if ($procs) {
    Write-Info "正在退出运行中的 Gemini.exe..."
    $procs | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
  }
}

function Install-GeminiAppFromExe([string]$Url, [string]$ExpectedSha, [string]$ExpectedVer, [string]$WorkDir, [bool]$UninstallFirst = $false) {
  $exeFile = Join-Path $WorkDir "GeminiSetup-$ExpectedVer.exe"
  if ($Url -match "^file://") {
    $localPath = $Url.Substring(7)
    Copy-Item -LiteralPath $localPath -Destination $exeFile -Force
  } elseif (Test-Path $Url) {
    Copy-Item -LiteralPath $Url -Destination $exeFile -Force
  } else {
    Write-Info "正在从 Google 官方直链下载原生 Gemini App ($ExpectedVer)..."
    Invoke-WebRequest -Uri $Url -OutFile $exeFile -UseBasicParsing
  }

  if ($ExpectedSha) {
    Write-Info "校验 Gemini App 安装包 SHA256..."
    Assert-Sha256 $exeFile $ExpectedSha
    Write-Ok "安装包 SHA256 校验通过"
  }

  Stop-GeminiAppProcesses

  if ($UninstallFirst) {
    Write-Info "卸载当前更高版本的 Gemini App..."
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($winget) {
      Invoke-NativeQuiet $winget.Source @("uninstall", "-e", "--id", "Google.GeminiDesktop", "--silent") | Out-Null
    }
    $uninstaller = Join-Path $env:LOCALAPPDATA "Google\Gemini\Uninstall Gemini.exe"
    if (Test-Path $uninstaller) {
      Start-Process -FilePath $uninstaller -ArgumentList "/S" -Wait
    }
    Start-Sleep -Seconds 2
  }

  Write-Info "正在安装原生 Gemini App ($ExpectedVer)..."
  $proc = Start-Process -FilePath $exeFile -ArgumentList "/S" -Wait -PassThru
  if ($proc.ExitCode -ne 0) {
    throw "Gemini App 安装程序退出码非 0：$($proc.ExitCode)"
  }

  $afterVer = Get-InstalledGeminiAppVersion
  if ($afterVer) {
    Write-Ok "原生 Gemini App 已就绪：版本 $afterVer"
  } else {
    Write-Warn "安装程序已完成，但未检测到 %LOCALAPPDATA%\Google\Gemini\app-*\Gemini.exe，请手动启动一次 Gemini App 确认。"
  }
}

function Invoke-NativeGeminiAppCheck([string]$WorkDir) {
  if ($GeminiApp -eq "skip") {
    Write-Info "已跳过原生 Gemini App 版本检查（-GeminiApp skip）。"
    return
  }

  $compatPath = Join-Path $InstallDir "compat.json"
  if (-not (Test-Path $compatPath)) { return }
  $compat = Get-Content -Path $compatPath -Raw | ConvertFrom-Json
  $spec = $compat.geminiApp.'windows-x64'
  if (-not $spec -or -not $spec.version) { return }

  $pinnedVer = [string]$spec.version
  $pinnedUrl = [string]$spec.installer.url
  $pinnedSha = [string]$spec.installer.sha256

  if ($env:GEMINI_APP_INSTALLER_URL) {
    $pinnedUrl = $env:GEMINI_APP_INSTALLER_URL
    $pinnedSha = if ($env:GEMINI_APP_INSTALLER_SHA256) { $env:GEMINI_APP_INSTALLER_SHA256 } else { "" }
  }

  $installedVer = Get-InstalledGeminiAppVersion

  # 状态 1：未安装
  if (-not $installedVer) {
    Write-Warn "未检测到原生 Gemini App（当前 CLI 已验证版本：$pinnedVer）。"
    if ($GeminiApp -in @("install", "downgrade")) {
      Install-GeminiAppFromExe $pinnedUrl $pinnedSha $pinnedVer $WorkDir $false
      return
    }
    if (Test-IsInteractive) {
      if (Read-YesNo "是否现在从 Google 官方直链一键安装已验证版本 Gemini App $pinnedVer？" $true) {
        Install-GeminiAppFromExe $pinnedUrl $pinnedSha $pinnedVer $WorkDir $false
      } else {
        Write-Warn "已跳过安装 Gemini App。后续可随时执行：winget install -e --id Google.GeminiDesktop --version $pinnedVer"
      }
    } else {
      Write-Warn "非交互模式下跳过安装 Gemini App（可传入 -GeminiApp install 自动安装 $pinnedVer）。"
    }
    return
  }

  $cmp = Compare-DotVersions $installedVer $pinnedVer

  # 状态 2：一致
  if ($cmp -eq 0) {
    Write-Ok "原生 Gemini App：$installedVer（已验证版本）"
    return
  }

  # 状态 3：偏低
  if ($cmp -lt 0) {
    Write-Warn "原生 Gemini App 当前版本 $installedVer 低于已验证版本 $pinnedVer。"
    if ($GeminiApp -in @("install", "downgrade")) {
      Install-GeminiAppFromExe $pinnedUrl $pinnedSha $pinnedVer $WorkDir $false
      return
    }
    if (Test-IsInteractive) {
      if (Read-YesNo "是否一键升级到已验证版本 $pinnedVer？" $true) {
        Install-GeminiAppFromExe $pinnedUrl $pinnedSha $pinnedVer $WorkDir $false
      } else {
        Write-Warn "保留当前版本 $installedVer 继续。"
      }
    } else {
      Write-Warn "非交互模式下保留当前版本 $installedVer（可传入 -GeminiApp install 升级到 $pinnedVer）。"
    }
    return
  }

  # 状态 4：偏高
  Write-Warn "检测到原生 Gemini App $installedVer，高于当前 CLI 已验证版本 $pinnedVer！"
  Write-Warn "不同版本的界面结构可能发生变化，可能导致部分操作异常。"
  if ($GeminiApp -eq "downgrade") {
    Install-GeminiAppFromExe $pinnedUrl $pinnedSha $pinnedVer $WorkDir $true
    Write-Warn "降级完成后请确认 Gemini App 登录状态，并留意避免自动升级。"
    return
  }

  if (Test-IsInteractive) {
    Write-Host ""
    Write-Host "请选择处理方式："
    Write-Host "  1) 保留当前更高版本 ($installedVer) 继续（默认，推荐先跑 ${CliName} doctor 实测）"
    Write-Host "  2) 卸载高版本并降级安装已验证版本 ($pinnedVer)（可能需要重新登录）"
    Write-Host "  3) 中止安装"
    $choice = Read-Host "请输入选项 [1/2/3]（默认 1）"
    switch ($choice.Trim()) {
      "2" {
        Install-GeminiAppFromExe $pinnedUrl $pinnedSha $pinnedVer $WorkDir $true
        Write-Warn "降级完成后请确认 Gemini App 登录状态。"
      }
      "3" {
        throw "已中止安装。"
      }
      default {
        Write-Ok "保留当前版本 $installedVer 继续。"
      }
    }
  } else {
    Write-Warn "非交互模式下不自动降级，保留 $installedVer（如需自动降级请显式传入 -GeminiApp downgrade）。"
  }
}

function Invoke-PostInstallSetup {
  if ($NoSetup) {
    Write-Info "已跳过 ${CliName} setup（-NoSetup）。随时可运行：${CliName} setup"
    return
  }
  if (-not (Get-InstalledGeminiAppVersion)) {
    Write-Warn "尚未安装原生 Gemini App，跳过 setup。装好后再运行：${CliName} setup"
    return
  }

  $cmdPath = Join-Path $BinDir "$CliName.cmd"
  if (-not (Test-IsInteractive)) {
    if ($Yes) {
      Write-Info "运行 ${CliName} setup --yes..."
      & $cmdPath setup --yes
      if ($LASTEXITCODE -eq 0) { $Script:SetupSucceeded = $true } else { Write-Warn "${CliName} setup 未完全通过，请按提示处理后重试。" }
    } else {
      Write-Info "下一步：运行 ${CliName} setup 完成后台托管与环境体检。"
    }
    return
  }

  Write-Host ""
  if (Read-YesNo "是否现在运行 ${CliName} setup 完成环境配置与体检？" $true) {
    & $cmdPath setup
    if ($LASTEXITCODE -eq 0) { $Script:SetupSucceeded = $true } else { Write-Warn "${CliName} setup 未完全通过，请按提示处理后重新运行 ${CliName} setup。" }
  } else {
    Write-Info "稍后可随时运行：${CliName} setup"
  }
}

# 装完之后检测 Gemini App 是否已登录（与 install.sh 的 ensure_gemini_login 一致）：完整的 setup 已经成功时不再重复。
# 未登录时，交互模式下主动执行 gemini-app-cli app-login（只在登录期间弹出 Gemini App 窗口，在窗口里完成 Google 登录，登完收回后台），
# 之后安装脚本自己再查一次，并等使用者确认登录成功才往下走；仍未登录时问要不要重新弹出（最多 3 次）。
# 非交互模式下只提示，不阻塞无人值守的安装。
# 拉起后台托管看一眼登录状态：交回 State（signed-in / signed-out / failed / unknown）与最后一行输出。
function Get-GeminiLoginState([string]$CmdPath) {
  $res = Invoke-NativeQuiet $CmdPath @("service", "start")
  $lastLine = (($res.Output -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 1)
  $state = if ($res.ExitCode -ne 0) { "failed" } elseif ($res.Output -match "还没有登录") { "signed-out" } elseif ($res.Output -match "已就绪") { "signed-in" } else { "unknown" }
  return @{ State = $state; Line = $lastLine }
}

function Invoke-PostInstallLoginCheck {
  if ($Script:SetupSucceeded) { return }
  if (-not (Get-InstalledGeminiAppVersion)) { return }
  $cmdPath = Join-Path $BinDir "$CliName.cmd"
  Write-Info "检查 Gemini App 登录状态..."
  $check = Get-GeminiLoginState $cmdPath
  switch ($check.State) {
    "signed-in" { Write-Ok "Gemini App 已登录"; return }
    "failed" {
      Write-Warn "无法检查 Gemini App 登录状态：$($check.Line)"
      Write-Warn "请先运行 ${CliName} setup 完成准备（如关掉自己打开的 Gemini App 窗口）。"
      return
    }
    "unknown" { Write-Warn "无法确定 Gemini App 是否已登录：$($check.Line)"; return }
  }
  if (-not (Test-IsInteractive)) {
    Write-Warn "检测到 Gemini App 尚未登录，请在桌面环境中运行 ${CliName} app-login 完成登录。"
    return
  }
  for ($attempt = 1; ; $attempt++) {
    Write-Warn "检测到 Gemini App 尚未登录，即将弹出 Gemini App 窗口引导登录（在窗口里完成 Google 登录，登完窗口自动收回）..."
    & $cmdPath app-login
    # 不只相信 app-login 的结果：自己再查一次。
    if ((Get-GeminiLoginState $cmdPath).State -eq "signed-in") {
      if (Read-YesNo "Gemini App 显示已登录。请确认你已在弹出的 Gemini App 窗口里登录成功" $true) {
        Write-Ok "Gemini App 登录完成"
      } else {
        Write-Warn "Gemini App 检测为已登录；如果登的不是你要的账号，运行 ${CliName} app-login --switch 换账号。"
      }
      return
    }
    Write-Warn "Gemini App 仍未登录。"
    if ($attempt -ge 3 -or -not (Read-YesNo "重新弹出登录窗口？" $true)) {
      Write-Warn "登录未完成，稍后可运行 ${CliName} app-login 重试。"
      return
    }
  }
}

# ---- 主流程 ----

Write-Host ""
Write-Host "  ${CliName} Installer (Windows)" -ForegroundColor White
Write-Host "  把本机已登录的 Gemini 桌面应用包装成命令行工具" -ForegroundColor DarkGray
Write-Host ""

Test-Platform

if ($Uninstall) {
  Invoke-Uninstall
  exit 0
}

if (-not $Archive -and -not $Version -and (Test-Path $InstallDir) -and (Test-IsInteractive)) {
  $verFile = Join-Path $InstallDir "VERSION"
  $curVer = if (Test-Path $verFile) { (Get-Content -Path $verFile -Raw).Trim() } else { "unknown" }
  Write-Info "检测到已安装 ${CliName} (v$curVer) 于 $InstallDir"
  Write-Host "  1) 升级 / 重新安装（默认）"
  Write-Host "  2) 卸载 ${CliName}"
  Write-Host "  3) 退出"
  $menu = Read-Host "请选择操作 [1/2/3]（默认 1）"
  if ($menu.Trim() -eq "2") {
    Invoke-Uninstall
    exit 0
  }
  if ($menu.Trim() -eq "3") {
    Write-Info "已退出。"
    exit 0
  }
}

Ensure-Node

$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gemini-app-install-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $workDir -Force | Out-Null

try {
  if ($Archive) {
    if (-not (Test-Path $Archive)) { throw "找不到指定的本地压缩包：$Archive" }
    $zipFile = (Resolve-Path $Archive).Path
    $resolvedTag = "local"
    Write-Info "使用本地压缩包：$zipFile"
  } else {
    if ($Version) {
      $resolvedTag = if ($Version.StartsWith("v")) { $Version } else { "v$Version" }
    } else {
      Write-Info "查询 $Repo 最新 Release..."
      $resolvedTag = Resolve-LatestTag
    }
    Write-Ok "目标版本：$resolvedTag"

    $assetName = "gemini-app-windows-x64.zip"
    $zipFile = Join-Path $workDir $assetName
    $sumsFile = Join-Path $workDir "SHA256SUMS"

    Write-Info "下载 $assetName..."
    if (-not (Download-ReleaseAsset $resolvedTag $assetName $zipFile)) {
      throw "下载 $assetName 失败（tag: $resolvedTag）。若为私有仓库，请先执行 gh auth login 或设置 `$env:GITHUB_TOKEN。"
    }

    if (Download-ReleaseAsset $resolvedTag "SHA256SUMS" $sumsFile) {
      $line = Get-Content -Path $sumsFile | Where-Object { $_ -match "\s+\*?$([regex]::Escape($assetName))$" } | Select-Object -First 1
      if ($line) {
        $expectedHash = ($line -split "\s+")[0]
        Assert-Sha256 $zipFile $expectedHash
        Write-Ok "SHA256 校验通过"
      } else {
        Write-Warn "SHA256SUMS 中未找到 $assetName，跳过校验。"
      }
    } else {
      Write-Warn "未找到 SHA256SUMS，跳过校验。"
    }
  }

  Stop-ExistingService
  Install-ReleaseBundle $zipFile $resolvedTag $workDir
  Invoke-NativeGeminiAppCheck $workDir
  Invoke-PostInstallSetup
  Invoke-PostInstallLoginCheck

  Write-Host ""
  Write-Host "安装完成：$CliName v$($Script:InstalledCliVer)。直接输入 $CliName 开始使用（旧名字 $LegacyCliName 仍然可用）。" -ForegroundColor Green
} finally {
  if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue }
}

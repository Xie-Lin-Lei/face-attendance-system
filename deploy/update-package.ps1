#Requires -Version 5.1
<#
.SYNOPSIS
    刷新「人脸考勤系统」部署包。

.DESCRIPTION
    录入新人脸/人员后运行本脚本，把最新状态同步进部署包：
      1. 调用 <项目目录>\build-exe.bat 重建桌面 exe；
      2. 复制新 exe 与 data（attendance.db、photos，排除日志）到包内 app\；
      3. 同步 docker-compose.yml 与 .env 到包内 compreface\；
      4. 重新 pg_dump CompreFace 数据库 frs 到包内 compreface\db\frs.sql；
      5. 默认跳过镜像归档；加 -Images 才重新 docker save + gzip -1 导出
         compreface\images\compreface-images.tar.gz（约 2GB，耗时数分钟）；
      6. 同步本脚本自身到包内 source\pack\。

.PARAMETER Images
    重新导出 5 个 CompreFace Docker 镜像到 compreface\images\compreface-images.tar.gz。

.PARAMETER SkipBuild
    跳过重建 exe（仅用现有 dist\人脸考勤系统.exe）。

.PARAMETER SkipDump
    跳过重新 pg_dump 数据库。

.PARAMETER AppDir
    考勤系统项目目录（需包含 app.py、build-exe.bat）；默认自动识别为脚本所在目录（deploy\）的上级目录。

.PARAMETER CompreFaceDir
    CompreFace 目录（含 docker-compose.yml、.env）；默认 <项目目录上级>\CompreFace。

.PARAMETER PackageRoot
    部署包根目录；默认 <项目目录上级>\dist\人脸考勤系统-部署包
    （若脚本从包内 source\pack 运行，则自动使用其所属部署包根目录）。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File deploy\update-package.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File deploy\update-package.ps1 -Images -CompreFaceDir D:\CompreFace
#>
[CmdletBinding()]
param(
    [switch]$Images,
    [switch]$SkipBuild,
    [switch]$SkipDump,
    [string]$AppDir = '',
    [string]$CompreFaceDir = '',
    [string]$PackageRoot = ''
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# 默认项目目录：若脚本位于 <项目目录>\deploy 下，则其上级目录即项目目录
if (-not $AppDir) {
    $ParentDir = Split-Path -Parent $PSScriptRoot
    if ($ParentDir -and (Test-Path -LiteralPath (Join-Path $ParentDir 'build-exe.bat'))) {
        $AppDir = $ParentDir
    } else {
        $AppDir = $PSScriptRoot
    }
}
$WorkDir = Split-Path -Parent $AppDir
if (-not $CompreFaceDir) { $CompreFaceDir = Join-Path $WorkDir 'CompreFace' }
$ExeName            = '人脸考勤系统.exe'
$DefaultPackageRoot = Join-Path $WorkDir 'dist\人脸考勤系统-部署包'
$ImagesList = @(
    'exadel/compreface-postgres-db:1.2.0',
    'exadel/compreface-admin:1.2.0',
    'exadel/compreface-api:1.2.0',
    'exadel/compreface-fe:1.2.0',
    'exadel/compreface-core:1.2.0'
)

function Write-Step([string]$msg) { Write-Host ""; Write-Host "==== $msg ====" -ForegroundColor Cyan }
function Write-Info([string]$msg) { Write-Host "  $msg" }
function Write-Ok([string]$msg)   { Write-Host "  [OK] $msg" -ForegroundColor Green }
function Fail([string]$msg)       { throw $msg }

function Ensure-Dir([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) {
        New-Item -ItemType Directory -Force -Path $path | Out-Null
    }
}

function Resolve-PackageRoot {
    if ($PackageRoot -and $PackageRoot.Trim().Length -gt 0) {
        return $PackageRoot.Trim().TrimEnd('\')
    }
    $here   = $PSScriptRoot
    $parent = Split-Path -Parent $here
    $grand  = $null
    if ($parent) { $grand = Split-Path -Parent $parent }
    if ((Split-Path -Leaf $here) -eq 'pack' -and $parent -and (Split-Path -Leaf $parent) -eq 'source' -and $grand -and (Test-Path -LiteralPath (Join-Path $grand 'compreface'))) {
        return $grand.TrimEnd('\')
    }
    return $DefaultPackageRoot
}

function Ensure-Docker {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        $cands = @(
            'C:\Program Files\Docker\Docker\resources\bin',
            (Join-Path $env:ProgramFiles 'Docker\Docker\resources\bin')
        )
        foreach ($c in $cands) {
            if ($c -and (Test-Path -LiteralPath (Join-Path $c 'docker.exe'))) {
                $env:Path = "$c;$env:Path"
                break
            }
        }
    }
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Fail "未找到 docker 命令，请确认已安装并启动 Docker Desktop。"
    }
}

function Invoke-ProcessCapture {
    param(
        [string]$FileName,
        [string]$Arguments,
        [string]$WorkingDirectory = ''
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        StdOut   = $outTask.Result
        StdErr   = $errTask.Result
    }
}

function Build-Exe {
    $bat = Join-Path $AppDir 'build-exe.bat'
    if (-not (Test-Path -LiteralPath $bat)) { Fail "未找到构建脚本：$bat" }
    Write-Info "调用 $bat ..."
    & $bat | Out-Host
    $rc = $LASTEXITCODE
    if ($rc -ne 0) { Fail "build-exe.bat 失败，退出码 $rc" }
    $exe = Join-Path $AppDir ('dist\' + $ExeName)
    if (-not (Test-Path -LiteralPath $exe)) { Fail "构建完成后未找到 exe：$exe" }
    Write-Ok ("exe 已重建：{0}（{1:N2} MB）" -f $exe, ((Get-Item -LiteralPath $exe).Length / 1MB))
    return $exe
}

function Copy-AppFiles {
    param([string]$ExeSource)
    $pkgApp = Join-Path $script:PkgRoot 'app'
    Ensure-Dir $pkgApp
    $dstExe = Join-Path $pkgApp $ExeName
    Copy-Item -LiteralPath $ExeSource -Destination $dstExe -Force
    Write-Ok ("已复制 exe 到 {0}（{1:N2} MB）" -f $dstExe, ((Get-Item -LiteralPath $dstExe).Length / 1MB))

    $srcData = Join-Path $AppDir 'data'
    $dstData = Join-Path $pkgApp 'data'
    if (-not (Test-Path -LiteralPath $srcData)) { Fail "未找到数据目录：$srcData" }
    Ensure-Dir $dstData
    # /MIR 镜像 data 目录（attendance.db、photos 等），排除运行日志
    & robocopy.exe $srcData $dstData /MIR /XF server.log launcher.log /NFL /NDL /NJH /NJS /NP /R:2 /W:1 | Out-Null
    $rcCode = $LASTEXITCODE
    if ($rcCode -ge 8) { Fail "复制 data 目录失败（robocopy 退出码 $rcCode）" }
    $db = Join-Path $dstData 'attendance.db'
    if (-not (Test-Path -LiteralPath $db)) { Fail "复制后未找到 attendance.db：$db" }
    Write-Ok ("已同步 data 目录到 {0}（attendance.db {1:N0} 字节）" -f $dstData, ((Get-Item -LiteralPath $db).Length))
}

function Copy-CompreFaceConfig {
    $pkgComp = Join-Path $script:PkgRoot 'compreface'
    Ensure-Dir $pkgComp
    foreach ($name in @('docker-compose.yml', '.env')) {
        $src = Join-Path $CompreFaceDir $name
        if (-not (Test-Path -LiteralPath $src)) { Fail "未找到 CompreFace 配置文件：$src" }
        Copy-Item -LiteralPath $src -Destination (Join-Path $pkgComp $name) -Force
    }
    Write-Ok "已同步 docker-compose.yml 与 .env 到 compreface\"
}

function Export-DbDump {
    param([string]$OutFile)
    $dir = Split-Path -Parent $OutFile
    Ensure-Dir $dir
    $tmp = $OutFile + '.tmp'
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }

    # 直接捕获 stdout 原始字节写入文件，避免 PowerShell 文本重定向改变编码
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'docker'
    $psi.Arguments = 'exec compreface-postgres-db pg_dump -U postgres -d frs'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $fs = [System.IO.File]::Open($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
    try {
        $p.StandardOutput.BaseStream.CopyTo($fs)
    } finally {
        $fs.Dispose()
    }
    $p.WaitForExit()
    $err = $errTask.Result
    if ($p.ExitCode -ne 0) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Fail ("pg_dump 失败（退出码 {0}）：{1}" -f $p.ExitCode, $err.Trim())
    }
    $len = (Get-Item -LiteralPath $tmp).Length
    if ($len -le 0) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Fail "pg_dump 输出为空：$tmp"
    }
    # 校验导出完整（纯文本 SQL 末尾应含完成标记）
    $tail = ''
    $fst = [System.IO.File]::OpenRead($tmp)
    try {
        $n = [int][Math]::Min(4096, $len)
        $buf = New-Object byte[] $n
        [void]$fst.Seek(-$n, [System.IO.SeekOrigin]::End)
        $read = $fst.Read($buf, 0, $n)
        $tail = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
    } finally {
        $fst.Dispose()
    }
    if ($tail -notmatch 'PostgreSQL database dump complete') {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Fail "pg_dump 输出不完整（缺少 PostgreSQL database dump complete 标记）"
    }
    if ($err.Trim().Length -gt 0) { Write-Info ("pg_dump stderr: " + $err.Trim()) }
    Move-Item -LiteralPath $tmp -Destination $OutFile -Force
    Write-Ok ("frs.sql 已更新：{0}（{1:N0} 字节）" -f $OutFile, $len)
}

function Find-Gzip {
    $cands = @(
        'C:\Program Files\Git\usr\bin\gzip.exe',
        'C:\Program Files\Git\mingw64\usr\bin\gzip.exe',
        'C:\Program Files (x86)\Git\usr\bin\gzip.exe'
    )
    foreach ($c in $cands) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    $g = Get-Command gzip.exe -ErrorAction SilentlyContinue
    if ($g) { return $g.Source }
    return $null
}

function Export-ImagesArchive {
    $imgDir = Join-Path $script:PkgRoot 'compreface\images'
    Ensure-Dir $imgDir
    $tarName = 'compreface-images.tar'
    $gzName  = 'compreface-images.tar.gz'
    $tarPath = Join-Path $imgDir $tarName
    $gzPath  = Join-Path $imgDir $gzName
    Remove-Item -LiteralPath $tarPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $gzPath -Force -ErrorAction SilentlyContinue

    $argList = 'save -o ' + $tarName + ' ' + ($ImagesList -join ' ')
    Write-Info "docker save 导出 5 个镜像（未压缩约 2-8GB，可能耗时数分钟）..."
    $r = Invoke-ProcessCapture -FileName 'docker' -Arguments $argList -WorkingDirectory $imgDir
    if ($r.ExitCode -ne 0) { Fail ("docker save 失败（退出码 {0}）：{1}" -f $r.ExitCode, $r.StdErr.Trim()) }
    if (-not (Test-Path -LiteralPath $tarPath)) { Fail "docker save 未生成 tar 文件：$tarPath" }
    $tarSize = (Get-Item -LiteralPath $tarPath).Length
    if ($tarSize -le 0) { Fail "docker save 生成的 tar 为空" }
    Write-Ok ("docker save 完成（{0:N0} 字节）" -f $tarSize)

    $gzipExe = Find-Gzip
    if ($gzipExe) {
        Write-Info "gzip -1 压缩中（$gzipExe）..."
        $gr = Invoke-ProcessCapture -FileName $gzipExe -Arguments ("-1 -f " + $tarName) -WorkingDirectory $imgDir
        if ($gr.ExitCode -ne 0) { Fail ("gzip 压缩失败（退出码 {0}）：{1}" -f $gr.ExitCode, $gr.StdErr.Trim()) }
        if (-not (Test-Path -LiteralPath $gzPath)) { Fail "gzip 未生成 $gzName" }
        Remove-Item -LiteralPath $tarPath -Force -ErrorAction SilentlyContinue
    } else {
        Write-Info "未找到 gzip.exe，改用 .NET GZipStream（Fastest，等价 gzip -1）..."
        $tmpGz = $gzPath + '.tmp'
        Remove-Item -LiteralPath $tmpGz -Force -ErrorAction SilentlyContinue
        $in = [System.IO.File]::OpenRead($tarPath)
        try {
            $out = [System.IO.File]::Open($tmpGz, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
            try {
                $gz = New-Object System.IO.Compression.GZipStream($out, [System.IO.Compression.CompressionLevel]::Fastest)
                try { $in.CopyTo($gz) } finally { $gz.Dispose() }
            } finally { $out.Dispose() }
        } finally { $in.Dispose() }
        Move-Item -LiteralPath $tmpGz -Destination $gzPath -Force
        Remove-Item -LiteralPath $tarPath -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $tarPath) { Remove-Item -LiteralPath $tarPath -Force -ErrorAction SilentlyContinue }
    $gzSize = (Get-Item -LiteralPath $gzPath).Length
    Write-Ok ("镜像归档已更新：{0}（{1:N2} MB）" -f $gzPath, ($gzSize / 1MB))
}

function Copy-ScriptToSourcePack {
    $dstDir = Join-Path $script:PkgRoot 'source\pack'
    Ensure-Dir $dstDir
    foreach ($n in @('update-package.ps1', '更新部署包.bat')) {
        $src = Join-Path $PSScriptRoot $n
        if (-not (Test-Path -LiteralPath $src)) { Write-Info "源目录没有 $n，跳过"; continue }
        $dst = Join-Path $dstDir $n
        $same = $false
        try { $same = ([System.IO.Path]::GetFullPath($src).ToLowerInvariant() -eq [System.IO.Path]::GetFullPath($dst).ToLowerInvariant()) } catch { }
        if ($same) { Write-Info "$n 已在 source\pack 中（当前即从此处运行），跳过复制"; continue }
        Copy-Item -LiteralPath $src -Destination $dst -Force
        Write-Ok "已复制 $n 到 $dstDir"
    }
}

function Main {
    $script:PkgRoot = Resolve-PackageRoot
    Write-Host "刷新部署包：$($script:PkgRoot)" -ForegroundColor White
    Write-Info ("时间：{0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    if (-not (Test-Path -LiteralPath $script:PkgRoot)) { Fail "部署包目录不存在：$($script:PkgRoot)" }
    if (-not (Test-Path -LiteralPath (Join-Path $script:PkgRoot 'compreface'))) { Fail "部署包缺少 compreface 目录：$($script:PkgRoot)" }
    Ensure-Dir (Join-Path $script:PkgRoot 'app')
    Ensure-Dir (Join-Path $script:PkgRoot 'compreface\db')
    Ensure-Dir (Join-Path $script:PkgRoot 'compreface\images')

    $exePath = Join-Path $AppDir ('dist\' + $ExeName)

    Write-Step '1/6 重建桌面 exe'
    if ($SkipBuild) {
        Write-Info '已指定 -SkipBuild，跳过构建'
        if (-not (Test-Path -LiteralPath $exePath)) { Fail "跳过构建但未找到 exe：$exePath" }
    } else {
        if (-not (Test-Path -LiteralPath $AppDir)) { Fail "未找到项目目录：$AppDir" }
        $exePath = Build-Exe
    }

    Write-Step '2/6 复制 exe 与 data 到包内 app\'
    Copy-AppFiles -ExeSource $exePath

    Write-Step '3/6 同步 CompreFace 配置'
    Copy-CompreFaceConfig

    Write-Step '4/6 导出 CompreFace 数据库 frs'
    if ($SkipDump) {
        Write-Info '已指定 -SkipDump，跳过 pg_dump'
    } else {
        Ensure-Docker
        Export-DbDump -OutFile (Join-Path $script:PkgRoot 'compreface\db\frs.sql')
    }

    Write-Step '5/6 镜像归档'
    if ($Images) {
        Ensure-Docker
        Export-ImagesArchive
    } else {
        $gz = Join-Path $script:PkgRoot 'compreface\images\compreface-images.tar.gz'
        if (Test-Path -LiteralPath $gz) {
            Write-Info ("默认跳过镜像导出（加 -Images 可重新导出）。现有归档：{0}（{1:N2} MB）" -f $gz, ((Get-Item -LiteralPath $gz).Length / 1MB))
        } else {
            Write-Info '默认跳过镜像导出，但包内尚无镜像归档；如需生成请加 -Images 重新运行。'
        }
    }

    Write-Step '6/6 同步更新脚本到包内 source\pack\'
    Copy-ScriptToSourcePack

    Write-Host ""
    Write-Host "更新完成：$($script:PkgRoot)" -ForegroundColor Green
}

try {
    Main
} catch {
    Write-Host ""
    Write-Host ("[错误] " + $_.Exception.Message) -ForegroundColor Red
    exit 1
}
exit 0

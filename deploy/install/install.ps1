#Requires -Version 5.1
<#
.SYNOPSIS
    人脸考勤系统 一键安装脚本（Windows 10/11 64 位，PowerShell 5.1 兼容）

.DESCRIPTION
    由「一键安装.bat」提权后调用，完成以下工作：
      1. 把安装包内 app / compreface / install 文件复制到 C:\kaoqin\（重启或拔掉 U 盘后仍可续装）
      2. 检查并启用 WSL2 与虚拟机平台，检查并静默安装 Docker Desktop
      3. 导入 CompreFace 镜像，部署 CompreFace 的 5 个容器（首次安装、部署包 frs.sql 变化或指定 -ResetCompreFace 时恢复人脸数据库；重复运行同一部署包时保留现有已录入人脸）
      4. 部署考勤程序到 C:\kaoqin\app，创建公共桌面与开始菜单快捷方式
      5. 写入 C:\kaoqin\install-state.json 与日志 C:\kaoqin\install.log
    脚本幂等，可重复运行；已完成的步骤会自动跳过；重复运行同一部署包时会保留已录入的 CompreFace 人脸库。

.PARAMETER CheckOnly
    只检测并打印当前环境状态，不修改系统、不写任何文件、不需要管理员权限。

.PARAMETER Resume
    重启/重新登录后续装模式（由 RunOnce 调用），从 C:\kaoqin\install-state.json 读取原安装包路径。

.PARAMETER SkipLaunch
    安装完成后不自动启动考勤程序（便于测试）。

.PARAMETER ResetCompreFace
    强制清空 CompreFace 的 frs 数据库 public schema 并从包内 compreface\db\frs.sql 重新恢复（会丢失安装后新录入的人脸，仅用于重置/恢复人脸库）。

.PARAMETER LoginUser
    原始登录用户名（提权前由 一键安装.bat 传入），用于加入 docker-users 组。

.PARAMETER NoPopup
    不弹出任何提示框，仅输出到控制台与日志（便于自动化测试）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File install\install.ps1 -CheckOnly

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File install\install.ps1 -Resume
#>
[CmdletBinding()]
param(
    [switch]$CheckOnly,
    [switch]$Resume,
    [switch]$SkipLaunch,
    [switch]$ResetCompreFace,
    [string]$LoginUser = '',
    [switch]$NoPopup
)

$ErrorActionPreference = 'Stop'

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }

# 规范化登录用户名（去掉批处理/命令行可能残留的首尾引号、反斜杠与空白）
function Normalize-UserName {
    param([string]$Name)
    if (-not $Name) { return '' }
    return ($Name.Trim() -replace '^[\\"\s]+|[\\"\s]+$', '')
}

# ---------------------------------------------------------------------------
# 全局变量
# ---------------------------------------------------------------------------
$script:InstallDir        = 'C:\kaoqin'
$script:AppDir            = Join-Path $script:InstallDir 'app'
$script:CompreFaceDir     = Join-Path $script:InstallDir 'compreface'
$script:InstallScriptsDir = Join-Path $script:InstallDir 'install'
$script:LogPath           = Join-Path $script:InstallDir 'install.log'
$script:StatePath         = Join-Path $script:InstallDir 'install-state.json'
$script:AppExeName        = '人脸考勤系统.exe'
$script:AppTitle          = '人脸考勤系统'
$script:ShortcutName      = '人脸考勤系统.lnk'
$script:PackageVersion    = '1.0.0'
$script:ScriptVersion     = '1.0.0'
$script:RunOnceName       = 'KaoqinAttendanceInstallResume'
$script:RunOnceKey        = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'
$script:DockerDesktopExe  = 'C:\Program Files\Docker\Docker\Docker Desktop.exe'
$script:ImageNames        = @(
    'exadel/compreface-postgres-db:1.2.0',
    'exadel/compreface-admin:1.2.0',
    'exadel/compreface-api:1.2.0',
    'exadel/compreface-fe:1.2.0',
    'exadel/compreface-core:1.2.0'
)
$script:RequiredRelFiles  = @(
    'install\install.ps1',
    'install\Docker Desktop Installer.exe',
    'install\wsl.3.0.5.0.x64.msi',
    'app\人脸考勤系统.exe',
    'app\data\attendance.db',
    'compreface\docker-compose.yml',
    'compreface\.env',
    'compreface\db\frs.sql',
    'compreface\images\compreface-images.tar.gz'
)

$script:IsAdmin               = $false
$script:NoPopup               = [bool]$NoPopup
$script:SkipLaunchEffective   = [bool]$SkipLaunch
$LoginUser                    = Normalize-UserName $LoginUser
$script:LoginUser             = $LoginUser
$script:LogEnabled            = $false
$script:CurrentStep           = '初始化'
$script:State                 = $null
$script:PackageRoot           = ''
$script:Warnings              = @()
$script:InstallMutex          = $null

# ===========================================================================
# 基础工具函数
# ===========================================================================

function Test-IsAdmin {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Format-YesNo {
    param([bool]$Value)
    if ($Value) { return '是' }
    return '否'
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return ("$Bytes B")
}

function Format-OneLine {
    param([string]$Text, [int]$MaxLen = 400)
    if (-not $Text) { return '' }
    $t = $Text.Trim()
    $t = $t -replace "`r`n", ' | '
    $t = $t -replace "`n", ' | '
    $t = $t -replace "`r", ' | '
    $t = $t -replace '\s+', ' '
    if ($t.Length -gt $MaxLen) { $t = $t.Substring(0, $MaxLen) + '...' }
    return $t
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'STEP', 'OK')][string]$Level = 'INFO'
    )
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$ts] [$Level] $Message"
    if ($script:LogEnabled) {
        try {
            [System.IO.File]::AppendAllText($script:LogPath, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        } catch {
            Write-Host ("[WARN] 无法写入日志文件 {0}：{1}" -f $script:LogPath, $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    $color = 'Gray'
    switch ($Level) {
        'ERROR' { $color = 'Red' }
        'WARN'  { $color = 'Yellow' }
        'STEP'  { $color = 'Cyan' }
        'OK'    { $color = 'Green' }
    }
    Write-Host $line -ForegroundColor $color
}

function Write-ReportLine {
    param(
        [ValidateSet('OK', 'WARN', 'FAIL', 'INFO')][string]$Tag,
        [Parameter(Mandatory = $true)][string]$Text
    )
    $color = 'Gray'
    $label = '[--]'
    switch ($Tag) {
        'OK'   { $color = 'Green';  $label = '[OK]' }
        'WARN' { $color = 'Yellow'; $label = '[WARN]' }
        'FAIL' { $color = 'Red';    $label = '[FAIL]' }
        'INFO' { $color = 'DarkGray'; $label = '[--]' }
    }
    Write-Host ("  {0} {1}" -f $label, $Text) -ForegroundColor $color
}

function Show-MessageBox {
    param(
        [Parameter(Mandatory = $true)][string]$Text,
        [string]$Title = $script:AppTitle,
        [ValidateSet('Info', 'Warning', 'Error')][string]$Icon = 'Info'
    )
    if ($script:NoPopup) {
        Write-Host ("[弹窗已跳过/{0}] {1}" -f $Icon, (Format-OneLine $Text 400)) -ForegroundColor DarkGray
        return
    }
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $ico = [System.Windows.Forms.MessageBoxIcon]::Information
        if ($Icon -eq 'Warning') { $ico = [System.Windows.Forms.MessageBoxIcon]::Warning }
        elseif ($Icon -eq 'Error') { $ico = [System.Windows.Forms.MessageBoxIcon]::Error }
        [void][System.Windows.Forms.MessageBox]::Show($Text, $Title, [System.Windows.Forms.MessageBoxButtons]::OK, $ico)
    } catch {
        try {
            $ws = New-Object -ComObject WScript.Shell
            $flag = 0x40
            if ($Icon -eq 'Warning') { $flag = 0x30 }
            elseif ($Icon -eq 'Error') { $flag = 0x10 }
            [void]$ws.Popup($Text, 0, $Title, $flag)
        } catch { }
    }
}

# 把单个参数按 Windows 命令行规则加引号
function ConvertTo-QuotedArgument {
    param([string]$Arg)
    if ($null -eq $Arg) { return '""' }
    if ($Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append([char]'"')
    $bs = 0
    foreach ($ch in $Arg.ToCharArray()) {
        if ($ch -eq [char]'\') {
            $bs++
            continue
        }
        if ($ch -eq [char]'"') {
            if ($bs -gt 0) { [void]$sb.Append([char]'\', ($bs * 2 + 1)) } else { [void]$sb.Append([char]'\') }
            [void]$sb.Append([char]'"')
            $bs = 0
            continue
        }
        if ($bs -gt 0) {
            [void]$sb.Append([char]'\', $bs)
            $bs = 0
        }
        [void]$sb.Append($ch)
    }
    if ($bs -gt 0) { [void]$sb.Append([char]'\', ($bs * 2)) }
    [void]$sb.Append([char]'"')
    return $sb.ToString()
}

# 运行外部命令并捕获输出（支持超时与编码）
function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutSec = 60,
        [string]$WorkingDirectory = '',
        [ValidateSet('UTF8', 'Unicode', 'Default')][string]$Encoding = 'UTF8'
    )
    $result = [pscustomobject]@{
        ExitCode = -1
        StdOut   = ''
        StdErr   = ''
        TimedOut = $false
        Error    = ''
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    if ($Encoding -eq 'Unicode') { $enc = [System.Text.Encoding]::Unicode }
    elseif ($Encoding -eq 'Default') { $enc = [System.Text.Encoding]::Default }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (($Arguments | ForEach-Object { ConvertTo-QuotedArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = $enc
    $psi.StandardErrorEncoding = $enc
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }

    $proc = $null
    try {
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            $result.TimedOut = $true
            $result.ExitCode = -2
            $result.Error = "命令执行超时（${TimeoutSec} 秒）：$FilePath"
            try { $proc.Kill() } catch { }
            [void]$outTask.Wait(1500)
            [void]$errTask.Wait(1500)
        } else {
            $result.ExitCode = $proc.ExitCode
            [void]$outTask.Wait(3000)
            [void]$errTask.Wait(3000)
        }
        if ($outTask.IsCompleted) { $result.StdOut = [string]$outTask.Result }
        if ($errTask.IsCompleted) { $result.StdErr = [string]$errTask.Result }
    } catch {
        $result.ExitCode = -1
        $result.Error = $_.Exception.Message
    } finally {
        if ($proc) { try { $proc.Dispose() } catch { } }
    }
    return $result
}

function Test-HttpReachable {
    param([string]$Url, [int]$TimeoutMs = 5000)
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.Proxy = $null
        $req.AllowAutoRedirect = $false
        $req.KeepAlive = $false
        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        $resp.Close()
        return ($code -ge 200 -and $code -lt 500)
    } catch [System.Net.WebException] {
        try {
            $resp = $_.Exception.Response
            if ($resp) {
                $code = [int]$resp.StatusCode
                $resp.Close()
                return ($code -ge 200 -and $code -lt 500)
            }
        } catch { }
        return $false
    } catch {
        return $false
    }
}

function Get-UserRoamingAppData {
    param([string]$UserName)
    $UserName = Normalize-UserName $UserName
    if ($UserName) {
        try {
            $profiles = Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop
            foreach ($p in $profiles) {
                if (-not $p.LocalPath) { continue }
                $leaf = Split-Path -Path $p.LocalPath -Leaf
                if ($leaf -ieq $UserName) {
                    $cand = Join-Path $p.LocalPath 'AppData\Roaming'
                    if (Test-Path -LiteralPath $cand) { return $cand }
                }
            }
        } catch { }
    }
    return $env:APPDATA
}

# ===========================================================================
# 环境检测函数
# ===========================================================================

function Get-EnvReport {
    $r = [ordered]@{
        OsCaption                   = ''
        OsVersion                   = ''
        OsBuild                     = ''
        OsBuildNum                  = 0
        OsArch                      = ''
        OsSupported                 = $false
        OsWarn                      = ''
        OsError                     = ''
        Is64Bit                     = [Environment]::Is64BitOperatingSystem
        CpuName                     = ''
        VirtualizationFirmwareEnabled = $false
        HypervisorPresent           = $false
        VmmExtensions               = $false
        Slat                        = $false
        VirtualizationOk            = $false
        CpuError                    = ''
    }
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $r.OsCaption = [string]$os.Caption
        $r.OsVersion = [string]$os.Version
        $r.OsBuild = [string]$os.BuildNumber
        $r.OsArch = [string]$os.OSArchitecture
        $buildNum = 0
        if ([int]::TryParse([string]$os.BuildNumber, [ref]$buildNum)) {
            $r.OsBuildNum = $buildNum
            if ($buildNum -ge 19041) { $r.OsSupported = $true }
            if ($buildNum -ge 19041 -and $buildNum -lt 19044) {
                $r.OsWarn = "系统 Build $buildNum 偏旧，Docker Desktop 官方要求 Windows 10 22H2（Build 19045）或 Windows 11，如安装失败请先升级系统"
            }
        }
    } catch {
        $r.OsError = $_.Exception.Message
    }
    try {
        $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $r.CpuName = ([string]$cpu.Name).Trim()
        $r.VirtualizationFirmwareEnabled = [bool]$cpu.VirtualizationFirmwareEnabled
        $r.VmmExtensions = [bool]$cpu.VMMonitorModeExtensions
        $r.Slat = [bool]$cpu.SecondLevelAddressTranslationExtensions
        $r.HypervisorPresent = [bool]$cs.HypervisorPresent
        $r.VirtualizationOk = ($r.HypervisorPresent -or $r.VirtualizationFirmwareEnabled)
    } catch {
        $r.CpuError = $_.Exception.Message
    }
    return $r
}

function Get-WslInfo {
    $info = [ordered]@{
        VersionAvailable = $false
        StatusAvailable  = $false
        Version          = ''
        Detail           = ''
    }
    $wsl = Join-Path $env:SystemRoot 'System32\wsl.exe'
    if (-not (Test-Path -LiteralPath $wsl)) {
        $info.Detail = "未找到 $wsl"
        return $info
    }
    $r1 = Invoke-Native -FilePath $wsl -Arguments @('--version') -TimeoutSec 20 -Encoding 'Unicode'
    $txt = (($r1.StdOut + "`n" + $r1.StdErr) -replace [char]0, '').Trim()
    if ($r1.ExitCode -eq 0 -and $txt -match '(\d+\.\d+\.\d+(?:\.\d+)?)') {
        $info.VersionAvailable = $true
        $info.Version = $Matches[1]
    } else {
        $r1b = Invoke-Native -FilePath $wsl -Arguments @('--version') -TimeoutSec 20 -Encoding 'UTF8'
        $txt2 = (($r1b.StdOut + "`n" + $r1b.StdErr) -replace [char]0, '').Trim()
        if ($r1b.ExitCode -eq 0 -and $txt2 -match '(\d+\.\d+\.\d+(?:\.\d+)?)') {
            $info.VersionAvailable = $true
            $info.Version = $Matches[1]
        } else {
            $info.Detail = Format-OneLine ($r1.StdOut + ' ' + $r1.StdErr) 200
        }
    }
    $r2 = Invoke-Native -FilePath $wsl -Arguments @('--status') -TimeoutSec 20 -Encoding 'Unicode'
    if ($r2.ExitCode -eq 0) { $info.StatusAvailable = $true }
    return $info
}

function Get-FeatureStates {
    $res = [ordered]@{
        Available = $false
        Wsl       = ''
        Vmp       = ''
        Error     = ''
    }
    try {
        $f1 = Get-WindowsOptionalFeature -Online -FeatureName 'Microsoft-Windows-Subsystem-Linux' -ErrorAction Stop
        $f2 = Get-WindowsOptionalFeature -Online -FeatureName 'VirtualMachinePlatform' -ErrorAction Stop
        $res.Available = $true
        $res.Wsl = [string]$f1.State
        $res.Vmp = [string]$f2.State
    } catch {
        $res.Error = $_.Exception.Message
    }
    return $res
}

function Find-DockerExe {
    $candidates = @(
        'C:\Program Files\Docker\Docker\resources\bin\docker.exe',
        'C:\ProgramData\DockerDesktop\version-bin\docker.exe'
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    $cmd = Get-Command docker.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    $cmd2 = Get-Command docker -ErrorAction SilentlyContinue
    if ($cmd2 -and $cmd2.Source) { return $cmd2.Source }
    return ''
}

function Get-DockerDaemonStatus {
    param([string]$DockerExe, [int]$TimeoutSec = 15)
    if (-not $DockerExe) {
        return [pscustomobject]@{ Ok = $false; Output = '未找到 docker 命令'; ExitCode = -1 }
    }
    $r = Invoke-Native -FilePath $DockerExe -Arguments @('info', '--format', '{{.ServerVersion}}') -TimeoutSec $TimeoutSec
    $ok = ($r.ExitCode -eq 0 -and $r.StdOut.Trim().Length -gt 0)
    $out = ($r.StdOut + ' ' + $r.StdErr).Trim()
    if ($r.Error) { $out = ($out + ' ' + $r.Error).Trim() }
    return [pscustomobject]@{ Ok = $ok; Output = $out; ExitCode = $r.ExitCode }
}

function Test-DockerUsersGroupExists {
    try {
        $g = Get-LocalGroup -Name 'docker-users' -ErrorAction Stop
        return ($null -ne $g)
    } catch {
        return $false
    }
}

function Test-UserInDockerUsers {
    param([string]$UserName)
    $UserName = Normalize-UserName $UserName
    if (-not $UserName) { return $false }
    try {
        $members = Get-LocalGroupMember -Group 'docker-users' -ErrorAction Stop
        foreach ($m in $members) {
            $n = [string]$m.Name
            if ($n -ieq $UserName) { return $true }
            $leaf = $n.Split('\')[-1]
            if ($leaf -ieq $UserName) { return $true }
        }
        return $false
    } catch {
        return $false
    }
}

function Get-DockerAutoStartSetting {
    param([string]$UserName)
    $roaming = Get-UserRoamingAppData -UserName $UserName
    $path = Join-Path $roaming 'Docker\settings-store.json'
    $res = [ordered]@{ Path = $path; Exists = $false; Value = $null; Error = '' }
    if (-not (Test-Path -LiteralPath $path)) { return $res }
    $res.Exists = $true
    try {
        $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
        $obj = $raw | ConvertFrom-Json
        if ($obj.PSObject.Properties.Name -contains 'AutoStart') {
            $res.Value = [bool]$obj.AutoStart
        }
    } catch {
        $res.Error = $_.Exception.Message
    }
    return $res
}

function Get-PackageMissing {
    param([string]$Root)
    $missing = @()
    if (-not $Root) { return $script:RequiredRelFiles }
    foreach ($rel in $script:RequiredRelFiles) {
        $p = Join-Path $Root $rel
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $missing += $rel }
    }
    return $missing
}

function Get-InstallMissing {
    $missing = @()
    foreach ($rel in $script:RequiredRelFiles) {
        $p = Join-Path $script:InstallDir $rel
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $missing += $rel }
    }
    return $missing
}

function Read-State {
    if (-not (Test-Path -LiteralPath $script:StatePath)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($script:StatePath, [System.Text.Encoding]::UTF8)
        if (-not $raw.Trim()) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Save-State {
    if (-not $script:State) { return }
    try {
        $script:State.updatedAt = (Get-Date).ToString('o')
        $json = $script:State | ConvertTo-Json -Depth 6
        [System.IO.File]::WriteAllText($script:StatePath, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Log ("写入安装状态文件失败：{0}" -f $_.Exception.Message) 'WARN'
    }
}

# ===========================================================================
# -CheckOnly 环境检测报告（只读）
# ===========================================================================

function Show-CheckReport {
    $pkg = Split-Path -Parent $PSScriptRoot
    $isAdmin = Test-IsAdmin
    $curUser = [Environment]::UserName
    $sep = '=' * 66
    $blockers = @()
    $notes = @()

    Write-Host ''
    Write-Host $sep -ForegroundColor Cyan
    Write-Host ' 人脸考勤系统 · 安装环境检测（-CheckOnly 只读模式）' -ForegroundColor Cyan
    Write-Host $sep -ForegroundColor Cyan
    Write-Host (" 检测时间：{0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    Write-Host (" 计算机名：{0}    当前用户：{1}    管理员权限：{2}" -f $env:COMPUTERNAME, $curUser, (Format-YesNo $isAdmin))
    Write-Host (" 部署包路径：{0}" -f $pkg)
    Write-Host ''

    # ---- 1. 操作系统与虚拟化 ----
    Write-Host '【1. 操作系统与 CPU 虚拟化】' -ForegroundColor White
    $envInfo = Get-EnvReport
    if ($envInfo.OsCaption) {
        if ($envInfo.OsSupported) {
            Write-ReportLine 'OK' ("操作系统：{0}（版本 {1}，Build {2}，{3}）" -f $envInfo.OsCaption, $envInfo.OsVersion, $envInfo.OsBuild, $envInfo.OsArch)
        } else {
            Write-ReportLine 'FAIL' ("操作系统不受支持：{0}（版本 {1}，Build {2}）。需要 64 位 Windows 10 2004（Build 19041）及以上或 Windows 11" -f $envInfo.OsCaption, $envInfo.OsVersion, $envInfo.OsBuild)
            $blockers += '操作系统版本过低'
        }
    } else {
        Write-ReportLine 'WARN' ("无法获取操作系统信息：{0}" -f $envInfo.OsError)
    }
    if ($envInfo.Is64Bit) {
        Write-ReportLine 'OK' '64 位系统：是'
    } else {
        Write-ReportLine 'FAIL' '64 位系统：否（必须使用 64 位 Windows）'
        $blockers += '非 64 位系统'
    }
    if ($envInfo.CpuName) {
        Write-ReportLine 'INFO' ("CPU：{0}" -f $envInfo.CpuName)
        $virtDetail = "VirtualizationFirmwareEnabled={0}，HypervisorPresent={1}" -f $envInfo.VirtualizationFirmwareEnabled, $envInfo.HypervisorPresent
        if ($envInfo.VirtualizationOk) {
            if ($envInfo.HypervisorPresent) {
                Write-ReportLine 'OK' ("CPU 虚拟化：已可用（{0}；Hypervisor 已运行）" -f $virtDetail)
            } else {
                Write-ReportLine 'OK' ("CPU 虚拟化：已开启（{0}）" -f $virtDetail)
            }
        } else {
            Write-ReportLine 'FAIL' ("CPU 虚拟化：未开启（{0}）" -f $virtDetail)
            Write-ReportLine 'FAIL' '请在开机时进入 BIOS/UEFI，开启 Intel VT-x 或 AMD-V（SVM）虚拟化选项，保存后重新运行安装程序'
            $blockers += 'BIOS 未开启 CPU 虚拟化（VT-x/AMD-V）'
        }
    } else {
        Write-ReportLine 'WARN' ("无法获取 CPU 虚拟化信息：{0}" -f $envInfo.CpuError)
    }
    if ($envInfo.OsWarn) {
        Write-ReportLine 'WARN' $envInfo.OsWarn
        $notes += $envInfo.OsWarn
    }
    Write-Host ''

    # ---- 2. WSL ----
    Write-Host '【2. WSL（Windows Subsystem for Linux）】' -ForegroundColor White
    $wslInfo = Get-WslInfo
    if ($wslInfo.VersionAvailable) {
        Write-ReportLine 'OK' ("wsl --version：可用（WSL 版本 {0}）" -f $wslInfo.Version)
    } else {
        Write-ReportLine 'WARN' 'wsl --version：不可用（安装时将启用 WSL 功能并静默安装 wsl.3.0.5.0.x64.msi）'
        $notes += 'WSL 需要安装'
    }
    if ($wslInfo.StatusAvailable) {
        Write-ReportLine 'OK' 'wsl --status：可用'
    } else {
        Write-ReportLine 'WARN' 'wsl --status：不可用'
    }
    $features = Get-FeatureStates
    if ($features.Available) {
        if ($features.Wsl -eq 'Enabled') {
            Write-ReportLine 'OK' ("Windows 功能 Microsoft-Windows-Subsystem-Linux：{0}" -f $features.Wsl)
        } else {
            Write-ReportLine 'WARN' ("Windows 功能 Microsoft-Windows-Subsystem-Linux：{0}（安装时将用 dism 启用）" -f $features.Wsl)
            $notes += 'WSL 功能需要启用'
        }
        if ($features.Vmp -eq 'Enabled') {
            Write-ReportLine 'OK' ("Windows 功能 VirtualMachinePlatform：{0}" -f $features.Vmp)
        } else {
            Write-ReportLine 'WARN' ("Windows 功能 VirtualMachinePlatform：{0}（安装时将用 dism 启用）" -f $features.Vmp)
            $notes += '虚拟机平台功能需要启用'
        }
    } else {
        Write-ReportLine 'INFO' ("Windows 可选功能状态：需要管理员权限才能查询（{0}）" -f (Format-OneLine $features.Error 120))
    }
    Write-Host ''

    # ---- 3. Docker Desktop ----
    Write-Host '【3. Docker Desktop】' -ForegroundColor White
    if (Test-Path -LiteralPath $script:DockerDesktopExe) {
        Write-ReportLine 'OK' ("Docker Desktop 程序：{0}" -f $script:DockerDesktopExe)
    } else {
        Write-ReportLine 'WARN' ("Docker Desktop 程序：未安装（{0} 不存在；安装时将静默安装）" -f $script:DockerDesktopExe)
        $notes += 'Docker Desktop 需要安装'
    }
    $dockerExe = Find-DockerExe
    if ($dockerExe) {
        Write-ReportLine 'OK' ("docker 命令：{0}" -f $dockerExe)
    } else {
        Write-ReportLine 'WARN' 'docker 命令：未找到（安装 Docker Desktop 后可用）'
    }
    $daemonOk = $false
    if ($dockerExe) {
        $ds = Get-DockerDaemonStatus -DockerExe $dockerExe -TimeoutSec 15
        if ($ds.Ok) {
            $daemonOk = $true
            Write-ReportLine 'OK' ("Docker 引擎：运行中（Server {0}）" -f $ds.Output.Trim())
        } else {
            Write-ReportLine 'WARN' ("Docker 引擎：未运行（{0}）" -f (Format-OneLine $ds.Output 160))
            $notes += 'Docker 引擎未运行（安装时会自动启动）'
        }
    } else {
        Write-ReportLine 'INFO' 'Docker 引擎：未安装，无法检测'
    }
    if (Test-DockerUsersGroupExists) {
        Write-ReportLine 'OK' 'docker-users 组：存在'
        if (Test-UserInDockerUsers -UserName $curUser) {
            Write-ReportLine 'OK' ("当前用户 {0}：已加入 docker-users 组" -f $curUser)
        } else {
            Write-ReportLine 'WARN' ("当前用户 {0}：未加入 docker-users 组（安装时会自动加入）" -f $curUser)
            $notes += "当前用户 $curUser 需要加入 docker-users 组"
        }
        if ($LoginUser -and ($LoginUser -ine $curUser)) {
            if (Test-UserInDockerUsers -UserName $LoginUser) {
                Write-ReportLine 'OK' ("登录用户 {0}：已加入 docker-users 组" -f $LoginUser)
            } else {
                Write-ReportLine 'WARN' ("登录用户 {0}：未加入 docker-users 组（安装时会自动加入）" -f $LoginUser)
                $notes += "登录用户 $LoginUser 需要加入 docker-users 组"
            }
        }
    } else {
        Write-ReportLine 'WARN' 'docker-users 组：不存在（安装 Docker Desktop 后创建）'
    }
    $autoUser = $curUser
    if ($LoginUser) { $autoUser = $LoginUser }
    $autoStart = Get-DockerAutoStartSetting -UserName $autoUser
    if (-not $autoStart.Exists) {
        Write-ReportLine 'INFO' ("Docker Desktop 开机自启：配置文件不存在（{0}）" -f $autoStart.Path)
    } elseif ($autoStart.Error) {
        Write-ReportLine 'WARN' ("Docker Desktop 开机自启：配置文件解析失败（{0}）" -f $autoStart.Error)
    } elseif ($autoStart.Value -eq $true) {
        Write-ReportLine 'OK' 'Docker Desktop 开机自启（AutoStart）：已开启'
    } else {
        Write-ReportLine 'WARN' 'Docker Desktop 开机自启（AutoStart）：未开启（安装时会开启）'
        $notes += 'Docker Desktop 开机自启未开启'
    }
    Write-Host ''

    # ---- 4. 部署包完整性 ----
    Write-Host '【4. 部署包完整性】' -ForegroundColor White
    $missing = @(Get-PackageMissing -Root $pkg)
    foreach ($rel in $script:RequiredRelFiles) {
        $p = Join-Path $pkg $rel
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            $len = (Get-Item -LiteralPath $p).Length
            Write-ReportLine 'OK' ("{0}（{1}）" -f $rel, (Format-Size $len))
        } else {
            Write-ReportLine 'FAIL' ("缺少：{0}" -f $rel)
        }
    }
    if ($missing.Count -gt 0) {
        $blockers += ("部署包缺少 {0} 个文件" -f $missing.Count)
    } else {
        Write-ReportLine 'OK' '部署包文件完整'
    }
    Write-Host ''

    # ---- 5. 镜像与服务 ----
    Write-Host '【5. CompreFace 镜像与服务】' -ForegroundColor White
    if ($daemonOk -and $dockerExe) {
        foreach ($img in $script:ImageNames) {
            $r = Invoke-Native -FilePath $dockerExe -Arguments @('image', 'inspect', $img) -TimeoutSec 20
            if ($r.ExitCode -eq 0) {
                Write-ReportLine 'OK' ("镜像已存在：{0}" -f $img)
            } else {
                Write-ReportLine 'WARN' ("镜像未导入：{0}（安装时会 docker load 导入）" -f $img)
                $notes += "镜像 $img 未导入"
            }
        }
        $core = Invoke-Native -FilePath $dockerExe -Arguments @('inspect', '-f', '{{.State.Health.Status}}', 'compreface-core') -TimeoutSec 15
        if ($core.ExitCode -eq 0) {
            $h = $core.StdOut.Trim()
            if ($h -eq 'healthy') {
                Write-ReportLine 'OK' 'compreface-core 健康状态：healthy'
            } else {
                Write-ReportLine 'WARN' ("compreface-core 健康状态：{0}" -f $h)
            }
        } else {
            Write-ReportLine 'INFO' 'compreface-core 容器：未创建'
        }
    } else {
        Write-ReportLine 'INFO' 'Docker 未运行，跳过镜像与容器检测'
    }
    if (Test-HttpReachable -Url 'http://127.0.0.1:8000/') {
        Write-ReportLine 'OK' 'http://127.0.0.1:8000/ 可访问（CompreFace 正在运行）'
    } else {
        Write-ReportLine 'WARN' 'http://127.0.0.1:8000/ 暂不可访问（安装时会启动 CompreFace 并等待就绪）'
        $notes += 'CompreFace 服务未运行'
    }
    if (Test-HttpReachable -Url 'http://127.0.0.1:5050/checkin') {
        Write-ReportLine 'INFO' 'http://127.0.0.1:5050/ 已有考勤系统在运行'
    }
    Write-Host ''

    # ---- 6. 本机安装状态 ----
    Write-Host '【6. 本机安装状态】' -ForegroundColor White
    if (Test-Path -LiteralPath $script:InstallDir) {
        Write-ReportLine 'INFO' ("目标目录已存在：{0}" -f $script:InstallDir)
        $installedExe = Join-Path $script:AppDir $script:AppExeName
        if (Test-Path -LiteralPath $installedExe) {
            Write-ReportLine 'OK' ("已安装考勤程序：{0}" -f $installedExe)
        } else {
            Write-ReportLine 'INFO' '考勤程序尚未部署到 C:\kaoqin\app'
        }
        $state = Read-State
        if ($state) {
            Write-ReportLine 'INFO' ("install-state.json：status={0}，version={1}，installedAt={2}，packagePath={3}" -f $state.status, $state.version, $state.installedAt, $state.packagePath)
            if ($state.status -eq 'pending_reboot' -or $state.status -eq 'pending_relogin') {
                Write-ReportLine 'WARN' '上次安装正在等待重启/重新登录后续装（重新运行安装程序会继续）'
                $notes += '上次安装等待重启后续装'
            }
        } else {
            Write-ReportLine 'INFO' 'install-state.json：不存在'
        }
    } else {
        Write-ReportLine 'INFO' 'C:\kaoqin 尚未创建（全新安装）'
    }
    Write-Host ''

    # ---- 结论 ----
    Write-Host '【检测结论】' -ForegroundColor White
    if ($blockers.Count -eq 0) {
        Write-ReportLine 'OK' '未发现阻塞问题，可以双击「一键安装.bat」进行安装（已完成的步骤会自动跳过）'
    } else {
        foreach ($b in $blockers) { Write-ReportLine 'FAIL' ("阻塞项：{0}" -f $b) }
        Write-ReportLine 'FAIL' '请先解决上述阻塞项，再双击「一键安装.bat」'
    }
    if ($notes.Count -gt 0) {
        Write-Host (" 安装时将自动处理：{0}" -f ($notes -join '；'))
    }
    Write-Host ' 本次检测为只读模式，未修改系统，未写入任何文件。'
    Write-Host $sep -ForegroundColor Cyan
    Write-Host ''
}

# ===========================================================================
# 安装步骤函数
# ===========================================================================

function Enter-InstallMutex {
    try {
        $created = $false
        $m = New-Object System.Threading.Mutex($true, 'Local\KaoqinAttendanceInstall', [ref]$created)
        if (-not $created) {
            try { $m.Dispose() } catch { }
            return $false
        }
        $script:InstallMutex = $m
        return $true
    } catch {
        return $true
    }
}

function Invoke-SelfElevate {
    param([string]$UserToPass)
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argStr = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
    if ($Resume) { $argStr += ' -Resume' }
    if ($SkipLaunch) { $argStr += ' -SkipLaunch' }
    if ($ResetCompreFace) { $argStr += ' -ResetCompreFace' }
    if ($NoPopup) { $argStr += ' -NoPopup' }
    $cleanUser = Normalize-UserName $UserToPass
    if ($cleanUser) { $argStr += (' -LoginUser "{0}"' -f $cleanUser) }
    try {
        Start-Process -FilePath $psExe -ArgumentList $argStr -Verb RunAs | Out-Null
        return $true
    } catch {
        Write-Host ("[ERROR] 请求管理员权限失败：{0}" -f $_.Exception.Message) -ForegroundColor Red
        return $false
    }
}

function Fail-Install {
    param([string]$Message, [int]$ExitCode = 1)
    $msg = $Message
    Write-Log $msg 'ERROR'
    if ($script:State) {
        try {
            $script:State.status = 'failed'
            $script:State.lastError = $msg
            $script:State.lastStep = $script:CurrentStep
            $script:State.updatedAt = (Get-Date).ToString('o')
            Save-State
        } catch { }
    }
    Show-MessageBox -Text ("安装未完成：`r`n$msg`r`n`r`n请查看安装日志：$($script:LogPath)`r`n解决后重新双击「一键安装.bat」即可继续（已完成的步骤会自动跳过）。") -Title $script:AppTitle -Icon 'Error'
    exit $ExitCode
}

function Set-Step {
    param([string]$Name)
    $script:CurrentStep = $Name
    if ($script:State) {
        $script:State.lastStep = $Name
        $script:State.updatedAt = (Get-Date).ToString('o')
        Save-State
    }
    Write-Log ("---------- {0} ----------" -f $Name) 'STEP'
}

function Copy-FileIfNeeded {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Dest,
        [string]$Label = ''
    )
    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) { throw "源文件不存在：$Source" }
    if (-not $Label) { $Label = Split-Path -Path $Source -Leaf }
    $srcItem = Get-Item -LiteralPath $Source
    $needCopy = $true
    if (Test-Path -LiteralPath $Dest -PathType Leaf) {
        $dstItem = Get-Item -LiteralPath $Dest
        if ($dstItem.Length -eq $srcItem.Length -and $dstItem.LastWriteTimeUtc -ge $srcItem.LastWriteTimeUtc.AddSeconds(-2)) {
            $needCopy = $false
        }
    }
    if (-not $needCopy) {
        Write-Log ("已是最新，跳过复制：{0}" -f $Label)
        return $false
    }
    $destDir = Split-Path -Parent $Dest
    if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }
    $sizeText = Format-Size $srcItem.Length
    $t0 = Get-Date
    if ($srcItem.Length -ge 50MB) {
        Write-Log ("正在复制 {0}（{1}），大文件需要一些时间，请耐心等待..." -f $Label, $sizeText)
    } else {
        Write-Log ("正在复制 {0}（{1}）..." -f $Label, $sizeText)
    }
    try {
        [System.IO.File]::Copy($Source, $Dest, $true)
    } catch {
        throw ("复制失败：{0} -> {1}（{2}）" -f $Source, $Dest, $_.Exception.Message)
    }
    $dstItem = Get-Item -LiteralPath $Dest
    if ($dstItem.Length -ne $srcItem.Length) {
        throw ("复制校验失败：{0} 大小与源文件不一致（源 {1} 字节，目标 {2} 字节）" -f $Dest, $srcItem.Length, $dstItem.Length)
    }
    $elapsed = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    Write-Log ("已复制 {0}（{1}，耗时 {2} 秒）" -f $Label, $sizeText, $elapsed) 'OK'
    return $true
}

function Copy-AppData {
    param([string]$SourceDataDir, [string]$DestDataDir)
    if (-not (Test-Path -LiteralPath $SourceDataDir)) {
        Write-Log '部署包中没有 app\data 目录，跳过数据复制' 'WARN'
        return
    }
    $srcFiles = @(Get-ChildItem -LiteralPath $SourceDataDir -Recurse -File -Force | Where-Object { $_.Extension -ne '.log' })
    $copied = 0
    $kept = 0
    foreach ($f in $srcFiles) {
        $rel = $f.FullName.Substring($SourceDataDir.Length).TrimStart('\')
        $dest = Join-Path $DestDataDir $rel
        $copyThis = $false
        if (-not (Test-Path -LiteralPath $dest)) {
            $copyThis = $true
        } else {
            $dstItem = Get-Item -LiteralPath $dest
            if ($dstItem.Length -eq 0 -and $f.Length -gt 0) { $copyThis = $true }
        }
        if (-not $copyThis) {
            $kept++
            continue
        }
        $destDir = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }
        try {
            [System.IO.File]::Copy($f.FullName, $dest, $true)
        } catch {
            throw ("复制考勤数据失败：{0} -> {1}（{2}）" -f $f.FullName, $dest, $_.Exception.Message)
        }
        $copied++
    }
    if ($copied -gt 0) {
        Write-Log ("考勤数据：已复制 {0} 个文件到 {1}（保留已有数据库与照片）" -f $copied, $DestDataDir) 'OK'
    } else {
        Write-Log ("考勤数据：目标已存在，跳过 {0} 个文件（保留现有数据库与照片）" -f $kept) 'OK'
    }
}

function Copy-PackageToInstallDir {
    param([string]$Root)

    # 1) install 目录（安装器 + install.ps1）
    $srcInstall = Join-Path $Root 'install'
    foreach ($f in @(Get-ChildItem -LiteralPath $srcInstall -File -Force)) {
        $dest = Join-Path $script:InstallScriptsDir $f.Name
        # 仅在目标就是当前运行脚本（从 C:\kaoqin\install 重跑续装）或源/目标为同一文件时跳过；
        # 从部署包运行时 $PSCommandPath 是包内 install.ps1，仍必须复制到 C:\kaoqin\install\。
        if ($dest -ieq $f.FullName -or $dest -ieq $PSCommandPath) {
            Write-Log ("跳过复制正在运行的脚本：{0}" -f $f.Name)
            continue
        }
        [void](Copy-FileIfNeeded -Source $f.FullName -Dest $dest -Label ("install\{0}" -f $f.Name))
    }

    # 2) app 顶层文件（exe 等，不含 data）
    $srcApp = Join-Path $Root 'app'
    foreach ($f in @(Get-ChildItem -LiteralPath $srcApp -File -Force)) {
        $dest = Join-Path $script:AppDir $f.Name
        try {
            [void](Copy-FileIfNeeded -Source $f.FullName -Dest $dest -Label ("app\{0}" -f $f.Name))
        } catch {
            if ($f.Extension -ieq '.exe') {
                throw ("无法更新考勤程序（可能正在运行），请先关闭「{0}」窗口后重试：{1}" -f $script:AppTitle, $_.Exception.Message)
            }
            throw
        }
    }

    # 3) app\data（数据库与照片：已有则保留，缺失才复制）
    Copy-AppData -SourceDataDir (Join-Path $srcApp 'data') -DestDataDir (Join-Path $script:AppDir 'data')

    # 4) compreface 目录（compose、.env、db\frs.sql、images\*.tar.gz）
    $srcCf = Join-Path $Root 'compreface'
    foreach ($f in @(Get-ChildItem -LiteralPath $srcCf -Recurse -File -Force)) {
        $rel = $f.FullName.Substring($srcCf.Length).TrimStart('\')
        $dest = Join-Path $script:CompreFaceDir $rel
        [void](Copy-FileIfNeeded -Source $f.FullName -Dest $dest -Label ("compreface\{0}" -f $rel))
    }
}

function Grant-UsersFullControl {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $r1 = Invoke-Native -FilePath 'icacls.exe' -Arguments @($Path, '/grant', '*S-1-5-32-545:(OI)(CI)F') -TimeoutSec 120 -Encoding 'Default'
    if ($r1.ExitCode -ne 0) {
        throw ("icacls 授予所有用户权限失败（退出码 {0}）：{1}" -f $r1.ExitCode, (Format-OneLine ($r1.StdOut + ' ' + $r1.StdErr) 500))
    }
    $r2 = Invoke-Native -FilePath 'icacls.exe' -Arguments @($Path, '/grant', '*S-1-5-32-545:(OI)(CI)F', '/T', '/C', '/Q') -TimeoutSec 900 -Encoding 'Default'
    if ($r2.ExitCode -ne 0) {
        Write-Log ("icacls 递归授权部分文件未成功（退出码 {0}，文件夹级授权已生效）：{1}" -f $r2.ExitCode, (Format-OneLine ($r2.StdOut + ' ' + $r2.StdErr) 500)) 'WARN'
    } else {
        Write-Log ("已授予所有用户完全控制权限：{0}（BUILTIN\Users / *S-1-5-32-545）" -f $Path) 'OK'
    }
}

function Enable-WindowsFeatureDism {
    param([string]$FeatureName)
    Write-Log ("正在启用 Windows 功能：{0}（dism /online /enable-feature）..." -f $FeatureName)
    $r = Invoke-Native -FilePath 'dism.exe' -Arguments @('/online', '/enable-feature', "/featurename:$FeatureName", '/all', '/norestart') -TimeoutSec 900 -Encoding 'Default'
    Write-Log ("dism 启用 {0} 退出码：{1}" -f $FeatureName, $r.ExitCode)
    if ($r.ExitCode -eq 0) { return @{ Ok = $true; Reboot = $false; ExitCode = 0 } }
    if ($r.ExitCode -eq 3010 -or $r.ExitCode -eq 1641) { return @{ Ok = $true; Reboot = $true; ExitCode = $r.ExitCode } }
    Write-Log ("dism 输出：" + (Format-OneLine ($r.StdOut + ' ' + $r.StdErr) 800)) 'ERROR'
    return @{ Ok = $false; Reboot = $false; ExitCode = $r.ExitCode }
}

function Install-WslIfNeeded {
    $result = @{ Reboot = $false }
    $wsl = Join-Path $env:SystemRoot 'System32\wsl.exe'
    $wslInfo = Get-WslInfo
    Write-Log ("WSL 检测：wsl --version 可用={0}（版本 {1}）；wsl --status 可用={2}" -f $wslInfo.VersionAvailable, $wslInfo.Version, $wslInfo.StatusAvailable)
    $features = Get-FeatureStates
    if ($features.Available) {
        Write-Log ("Windows 功能状态：Microsoft-Windows-Subsystem-Linux={0}；VirtualMachinePlatform={1}" -f $features.Wsl, $features.Vmp)
    } else {
        Write-Log ("无法查询 Windows 功能状态：{0}" -f $features.Error) 'WARN'
    }

    $needWslFeature = $true
    $needVmpFeature = $true
    if ($features.Available) {
        $needWslFeature = ($features.Wsl -ne 'Enabled')
        $needVmpFeature = ($features.Vmp -ne 'Enabled')
    } elseif ($wslInfo.VersionAvailable) {
        $needWslFeature = $false
        $needVmpFeature = $false
    }

    if ($needWslFeature) {
        $r = Enable-WindowsFeatureDism -FeatureName 'Microsoft-Windows-Subsystem-Linux'
        if (-not $r.Ok) { throw ("启用 Windows 功能 Microsoft-Windows-Subsystem-Linux 失败（dism 退出码 {0}）" -f $r.ExitCode) }
        if ($r.Reboot) { $result.Reboot = $true }
    } else {
        Write-Log 'Windows 功能 Microsoft-Windows-Subsystem-Linux 已启用，跳过' 'OK'
    }
    if ($needVmpFeature) {
        $r = Enable-WindowsFeatureDism -FeatureName 'VirtualMachinePlatform'
        if (-not $r.Ok) { throw ("启用 Windows 功能 VirtualMachinePlatform 失败（dism 退出码 {0}）" -f $r.ExitCode) }
        if ($r.Reboot) { $result.Reboot = $true }
    } else {
        Write-Log 'Windows 功能 VirtualMachinePlatform 已启用，跳过' 'OK'
    }

    if (-not $wslInfo.VersionAvailable) {
        $msi = Join-Path $script:InstallScriptsDir 'wsl.3.0.5.0.x64.msi'
        if (-not (Test-Path -LiteralPath $msi)) { throw "未找到 WSL 安装包：$msi" }
        $msiLog = Join-Path $script:InstallScriptsDir 'wsl-install.log'
        Write-Log '正在静默安装 WSL（wsl.3.0.5.0.x64.msi）...'
        $r = Invoke-Native -FilePath 'msiexec.exe' -Arguments @('/i', $msi, '/qn', '/norestart', '/l*v', $msiLog) -TimeoutSec 1800
        Write-Log ("WSL 安装包退出码：{0}（日志：{1}）" -f $r.ExitCode, $msiLog)
        if ($r.ExitCode -eq 0) { }
        elseif ($r.ExitCode -eq 3010 -or $r.ExitCode -eq 1641) { $result.Reboot = $true }
        else { throw ("WSL 安装包安装失败（msiexec 退出码 {0}），详见 {1}" -f $r.ExitCode, $msiLog) }
    } else {
        Write-Log ("WSL 已安装（版本 {0}），跳过安装 WSL 安装包" -f $wslInfo.Version) 'OK'
    }

    if (-not $result.Reboot) {
        $r = Invoke-Native -FilePath $wsl -Arguments @('--set-default-version', '2') -TimeoutSec 60 -Encoding 'Unicode'
        if ($r.ExitCode -eq 0) {
            Write-Log 'WSL 默认版本已设置为 2（wsl --set-default-version 2）' 'OK'
        } else {
            Write-Log ("设置 WSL 默认版本失败（退出码 {0}）：{1}；如后续 Docker 无法启动，请重启电脑后重新运行「一键安装.bat」" -f $r.ExitCode, (Format-OneLine ($r.StdOut + ' ' + $r.StdErr) 300)) 'WARN'
        }
    } else {
        Write-Log '已启用需要重启的 Windows 功能，wsl --set-default-version 2 将在重启续装时执行'
    }
    return $result
}

function Install-DockerIfNeeded {
    $ddInstalled = Test-Path -LiteralPath $script:DockerDesktopExe
    $dockerExe = Find-DockerExe
    if ($ddInstalled -or $dockerExe) {
        Write-Log ("Docker Desktop 已安装（程序={0}，docker 命令={1}），跳过安装" -f (Format-YesNo $ddInstalled), $dockerExe) 'OK'
        return @{ Reboot = $false; DockerExe = $dockerExe }
    }
    $installer = Join-Path $script:InstallScriptsDir 'Docker Desktop Installer.exe'
    if (-not (Test-Path -LiteralPath $installer)) { throw "未找到 Docker Desktop 安装器：$installer" }
    Write-Log '正在静默安装 Docker Desktop（约需 2-5 分钟，请耐心等待）...'
    $t0 = Get-Date
    $r = Invoke-Native -FilePath $installer -Arguments @('install', '--accept-license', '--quiet', '--backend=wsl-2', '--always-run-service') -TimeoutSec 1800
    $elapsed = [int]((Get-Date) - $t0).TotalSeconds
    Write-Log ("Docker Desktop 安装器退出码：{0}（耗时 {1} 秒）" -f $r.ExitCode, $elapsed)
    if ($r.ExitCode -eq 0) {
        return @{ Reboot = $false; DockerExe = (Find-DockerExe) }
    }
    if ($r.ExitCode -eq 3010 -or $r.ExitCode -eq 1641) {
        return @{ Reboot = $true; DockerExe = (Find-DockerExe) }
    }
    throw ("Docker Desktop 安装失败（退出码 {0}）：{1}" -f $r.ExitCode, (Format-OneLine ($r.StdOut + ' ' + $r.StdErr + ' ' + $r.Error) 600))
}

function Ensure-DockerUsersMembership {
    param([string]$UserName)
    $UserName = Normalize-UserName $UserName
    if (-not $UserName) {
        Write-Log '未提供登录用户名，跳过 docker-users 组检查' 'WARN'
        return
    }
    if (-not (Test-DockerUsersGroupExists)) {
        Write-Log 'docker-users 组不存在（Docker Desktop 可能尚未创建），跳过加入组' 'WARN'
        $script:Warnings += 'docker-users 组不存在，未能自动加入'
        return
    }
    if (Test-UserInDockerUsers -UserName $UserName) {
        Write-Log ("用户 {0} 已在 docker-users 组中，跳过" -f $UserName) 'OK'
        return
    }
    $r = Invoke-Native -FilePath 'net.exe' -Arguments @('localgroup', 'docker-users', $UserName, '/add') -TimeoutSec 30 -Encoding 'Default'
    if ($r.ExitCode -eq 0 -or (Test-UserInDockerUsers -UserName $UserName)) {
        Write-Log ("已将用户 {0} 加入 docker-users 组（退出码 {1}）" -f $UserName, $r.ExitCode) 'OK'
    } else {
        Write-Log ("加入 docker-users 组失败（退出码 {0}）：{1}；已跳过，后续如无法访问 Docker 请手动执行：net localgroup docker-users `"{2}`" /add" -f $r.ExitCode, (Format-OneLine ($r.StdOut + ' ' + $r.StdErr) 300), $UserName) 'WARN'
        $script:Warnings += ("加入 docker-users 组失败（用户 $UserName）")
    }
}

function Set-DockerAutoStart {
    param([string]$UserName)
    $UserName = Normalize-UserName $UserName
    $roaming = Get-UserRoamingAppData -UserName $UserName
    $path = Join-Path $roaming 'Docker\settings-store.json'
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Log ("未找到 Docker Desktop 配置文件 {0}，跳过设置开机自启" -f $path) 'WARN'
        return
    }
    try {
        $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
        $obj = $raw | ConvertFrom-Json
    } catch {
        Write-Log ("解析 Docker Desktop 配置文件失败（{0}）：{1}，跳过设置开机自启" -f $path, $_.Exception.Message) 'WARN'
        return
    }
    try {
        $hasProp = $obj.PSObject.Properties.Name -contains 'AutoStart'
        if ($hasProp -and $obj.AutoStart -eq $true) {
            Write-Log 'Docker Desktop 开机自启（AutoStart）已开启，无需修改' 'OK'
            return
        }
        if ($hasProp) {
            $obj.AutoStart = $true
        } else {
            $obj | Add-Member -NotePropertyName 'AutoStart' -NotePropertyValue $true -Force
        }
        $json = $obj | ConvertTo-Json -Depth 20
        [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))
        Write-Log ("已设置 Docker Desktop 开机自启：{0}（AutoStart=true）" -f $path) 'OK'
    } catch {
        Write-Log ("写入 Docker Desktop 配置文件失败（{0}）：{1}，跳过设置开机自启" -f $path, $_.Exception.Message) 'WARN'
    }
}

function Start-DockerAndWait {
    param([string]$DockerExe, [int]$TimeoutSec = 300)
    $result = @{ Ok = $false; NeedRelogin = $false }
    $ds0 = Get-DockerDaemonStatus -DockerExe $DockerExe -TimeoutSec 15
    if ($ds0.Ok) {
        Write-Log ("Docker 引擎已在运行（Server {0}）" -f $ds0.Output.Trim()) 'OK'
        $result.Ok = $true
        return $result
    }
    if (-not (Test-Path -LiteralPath $script:DockerDesktopExe)) {
        Write-Log ("未找到 {0}，无法启动 Docker Desktop" -f $script:DockerDesktopExe) 'ERROR'
        return $result
    }
    Write-Log '正在启动 Docker Desktop...'
    try {
        Start-Process -FilePath $script:DockerDesktopExe | Out-Null
    } catch {
        Write-Log ("启动 Docker Desktop 失败：{0}" -f $_.Exception.Message) 'ERROR'
        return $result
    }
    $startTime = Get-Date
    $lastLog = $startTime
    $deniedHits = 0
    while ($true) {
        Start-Sleep -Seconds 5
        $elapsed = [int]((Get-Date) - $startTime).TotalSeconds
        if ($elapsed -ge $TimeoutSec) { break }
        $ds = Get-DockerDaemonStatus -DockerExe $DockerExe -TimeoutSec 15
        if ($ds.Ok) {
            Write-Log ("Docker 引擎已就绪（Server {0}，等待 {1} 秒）" -f $ds.Output.Trim(), $elapsed) 'OK'
            $result.Ok = $true
            return $result
        }
        if ($ds.Output -match 'access is denied|permission denied|拒绝访问') {
            $deniedHits++
            if ($deniedHits -ge 4) {
                Write-Log 'Docker 引擎拒绝访问：当前 Windows 会话尚未获得 docker-users 组权限，需要注销并重新登录（或重启）后继续' 'WARN'
                $result.NeedRelogin = $true
                return $result
            }
        } else {
            $deniedHits = 0
        }
        if (((Get-Date) - $lastLog).TotalSeconds -ge 30) {
            Write-Log ("等待 Docker 引擎启动...（已等待 {0} 秒）" -f $elapsed)
            $lastLog = Get-Date
        }
    }
    Write-Log ("等待 Docker 引擎超时（{0} 秒）" -f $TimeoutSec) 'ERROR'
    return $result
}

function Import-ImagesIfNeeded {
    param([string]$DockerExe)
    $missing = @()
    foreach ($img in $script:ImageNames) {
        $r = Invoke-Native -FilePath $DockerExe -Arguments @('image', 'inspect', $img) -TimeoutSec 30
        if ($r.ExitCode -ne 0) { $missing += $img }
    }
    if ($missing.Count -eq 0) {
        Write-Log '5 个 CompreFace 镜像均已存在，跳过导入' 'OK'
        return
    }
    $archive = Join-Path $script:CompreFaceDir 'images\compreface-images.tar.gz'
    if (-not (Test-Path -LiteralPath $archive)) { throw "未找到镜像归档：$archive" }
    $sizeText = Format-Size ((Get-Item -LiteralPath $archive).Length)
    Write-Log ("开始导入 CompreFace 镜像（{0}，{1}），需要数分钟，请耐心等待..." -f $archive, $sizeText)
    $t0 = Get-Date
    $r = Invoke-Native -FilePath $DockerExe -Arguments @('load', '-i', $archive) -TimeoutSec 3600
    $elapsed = [int]((Get-Date) - $t0).TotalSeconds
    if ($r.ExitCode -ne 0) {
        throw ("镜像导入失败（退出码 {0}，耗时 {1} 秒）：{2}" -f $r.ExitCode, $elapsed, (Format-OneLine ($r.StdErr + ' ' + $r.StdOut + ' ' + $r.Error) 800))
    }
    Write-Log ("镜像导入命令完成（耗时 {0} 秒），正在校验镜像..." -f $elapsed)
    $missing = @()
    foreach ($img in $script:ImageNames) {
        $r2 = Invoke-Native -FilePath $DockerExe -Arguments @('image', 'inspect', $img) -TimeoutSec 30
        if ($r2.ExitCode -ne 0) { $missing += $img }
    }
    if ($missing.Count -gt 0) {
        throw ("镜像导入后仍缺少以下镜像：{0}" -f ($missing -join '，'))
    }
    Write-Log '5 个 CompreFace 镜像导入完成并已验证' 'OK'
}

function Invoke-Compose {
    param(
        [string]$DockerExe,
        [string[]]$Arguments,
        [int]$TimeoutSec = 300
    )
    $all = @('compose') + $Arguments
    return Invoke-Native -FilePath $DockerExe -Arguments $all -WorkingDirectory $script:CompreFaceDir -TimeoutSec $TimeoutSec
}

function Get-FileSha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try { $bytes = $sha.ComputeHash($fs) } finally { $fs.Dispose() }
    } finally {
        $sha.Dispose()
    }
    return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-CompreFaceDeployedSha {
    param([string]$DockerExe)
    $has = Invoke-Native -FilePath $DockerExe -Arguments @('exec', 'compreface-postgres-db', 'psql', '-U', 'postgres', '-d', 'frs', '-tAc', "SELECT CASE WHEN to_regclass('public.kaoqin_install_marker') IS NULL THEN '0' ELSE '1' END") -TimeoutSec 30
    if ($has.ExitCode -ne 0 -or $has.StdOut.Trim() -ne '1') { return '' }
    $q = Invoke-Native -FilePath $DockerExe -Arguments @('exec', 'compreface-postgres-db', 'psql', '-U', 'postgres', '-d', 'frs', '-tAc', "SELECT COALESCE(source_sha256, '') FROM public.kaoqin_install_marker LIMIT 1") -TimeoutSec 30
    if ($q.ExitCode -ne 0) { return '' }
    return $q.StdOut.Trim()
}

function Set-CompreFaceDeployedMarker {
    param([string]$DockerExe, [string]$Sha)
    $now = (Get-Date).ToString('o')
    $sql = "DROP TABLE IF EXISTS public.kaoqin_install_marker; CREATE TABLE public.kaoqin_install_marker (source_sha256 text NOT NULL, restored_at text NOT NULL); INSERT INTO public.kaoqin_install_marker(source_sha256, restored_at) VALUES ('$Sha', '$now');"
    $r = Invoke-Native -FilePath $DockerExe -Arguments @('exec', 'compreface-postgres-db', 'psql', '-U', 'postgres', '-d', 'frs', '-v', 'ON_ERROR_STOP=1', '-c', $sql) -TimeoutSec 60
    if ($r.ExitCode -ne 0) {
        Write-Log ("写入 CompreFace 部署标记失败（不影响使用）：{0}" -f (Format-OneLine ($r.StdErr + ' ' + $r.StdOut) 300)) 'WARN'
    }
}

function Deploy-CompreFace {
    param(
        [string]$DockerExe,
        [switch]$ForceReset
    )
    $composeFile = Join-Path $script:CompreFaceDir 'docker-compose.yml'
    $envFile = Join-Path $script:CompreFaceDir '.env'
    $sqlFile = Join-Path $script:CompreFaceDir 'db\frs.sql'
    foreach ($f in @($composeFile, $envFile, $sqlFile)) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "缺少 CompreFace 部署文件：$f" }
    }

    # 先启动数据库容器：既用于判断人脸库是否已部署，也用于首次/更新时恢复数据
    Write-Log '正在启动 CompreFace 数据库容器（compreface-postgres-db）...'
    $r = Invoke-Compose -DockerExe $DockerExe -Arguments @('up', '-d', 'compreface-postgres-db') -TimeoutSec 300
    if ($r.ExitCode -ne 0) {
        throw ("启动 compreface-postgres-db 失败（退出码 {0}）：{1}" -f $r.ExitCode, (Format-OneLine ($r.StdErr + ' ' + $r.StdOut) 600))
    }

    Write-Log '等待 PostgreSQL 就绪（最多 60 秒）...'
    $deadline = (Get-Date).AddSeconds(60)
    $ready = $false
    $readyHits = 0
    while ((Get-Date) -lt $deadline) {
        $p = Invoke-Native -FilePath $DockerExe -Arguments @('exec', 'compreface-postgres-db', 'pg_isready', '-U', 'postgres') -TimeoutSec 15
        if ($p.ExitCode -eq 0) {
            $q = Invoke-Native -FilePath $DockerExe -Arguments @('exec', 'compreface-postgres-db', 'psql', '-U', 'postgres', '-d', 'frs', '-tAc', 'SELECT 1') -TimeoutSec 15
            if ($q.ExitCode -eq 0 -and $q.StdOut.Trim() -eq '1') {
                $readyHits++
                if ($readyHits -ge 2) { $ready = $true; break }
            } else {
                $readyHits = 0
            }
        } else {
            $readyHits = 0
        }
        Start-Sleep -Seconds 2
    }
    if (-not $ready) { throw '等待 PostgreSQL 就绪超时（60 秒）' }
    Write-Log 'PostgreSQL 已就绪' 'OK'

    $sqlSha = Get-FileSha256 -Path $sqlFile
    $existingSha = Get-CompreFaceDeployedSha -DockerExe $DockerExe
    $needRestore = $true
    $why = ''
    if ($ForceReset) {
        $why = '指定了 -ResetCompreFace'
    } elseif (-not $existingSha) {
        $why = '人脸库尚未按部署包初始化（未找到部署标记）'
    } elseif ($existingSha -ne $sqlSha) {
        $why = ("部署包 frs.sql 已变化（原标记 {0}，当前 {1}）" -f $existingSha.Substring(0, [Math]::Min(12, $existingSha.Length)), $sqlSha.Substring(0, 12))
    } else {
        $needRestore = $false
    }

    if (-not $needRestore) {
        Write-Log ("CompreFace 人脸库已初始化且与部署包 frs.sql 一致（SHA256 {0}...），跳过清空与恢复，保留现有已录入人脸" -f $sqlSha.Substring(0, 12)) 'OK'
    } else {
        Write-Log ("准备恢复 CompreFace 人脸库：{0}；将清空 public schema 并从 {1} 导入" -f $why, $sqlFile) 'WARN'

        # 若已有 CompreFace 应用容器在运行，先停止它们，保证数据库恢复时无连接占用
        $stop = Invoke-Compose -DockerExe $DockerExe -Arguments @('stop', 'compreface-admin', 'compreface-api', 'compreface-fe', 'compreface-core') -TimeoutSec 120
        if ($stop.ExitCode -eq 0) {
            Write-Log '已停止已有的 CompreFace 应用容器（如有），仅保留数据库用于恢复数据'
        } else {
            Write-Log ("停止已有 CompreFace 容器返回退出码 {0}（首次安装可忽略）：{1}" -f $stop.ExitCode, (Format-OneLine ($stop.StdErr + ' ' + $stop.StdOut) 300)) 'WARN'
        }

        Write-Log '正在重置 frs 数据库 public schema...'
        $reset = $null
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            $reset = Invoke-Native -FilePath $DockerExe -Arguments @('exec', 'compreface-postgres-db', 'psql', '-U', 'postgres', '-d', 'frs', '-v', 'ON_ERROR_STOP=1', '-c', 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;') -TimeoutSec 60
            if ($reset.ExitCode -eq 0) { break }
            Write-Log ("重置 schema 第 {0} 次尝试失败（退出码 {1}）：{2}；2 秒后重试..." -f $attempt, $reset.ExitCode, (Format-OneLine ($reset.StdErr + ' ' + $reset.StdOut) 300)) 'WARN'
            Start-Sleep -Seconds 2
        }
        if ($reset.ExitCode -ne 0) {
            throw ("重置 frs 数据库 schema 失败（退出码 {0}）：{1}" -f $reset.ExitCode, (Format-OneLine ($reset.StdErr + ' ' + $reset.StdOut) 600))
        }
        Write-Log 'frs 数据库 public schema 已重置' 'OK'

        Write-Log ("正在导入数据库备份：{0}" -f $sqlFile)
        $cp = Invoke-Native -FilePath $DockerExe -Arguments @('cp', $sqlFile, 'compreface-postgres-db:/tmp/frs.sql') -TimeoutSec 120
        if ($cp.ExitCode -ne 0) {
            throw ("docker cp 数据库备份失败（退出码 {0}）：{1}" -f $cp.ExitCode, (Format-OneLine ($cp.StdErr + ' ' + $cp.StdOut) 600))
        }
        $restore = Invoke-Native -FilePath $DockerExe -Arguments @('exec', 'compreface-postgres-db', 'psql', '-U', 'postgres', '-d', 'frs', '-v', 'ON_ERROR_STOP=1', '-f', '/tmp/frs.sql') -TimeoutSec 300
        if ($restore.ExitCode -ne 0) {
            throw ("数据库恢复失败（退出码 {0}）：{1}" -f $restore.ExitCode, (Format-OneLine ($restore.StdErr + ' ' + $restore.StdOut) 800))
        }
        Write-Log ("数据库恢复完成（psql 输出 {0} 行）" -f (($restore.StdOut -split "`n").Count)) 'OK'
        [void](Invoke-Native -FilePath $DockerExe -Arguments @('exec', 'compreface-postgres-db', 'rm', '-f', '/tmp/frs.sql') -TimeoutSec 30)

        Set-CompreFaceDeployedMarker -DockerExe $DockerExe -Sha $sqlSha
    }

    Write-Log '正在启动 CompreFace 全部容器（5 个服务）...'
    $up = Invoke-Compose -DockerExe $DockerExe -Arguments @('up', '-d') -TimeoutSec 600
    if ($up.ExitCode -ne 0) {
        throw ("docker compose up -d 失败（退出码 {0}）：{1}" -f $up.ExitCode, (Format-OneLine ($up.StdErr + ' ' + $up.StdOut) 800))
    }

    Write-Log '等待 CompreFace 可访问（http://127.0.0.1:8000/，最多 180 秒；首次启动较慢）...'
    $deadline = (Get-Date).AddSeconds(180)
    $httpOk = $false
    $coreHealthy = $false
    $lastHealth = ''
    while ((Get-Date) -lt $deadline) {
        if (-not $httpOk) {
            if (Test-HttpReachable -Url 'http://127.0.0.1:8000/' -TimeoutMs 4000) { $httpOk = $true }
        }
        $h = Invoke-Native -FilePath $DockerExe -Arguments @('inspect', '-f', '{{.State.Health.Status}}', 'compreface-core') -TimeoutSec 15
        if ($h.ExitCode -eq 0) {
            $lastHealth = $h.StdOut.Trim()
            if ($lastHealth -eq 'healthy') { $coreHealthy = $true }
        }
        if ($httpOk -and $coreHealthy) { break }
        Start-Sleep -Seconds 3
    }
    if ($httpOk -and $coreHealthy) {
        Write-Log 'CompreFace 已可访问（http://127.0.0.1:8000/），compreface-core 状态 healthy' 'OK'
    } elseif ($httpOk) {
        Write-Log ("CompreFace 网页已可访问（http://127.0.0.1:8000/），但 compreface-core 状态为 '{0}'（可能仍在加载模型），请稍候片刻再使用人脸识别" -f $lastHealth) 'WARN'
        $script:Warnings += 'compreface-core 在 180 秒内未变为 healthy（网页已可访问）'
    } else {
        $ps = Invoke-Compose -DockerExe $DockerExe -Arguments @('ps') -TimeoutSec 30
        Write-Log ("docker compose ps：" + (Format-OneLine ($ps.StdOut + ' ' + $ps.StdErr) 1200)) 'ERROR'
        throw ("等待 CompreFace 可访问超时（180 秒），compreface-core 状态：'{0}'" -f $lastHealth)
    }
}
function Deploy-App {
    $exePath = Join-Path $script:AppDir $script:AppExeName
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) { throw "未找到考勤程序：$exePath" }
    $dbPath = Join-Path $script:AppDir 'data\attendance.db'
    if (-not (Test-Path -LiteralPath $dbPath -PathType Leaf)) { throw "未找到考勤数据库：$dbPath" }

    Write-Log '正在设置 C:\kaoqin 目录权限（所有用户可读写）...'
    Grant-UsersFullControl -Path $script:InstallDir

    $publicRoot = $env:PUBLIC
    if (-not $publicRoot) { $publicRoot = Join-Path $env:SystemDrive 'Users\Public' }
    $publicDesktop = Join-Path $publicRoot 'Desktop'
    $programData = $env:ProgramData
    if (-not $programData) { $programData = Join-Path $env:SystemDrive 'ProgramData' }
    $startMenu = Join-Path $programData 'Microsoft\Windows\Start Menu\Programs'
    $targets = @($publicDesktop, $startMenu)

    $created = 0
    foreach ($dir in $targets) {
        if (-not (Test-Path -LiteralPath $dir)) {
            Write-Log ("快捷方式目录不存在，跳过：{0}" -f $dir) 'WARN'
            $script:Warnings += ("快捷方式目录不存在：$dir")
            continue
        }
        $lnk = Join-Path $dir $script:ShortcutName
        try {
            $ws = New-Object -ComObject WScript.Shell
            $sc = $ws.CreateShortcut($lnk)
            $sc.TargetPath = $exePath
            $sc.WorkingDirectory = $script:AppDir
            $sc.IconLocation = ("{0},0" -f $exePath)
            $sc.Description = $script:AppTitle
            $sc.WindowStyle = 1
            $sc.Save()
            [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($sc)
            [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($ws)
            Write-Log ("已创建快捷方式：{0} -> {1}" -f $lnk, $exePath) 'OK'
            $created++
        } catch {
            Write-Log ("创建快捷方式失败（{0}）：{1}" -f $lnk, $_.Exception.Message) 'WARN'
            $script:Warnings += ("创建快捷方式失败：$lnk")
        }
    }
    if ($created -eq 0) {
        Write-Log '未能创建任何快捷方式，请检查系统权限' 'WARN'
    }
}

function Register-ResumeRunOnce {
    $cmd = 'powershell -ExecutionPolicy Bypass -File "C:\kaoqin\install\install.ps1" -Resume'
    try {
        if (-not (Test-Path -LiteralPath $script:RunOnceKey)) {
            New-Item -Path $script:RunOnceKey -Force | Out-Null
        }
        Set-ItemProperty -Path $script:RunOnceKey -Name $script:RunOnceName -Value $cmd -Type String -Force
        Write-Log ("已注册重启后自动续装（RunOnce）：{0}" -f $cmd) 'OK'
        return $true
    } catch {
        Write-Log ("注册 RunOnce 失败：{0}" -f $_.Exception.Message) 'ERROR'
        return $false
    }
}

function Remove-ResumeRunOnce {
    try {
        if (Test-Path -LiteralPath $script:RunOnceKey) {
            $prop = Get-ItemProperty -Path $script:RunOnceKey -Name $script:RunOnceName -ErrorAction SilentlyContinue
            if ($prop) {
                Remove-ItemProperty -Path $script:RunOnceKey -Name $script:RunOnceName -Force -ErrorAction SilentlyContinue
                Write-Log '已清理 RunOnce 续装注册项' 'OK'
            }
        }
    } catch { }
}

# ===========================================================================
# 主流程
# ===========================================================================

$script:IsAdmin = Test-IsAdmin

# ---- 1) 只读检测模式 ----
if ($CheckOnly) {
    Show-CheckReport
    exit 0
}

# ---- 2) 非管理员：自动提权（正常由 一键安装.bat 提权；RunOnce 续装时由此处提权） ----
if (-not $script:IsAdmin) {
    $userToPass = $LoginUser
    if (-not $userToPass) { $userToPass = [Environment]::UserName }
    Write-Host '[INFO] 当前未以管理员身份运行，正在请求管理员权限（如出现 UAC 提示请选择「是」）...'
    if (Invoke-SelfElevate -UserToPass $userToPass) {
        exit 0
    }
    Show-MessageBox -Text "安装需要管理员权限。`r`n`r`n请重新双击部署包中的「一键安装.bat」，并在提示时选择「是」。" -Icon 'Warning'
    exit 2
}

# ---- 3) 初始化日志目录与日志 ----
try {
    if (-not (Test-Path -LiteralPath $script:InstallDir)) {
        New-Item -ItemType Directory -Path $script:InstallDir -Force | Out-Null
    }
    if (Test-Path -LiteralPath $script:LogPath) {
        $logLen = (Get-Item -LiteralPath $script:LogPath).Length
        if ($logLen -gt 5MB) {
            Move-Item -LiteralPath $script:LogPath -Destination ($script:LogPath + '.1') -Force -ErrorAction SilentlyContinue
        }
    }
} catch {
    Write-Host ("[WARN] 无法准备日志目录 {0}：{1}" -f $script:InstallDir, $_.Exception.Message) -ForegroundColor Yellow
}
$script:LogEnabled = $true

# ---- 4) 单实例互斥 ----
if (-not (Enter-InstallMutex)) {
    Write-Host '[WARN] 检测到另一个安装进程正在运行，本进程退出。' -ForegroundColor Yellow
    exit 0
}

Write-Log '============================================================' 'STEP'
Write-Log ("安装开始（脚本版本 {0}，部署包版本 {1}）" -f $script:ScriptVersion, $script:PackageVersion) 'STEP'
Write-Log ("参数：CheckOnly={0} Resume={1} SkipLaunch={2} LoginUser={3} NoPopup={4} ResetCompreFace={5}" -f [bool]$CheckOnly, [bool]$Resume, [bool]$SkipLaunch, $LoginUser, [bool]$NoPopup, [bool]$ResetCompreFace)
Write-Log ("当前进程用户：{0}；管理员：{1}；计算机：{2}；系统盘：{3}" -f [Environment]::UserName, $script:IsAdmin, $env:COMPUTERNAME, $env:SystemDrive)

# ---- 5) 初始化 / 读取安装状态 ----
$nowIso = (Get-Date).ToString('o')
if ($Resume) {
    $old = Read-State
    if (-not $old) {
        Write-Log '未找到 C:\kaoqin\install-state.json，无法续装；请重新双击部署包中的「一键安装.bat」。' 'ERROR'
        Show-MessageBox -Text "未找到安装状态文件 C:\kaoqin\install-state.json，无法自动续装。`r`n`r`n请重新插入部署包，双击「一键安装.bat」重新安装（已完成的步骤会自动跳过）。" -Icon 'Warning'
        exit 1
    }
    $effUser = Normalize-UserName $LoginUser
    if (-not $effUser) { $effUser = Normalize-UserName ([string]$old.installUser) }
    if (-not $effUser) { $effUser = Normalize-UserName ([Environment]::UserName) }
    $effSkip = $false
    if ($old.skipLaunch -eq $true -or $SkipLaunch) { $effSkip = $true }
    $resumeCount = 1
    if ($old.resumeCount) { $resumeCount = [int]$old.resumeCount + 1 }
    $startedAt = [string]$old.startedAt
    if (-not $startedAt) { $startedAt = $nowIso }
    $installedAt = ''
    if ($old.installedAt) { $installedAt = [string]$old.installedAt }
    $oldVersion = [string]$old.version
    if (-not $oldVersion) { $oldVersion = $script:PackageVersion }
    $script:PackageRoot = [string]$old.packagePath
    $script:State = [ordered]@{
        version        = $oldVersion
        scriptVersion  = $script:ScriptVersion
        packagePath    = $script:PackageRoot
        installDir     = $script:InstallDir
        installUser    = $effUser
        skipLaunch     = $effSkip
        startedAt      = $startedAt
        updatedAt      = $nowIso
        installedAt    = $installedAt
        status         = 'resuming'
        lastStep       = '开始续装'
        lastError      = ''
        rebootRequired = $false
        resumeCount    = $resumeCount
    }
    $script:LoginUser = $effUser
    $script:SkipLaunchEffective = $effSkip
    Write-Log ("续装模式：安装包原路径 {0}；登录用户 {1}；第 {2} 次续装" -f $script:PackageRoot, $script:LoginUser, $resumeCount) 'STEP'
} else {
    $script:PackageRoot = Split-Path -Parent $PSScriptRoot
    $effUser = Normalize-UserName $LoginUser
    if (-not $effUser) { $effUser = Normalize-UserName ([Environment]::UserName) }
    $script:State = [ordered]@{
        version        = $script:PackageVersion
        scriptVersion  = $script:ScriptVersion
        packagePath    = $script:PackageRoot
        installDir     = $script:InstallDir
        installUser    = $effUser
        skipLaunch     = [bool]$SkipLaunch
        startedAt      = $nowIso
        updatedAt      = $nowIso
        installedAt    = ''
        status         = 'starting'
        lastStep       = '开始安装'
        lastError      = ''
        rebootRequired = $false
        resumeCount    = 0
    }
    $script:LoginUser = $effUser
    $script:SkipLaunchEffective = [bool]$SkipLaunch
    Remove-ResumeRunOnce
    Write-Log ("安装包路径：{0}" -f $script:PackageRoot) 'STEP'
}
Save-State

try {
    # ---- 6) 环境检测 ----
    Set-Step '环境检测'
    $envInfo = Get-EnvReport
    Write-Log ("操作系统：{0}（版本 {1}，Build {2}，{3}，64 位={4}）" -f $envInfo.OsCaption, $envInfo.OsVersion, $envInfo.OsBuild, $envInfo.OsArch, $envInfo.Is64Bit)
    Write-Log ("CPU：{0}；VirtualizationFirmwareEnabled={1}；HypervisorPresent={2}；VMMonitorModeExtensions={3}；SLAT={4}" -f $envInfo.CpuName, $envInfo.VirtualizationFirmwareEnabled, $envInfo.HypervisorPresent, $envInfo.VmmExtensions, $envInfo.Slat)
    if (-not $envInfo.Is64Bit) {
        throw '本系统不是 64 位 Windows，无法安装（需要 64 位 Windows 10/11）。'
    }
    if (-not $envInfo.OsSupported) {
        throw ("不支持的操作系统：{0} {1}（Build {2}）。需要 64 位 Windows 10 2004（Build 19041）及以上或 Windows 11。" -f $envInfo.OsCaption, $envInfo.OsVersion, $envInfo.OsBuild)
    }
    if ($envInfo.OsWarn) { Write-Log $envInfo.OsWarn 'WARN' }
    if (-not $envInfo.VirtualizationOk) {
        throw '检测到 CPU 虚拟化未开启（VirtualizationFirmwareEnabled=False 且 HypervisorPresent=False）。请重启电脑进入 BIOS/UEFI，开启 Intel VT-x 或 AMD-V（SVM）虚拟化选项，保存后重新运行「一键安装.bat」。'
    }
    Write-Log '环境检测通过：64 位系统、Windows 版本与 CPU 虚拟化均满足要求' 'OK'

    # ---- 7) 复制安装所需文件到 C:\kaoqin ----
    Set-Step '复制安装文件到 C:\kaoqin'
    $script:State.status = 'copying'
    Save-State
    if ($Resume) {
        $pkgOk = $false
        if ($script:PackageRoot -and (Test-Path -LiteralPath $script:PackageRoot)) {
            $pkgMissing = @(Get-PackageMissing -Root $script:PackageRoot)
            if ($pkgMissing.Count -eq 0) { $pkgOk = $true }
        }
        if ($pkgOk) {
            Write-Log ("检测到安装包原路径仍可用，检查并补齐 C:\kaoqin 文件：{0}" -f $script:PackageRoot)
            Copy-PackageToInstallDir -Root $script:PackageRoot
        } else {
            Write-Log ("安装包原路径不可用（{0}），使用重启前已复制到 C:\kaoqin 的文件继续安装" -f $script:PackageRoot) 'WARN'
            $instMissing = @(Get-InstallMissing)
            if ($instMissing.Count -gt 0) {
                throw ("重启前文件复制不完整，C:\kaoqin 缺少：{0}。请重新插入安装包并双击「一键安装.bat」。" -f ($instMissing -join '；'))
            }
            Write-Log 'C:\kaoqin 中的安装文件完整，继续安装' 'OK'
        }
    } else {
        $pkgMissing = @(Get-PackageMissing -Root $script:PackageRoot)
        if ($pkgMissing.Count -gt 0) {
            throw ("部署包不完整，缺少以下文件：{0}。请确认部署包完整后重试。" -f ($pkgMissing -join '；'))
        }
        Write-Log '部署包文件完整，开始复制到 C:\kaoqin ...'
        Copy-PackageToInstallDir -Root $script:PackageRoot
    }
    Grant-UsersFullControl -Path $script:InstallDir

    # ---- 8) WSL ----
    Set-Step '检查并安装 WSL'
    $wslResult = Install-WslIfNeeded
    $rebootNeeded = [bool]$wslResult.Reboot

    # ---- 9) Docker Desktop 安装 ----
    Set-Step '检查并安装 Docker Desktop'
    $dockerResult = Install-DockerIfNeeded
    if ($dockerResult.Reboot) { $rebootNeeded = $true }

    if ($rebootNeeded) {
        $script:State.rebootRequired = $true
        $script:State.status = 'pending_reboot'
        $script:State.lastStep = '等待重启后继续安装'
        $script:State.updatedAt = (Get-Date).ToString('o')
        Save-State
        if (-not (Register-ResumeRunOnce)) {
            throw '安装需要重启电脑，但注册重启后续装任务（RunOnce）失败。请重启电脑后重新双击「一键安装.bat」继续安装。'
        }
        Write-Log '安装需要重启电脑：已注册 RunOnce 自动续装，等待用户重启。' 'WARN'
        Show-MessageBox -Text "需要重启电脑，重启后会自动继续安装。`r`n`r`n请先保存好正在进行的工作，然后重启电脑。`r`n重新登录 Windows 后安装程序会自动弹出并继续（如出现权限确认窗口，请点击「是」）。" -Title $script:AppTitle -Icon 'Info'
        Write-Log '已提示用户重启，本次安装暂停（状态：pending_reboot）。'
        exit 0
    }

    # ---- 10) docker-users 组 ----
    Set-Step '配置 docker-users 用户组'
    $usersToEnsure = @()
    if ($script:LoginUser) { $usersToEnsure += $script:LoginUser }
    if ($script:State.installUser -and ($usersToEnsure -notcontains $script:State.installUser)) { $usersToEnsure += $script:State.installUser }
    foreach ($u in $usersToEnsure) {
        Ensure-DockerUsersMembership -UserName $u
    }

    # ---- 11) 启动 Docker Desktop ----
    Set-Step '启动 Docker Desktop'
    $dockerExe = Find-DockerExe
    if (-not $dockerExe) {
        throw '未找到 docker 命令，Docker Desktop 可能未正确安装。请重新运行「一键安装.bat」。'
    }
    Write-Log ("docker 命令：{0}" -f $dockerExe)
    Set-DockerAutoStart -UserName $script:LoginUser
    $dockerStart = Start-DockerAndWait -DockerExe $dockerExe -TimeoutSec 300
    if (-not $dockerStart.Ok) {
        if ($dockerStart.NeedRelogin) {
            $script:State.rebootRequired = $true
            $script:State.status = 'pending_relogin'
            $script:State.lastStep = '等待注销/重新登录后继续安装'
            $script:State.updatedAt = (Get-Date).ToString('o')
            Save-State
            if (-not (Register-ResumeRunOnce)) {
                throw 'Docker 需要重新登录 Windows 后继续安装，但注册 RunOnce 续装任务失败。请注销并重新登录后重新双击「一键安装.bat」。'
            }
            Show-MessageBox -Text "Docker Desktop 已安装，但当前 Windows 会话尚未生效 docker-users 用户组权限。`r`n`r`n请注销并重新登录 Windows（或重启电脑），登录后会自动继续安装（如出现权限确认窗口，请点击「是」）。" -Title $script:AppTitle -Icon 'Info'
            Write-Log '已提示用户注销/重新登录，本次安装暂停（状态：pending_relogin）。'
            exit 0
        }
        throw 'Docker 引擎在 300 秒内未就绪。请确认 Docker Desktop 已启动（系统托盘图标为运行状态），或重启电脑后重新运行「一键安装.bat」。'
    }
    Set-DockerAutoStart -UserName $script:LoginUser

    # ---- 12) 导入镜像 ----
    Set-Step '导入 CompreFace 镜像'
    Import-ImagesIfNeeded -DockerExe $dockerExe

    # ---- 13) 部署 CompreFace ----
    Set-Step '部署 CompreFace 服务'
    Deploy-CompreFace -DockerExe $dockerExe -ForceReset:$ResetCompreFace

    # ---- 14) 部署考勤程序与快捷方式 ----
    Set-Step '部署考勤程序与快捷方式'
    Deploy-App
    Grant-UsersFullControl -Path $script:InstallDir

    # ---- 15) 写入安装状态 ----
    Set-Step '写入安装状态'
    $script:State.status = 'installed'
    $script:State.installedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $script:State.lastStep = '安装完成'
    $script:State.lastError = ''
    $script:State.rebootRequired = $false
    $script:State.updatedAt = (Get-Date).ToString('o')
    Save-State
    Remove-ResumeRunOnce
    Write-Log ("安装状态已写入：{0}（version={1}，installedAt={2}，packagePath={3}）" -f $script:StatePath, $script:State.version, $script:State.installedAt, $script:State.packagePath) 'OK'
    Write-Log '============================================================' 'STEP'
    Write-Log '安装完成！' 'STEP'

    # ---- 16) 启动考勤程序 ----
    $exePath = Join-Path $script:AppDir $script:AppExeName
    if ($script:SkipLaunchEffective) {
        Write-Log '已指定 -SkipLaunch（或续装状态中记录为跳过启动），不自动启动考勤程序'
    } else {
        Write-Log ("正在启动考勤程序：{0}" -f $exePath)
        try {
            Start-Process -FilePath $exePath -WorkingDirectory $script:AppDir | Out-Null
            Write-Log '考勤程序已启动' 'OK'
        } catch {
            Write-Log ("启动考勤程序失败：{0}" -f $_.Exception.Message) 'WARN'
            $script:Warnings += '自动启动考勤程序失败，请手动双击桌面快捷方式'
        }
    }

    # ---- 17) 完成提示 ----
    $msg = "安装完成！`r`n`r`n"
    $msg += "• 考勤系统：C:\kaoqin\app\人脸考勤系统.exe`r`n"
    $msg += "• 人脸识别服务（CompreFace）：http://127.0.0.1:8000/`r`n"
    $msg += "• 桌面快捷方式：人脸考勤系统`r`n`r`n"
    if ($script:SkipLaunchEffective) {
        $msg += "已按参数跳过自动启动，请双击桌面快捷方式打开考勤系统。`r`n"
    } else {
        $msg += "考勤系统已自动启动（首次打开需要几秒钟）。`r`n如未出现，请双击桌面上的「人脸考勤系统」图标。`r`n"
    }
    if ($script:Warnings.Count -gt 0) {
        $msg += "`r`n提示：安装过程中有 $($script:Warnings.Count) 条提醒，详情见日志 $($script:LogPath)。`r`n"
    }
    Show-MessageBox -Text $msg -Title $script:AppTitle -Icon 'Info'
    exit 0
} catch {
    $errMsg = $_.Exception.Message
    Fail-Install -Message ("[{0}] {1}" -f $script:CurrentStep, $errMsg) -ExitCode 1
}

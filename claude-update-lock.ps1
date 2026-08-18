<#
.SYNOPSIS
    一键禁止 / 恢复 Claude 自动更新（Claude Desktop + Claude Code CLI）。

.DESCRIPTION
    两套更新机制是独立的，本工具同时处理：

      * Claude Desktop —— 注册表策略键 SOFTWARE\Policies\Claude 下的
        disableAutoUpdates (REG_DWORD)。应用启动时依次读 HKCU 与 HKLM。
      * Claude Code CLI —— ~/.claude/settings.json 里的
        env.DISABLE_AUTOUPDATER = "1"（这正是 CLI 自身迁移逻辑写入的键）。

.PARAMETER Action
    lock   禁止自动更新
    unlock 取消禁止，恢复自动更新
    status 只查看当前状态
    menu   交互式菜单（默认，双击运行时走这里）

.PARAMETER Scope
    user    写 HKCU，只影响当前用户，不需要管理员（默认）
    machine 写 HKLM，影响整台机器，需要管理员

.EXAMPLE
    .\claude-update-lock.ps1 -Action lock
.EXAMPLE
    .\claude-update-lock.ps1 -Action unlock -Scope machine
.EXAMPLE
    .\claude-update-lock.ps1 -Action status
#>
[CmdletBinding()]
param(
    [ValidateSet('lock', 'unlock', 'status', 'menu')]
    [string]$Action = 'menu',

    [ValidateSet('user', 'machine')]
    [string]$Scope = 'user',

    [switch]$DesktopOnly,
    [switch]$CliOnly,

    # 内部使用：提权后的子进程带上此开关，避免无限递归提权
    [switch]$NoElevate,

    # 内部使用：提权子进程把输出同时写入该文件，供父进程回显
    [string]$LogFile
)

$ErrorActionPreference = 'Stop'

# --- 常量：全部经过 app.asar / claude.exe 实测确认 ---------------------------
$PolicySubKey   = 'SOFTWARE\Policies\Claude'   # Desktop: app.getName() 回退为 "Claude"
$PolicyValue    = 'disableAutoUpdates'         # REG_DWORD 1 = 禁止
$CliEnvVar      = 'DISABLE_AUTOUPDATER'        # CLI: settings.json -> env
$script:Changed = $false

# --- 输出辅助 ---------------------------------------------------------------
function Write-Log {
    param([string]$Text, [string]$Color = 'Gray')
    Write-Host $Text -ForegroundColor $Color
    if ($LogFile) {
        Add-Content -Path $LogFile -Value $Text -Encoding UTF8 -ErrorAction SilentlyContinue
    }
}
function Write-Ok    { param($m) Write-Log "  [ok]   $m" 'Green' }
function Write-Info  { param($m) Write-Log "  [info] $m" 'Gray' }
function Write-Warn2 { param($m) Write-Log "  [warn] $m" 'Yellow' }
function Write-Err2  { param($m) Write-Log "  [err]  $m" 'Red' }
function Write-Head  { param($m) Write-Host ''; Write-Log $m 'Cyan' }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-HiveRoot { param([string]$s) if ($s -eq 'machine') { 'HKLM:' } else { 'HKCU:' } }

# Windows 对整个 SOFTWARE\Policies 子树加了 ACL 保护：普通用户只有 ReadKey。
# 所以 HKCU 和 HKLM 都需要管理员权限才能写策略键。
function Invoke-Elevated {
    param([string]$ElevAction, [string]$ElevScope)

    # 子进程只处理注册表（-DesktopOnly）。CLI 的 settings.json 在用户 profile 下，
    # 若提权时用了另一个管理员账户，USERPROFILE 会指向别人的目录，
    # 所以 CLI 部分一律留在未提权的父进程里做。
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', "`"$PSCommandPath`"",
        '-Action', $ElevAction,
        '-Scope', $ElevScope,
        '-DesktopOnly',
        '-NoElevate'
    )

    # 提权子进程有独立控制台，输出无法回流到当前窗口，
    # 因此让它把日志写入临时文件，结束后在这里回显。
    # 变量名不能叫 $logFile：PowerShell 变量名大小写不敏感，会与 $LogFile 参数
    # 相互覆盖，导致父进程也把日志写进子进程的文件里。
    $elevLog = Join-Path $env:TEMP "claude-update-lock-elev-$PID.log"
    $argList += @('-LogFile', "`"$elevLog`"")

    Write-Info '需要管理员权限，正在请求提权…'
    try {
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList `
                           -Verb RunAs -Wait -PassThru
        if (Test-Path $elevLog) {
            Write-Host '  --- 提权进程输出 ---' -ForegroundColor DarkGray
            Get-Content -Path $elevLog -Encoding UTF8 | ForEach-Object { Write-Host "  $_" }
            Remove-Item $elevLog -Force -ErrorAction SilentlyContinue
        }
        if ($p.ExitCode -ne 0) { Write-Warn2 "提权进程退出码 $($p.ExitCode)" }
        return $true
    } catch {
        Write-Err2 '提权被取消或失败。'
        Write-Info '可以手动右键 claude-update-lock.cmd -> 以管理员身份运行。'
        return $false
    }
}

# --- Desktop: 注册表策略 -----------------------------------------------------
function Get-DesktopState {
    $out = @()
    foreach ($h in 'HKCU:', 'HKLM:') {
        $key = Join-Path $h $PolicySubKey
        $entry = [pscustomobject]@{
            Hive      = $h.TrimEnd(':')
            KeyExists = Test-Path $key
            Value     = $null
            OtherKeys = @()
        }
        if ($entry.KeyExists) {
            $props = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue
            if ($props) {
                if ($null -ne $props.$PolicyValue) { $entry.Value = [int]$props.$PolicyValue }
                $entry.OtherKeys = @(
                    $props.PSObject.Properties |
                        Where-Object { $_ -and $_.Name -notlike 'PS*' -and $_.Name -ne $PolicyValue } |
                        ForEach-Object { $_.Name }
                )
            }
        }
        $out += $entry
    }
    $out
}

function Set-DesktopLock {
    param([bool]$Enable, [string]$TargetScope)

    $hive = Get-HiveRoot $TargetScope
    $key  = Join-Path $hive $PolicySubKey

    if (-not (Test-Admin)) {
        Write-Err2 "写 $($hive.TrimEnd(':'))\$PolicySubKey 需要管理员权限（Windows 保护整个 Policies 子树）。"
        return $false
    }

    if ($Enable) {
        if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
        New-ItemProperty -Path $key -Name $PolicyValue -PropertyType DWord `
                         -Value 1 -Force | Out-Null
        Write-Ok "Desktop: $($hive.TrimEnd(':'))\$PolicySubKey -> $PolicyValue = 1"
        $script:Changed = $true

        # 优先级警告：HKLM 里只要有可识别值，HKCU 会被整体忽略
        if ($TargetScope -eq 'user') {
            $hklm = Join-Path 'HKLM:' $PolicySubKey
            if (Test-Path $hklm) {
                $names = @(
                    (Get-ItemProperty -Path $hklm -ErrorAction SilentlyContinue).PSObject.Properties |
                        Where-Object { $_ -and $_.Name -notlike 'PS*' } |
                        ForEach-Object { $_.Name }
                )
                if ($names.Count -gt 0) {
                    Write-Warn2 "HKLM 下已存在策略值 ($($names -join ', '))，会完全覆盖 HKCU。请改用 -Scope machine。"
                }
            }
        }
        return $true
    }

    # 解锁：只删我们写的那个值；若键里再无其他值则连键一起删，避免残留空策略键
    if (-not (Test-Path $key)) {
        Write-Info "Desktop: $($hive.TrimEnd(':'))\$PolicySubKey 不存在，无需处理"
        return $true
    }

    $props = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue
    if ($null -eq $props.$PolicyValue) {
        Write-Info "Desktop: $PolicyValue 未设置，无需处理"
    } else {
        Remove-ItemProperty -Path $key -Name $PolicyValue -Force
        Write-Ok "Desktop: 已移除 $($hive.TrimEnd(':'))\$PolicySubKey\$PolicyValue"
        $script:Changed = $true
    }

    # 键里若已无任何值和子键，连键一并删掉，避免残留空策略键把设备标记为受管理。
    # 注意：Get-ItemProperty 对无值的键可能返回 $null，必须显式过滤，
    # 否则 @($null) 会得到长度 1 的数组，让判断失效。
    $left = @(
        (Get-ItemProperty -Path $key -ErrorAction SilentlyContinue).PSObject.Properties |
            Where-Object { $_ -and $_.Name -notlike 'PS*' } |
            ForEach-Object { $_.Name }
    )
    $subKeys = @(Get-ChildItem -Path $key -ErrorAction SilentlyContinue | Where-Object { $_ })

    if ($left.Count -eq 0 -and $subKeys.Count -eq 0) {
        try {
            Remove-Item -Path $key -Force -ErrorAction Stop
            Write-Ok "Desktop: 策略键已清空并删除（设备不再被标记为受管理）"
        } catch {
            Write-Warn2 "Desktop: 值已移除，但空键删除失败：$($_.Exception.Message)"
        }
    } else {
        Write-Info "Desktop: 保留键中其他内容（值：$($left -join ', ')；子键：$($subKeys.Count) 个）"
    }
    return $true
}

# --- CLI: ~/.claude/settings.json -------------------------------------------
function Get-CliSettingsPath {
    $dir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR }
           else { Join-Path $env:USERPROFILE '.claude' }
    Join-Path $dir 'settings.json'
}

function Read-CliSettings {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return [pscustomobject]@{} }
    $raw = Get-Content -Path $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return [pscustomobject]@{} }
    try { return $raw | ConvertFrom-Json }
    catch { throw "settings.json 不是合法 JSON，已中止以免损坏文件：$Path" }
}

function Write-CliSettings {
    param([string]$Path, $Obj)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    # 备份：原文件含 API token 等敏感内容，改动前先留一份
    if (Test-Path $Path) {
        $bak = "$Path.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item -Path $Path -Destination $bak -Force
        Write-Info "已备份原 settings.json -> $(Split-Path -Leaf $bak)"
    }

    $json = $Obj | ConvertTo-Json -Depth 100
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-CliState {
    $path = Get-CliSettingsPath
    $set = $null
    if (Test-Path $path) {
        try { $set = Read-CliSettings -Path $path } catch { }
    }
    [pscustomobject]@{
        Path      = $path
        Exists    = (Test-Path $path)
        Readable  = ($null -ne $set)
        EnvValue  = if ($set -and $set.env) { $set.env.$CliEnvVar } else { $null }
        ProcEnv   = $env:DISABLE_AUTOUPDATER
    }
}

function Set-CliLock {
    param([bool]$Enable)

    $path = Get-CliSettingsPath
    $set  = Read-CliSettings -Path $path

    if ($Enable) {
        if ($null -eq $set.env) {
            $set | Add-Member -NotePropertyName 'env' -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        if ($set.env.$CliEnvVar -eq '1') {
            Write-Info "CLI: env.$CliEnvVar 已经是 `"1`"，无需处理"
            return $true
        }
        $set.env | Add-Member -NotePropertyName $CliEnvVar -NotePropertyValue '1' -Force
        Write-CliSettings -Path $path -Obj $set
        Write-Ok "CLI: settings.json -> env.$CliEnvVar = `"1`""
        $script:Changed = $true
        return $true
    }

    if (-not $set.env -or $null -eq $set.env.$CliEnvVar) {
        Write-Info "CLI: env.$CliEnvVar 未设置，无需处理"
        return $true
    }

    $set.env.PSObject.Properties.Remove($CliEnvVar)
    # env 变成空对象就整个移掉，保持 settings.json 干净
    $envLeft = @($set.env.PSObject.Properties.Name)
    if ($envLeft.Count -eq 0) { $set.PSObject.Properties.Remove('env') }

    Write-CliSettings -Path $path -Obj $set
    Write-Ok "CLI: 已从 settings.json 移除 env.$CliEnvVar"
    $script:Changed = $true

    if ($env:DISABLE_AUTOUPDATER) {
        Write-Warn2 "当前 shell / 系统环境变量里仍有 DISABLE_AUTOUPDATER，它的优先级高于 settings.json。"
        Write-Info  "检查用户级环境变量： [Environment]::GetEnvironmentVariable('DISABLE_AUTOUPDATER','User')"
    }
    return $true
}

# --- 状态展示 ---------------------------------------------------------------
function Show-Status {
    Write-Head '当前状态'

    # Desktop
    $ds = Get-DesktopState
    $hklm = $ds | Where-Object Hive -eq 'HKLM'
    $hkcu = $ds | Where-Object Hive -eq 'HKCU'

    # 生效判定：HKLM 里有任何可识别值时，HKCU 整体被忽略
    $hklmNames = @($hklm.OtherKeys) + @(if ($null -ne $hklm.Value) { $PolicyValue })
    $effective = if ($hklmNames.Count -gt 0) { $hklm } else { $hkcu }

    Write-Host '  Claude Desktop' -ForegroundColor White
    foreach ($e in $ds) {
        $v = if ($null -eq $e.Value) { '(未设置)' } else { $e.Value }
        $tag = if ($e.Hive -eq $effective.Hive) { ' <- 生效层' } else { '' }
        Write-Host "    $($e.Hive)\$PolicySubKey : $PolicyValue = $v$tag"
    }
    if ($effective.Value -eq 1) {
        Write-Host '    => 自动更新：已禁止' -ForegroundColor Yellow
    } else {
        Write-Host '    => 自动更新：开启（默认）' -ForegroundColor Green
    }

    # CLI
    $cs = Get-CliState
    Write-Host ''
    Write-Host '  Claude Code CLI' -ForegroundColor White
    Write-Host "    $($cs.Path)"
    if (-not $cs.Exists) {
        Write-Host '    settings.json 不存在'
    } elseif (-not $cs.Readable) {
        Write-Err2 '   settings.json 无法解析（JSON 非法），锁定/解锁会拒绝写入'
    }
    $ev = if ($null -eq $cs.EnvValue) { '(未设置)' } else { "`"$($cs.EnvValue)`"" }
    Write-Host "    env.$CliEnvVar = $ev"
    if ($cs.ProcEnv) {
        Write-Warn2 "   进程环境变量 DISABLE_AUTOUPDATER=$($cs.ProcEnv)（优先级高于 settings.json）"
    }
    if ($cs.EnvValue -eq '1' -or $cs.ProcEnv) {
        Write-Host '    => 自动更新：已禁止' -ForegroundColor Yellow
    } else {
        Write-Host '    => 自动更新：开启（默认）' -ForegroundColor Green
    }
    Write-Host ''
}

function Show-Aftermath {
    param([bool]$Locked)
    if (-not $script:Changed) { Write-Host ''; Write-Info '没有任何改动。'; return }

    Write-Head '接下来'
    if ($Locked) {
        Write-Host '  1. 完全退出 Claude Desktop（托盘图标也要退出）后重新启动，策略才会读取。'
        Write-Host '  2. CLI 下次启动即生效，可用 claude doctor 确认。'
        Write-Host '  3. 从此需要手动升级：'
        Write-Host '       Desktop -> https://claude.com/download'
        Write-Host '       CLI     -> npm i -g @anthropic-ai/claude-code@latest'
        Write-Warn2 '安全与兼容性修复不再自动到达，请定期手动检查。'
    } else {
        Write-Host '  1. 重启 Claude Desktop 后恢复自动检查更新。'
        Write-Host '  2. CLI 下次启动恢复自动更新。'
    }
    Write-Host ''
}

# --- 主流程 -----------------------------------------------------------------
function Invoke-Apply {
    param([bool]$Enable, [string]$TargetScope)

    $doDesktop = -not $CliOnly
    $doCli     = -not $DesktopOnly

    Write-Head $(if ($Enable) { "禁止自动更新 (scope: $TargetScope)" }
                 else         { "恢复自动更新 (scope: $TargetScope)" })

    # Desktop 侧改注册表策略键，两个 hive 都需要管理员（Windows 保护 Policies 子树）。
    # 缺权限时只把注册表部分交给提权子进程，CLI 部分仍在当前用户身份下完成。
    if ($doDesktop) {
        if ((Test-Admin) -or $NoElevate) {
            [void](Set-DesktopLock -Enable $Enable -TargetScope $TargetScope)
        } else {
            $act = if ($Enable) { 'lock' } else { 'unlock' }
            if (Invoke-Elevated -ElevAction $act -ElevScope $TargetScope) {
                Write-Ok 'Desktop: 注册表改动已由提权进程完成。'
            }
        }
    }

    if ($doCli) {
        try { [void](Set-CliLock -Enable $Enable) }
        catch { Write-Err2 $_.Exception.Message }
    }

    # 提权子进程只负责改动，状态汇总留给父进程输出，避免重复
    if (-not $LogFile) {
        Show-Aftermath -Locked $Enable
        Show-Status
    }
}

function Invoke-Menu {
    while ($true) {
        Write-Host ''
        Write-Host '=== Claude 自动更新控制 ===' -ForegroundColor Cyan
        Write-Host '  同时覆盖 Claude Desktop 与 Claude Code CLI'
        $adminTag = if (Test-Admin) { '是' } else { '否' }
        Write-Info "管理员权限：$adminTag（写 HKLM 需要）"
        Write-Host ''
        Write-Host '  1) 查看当前状态                      (无需权限)'

        Write-Host '  2) 禁止自动更新 - 当前用户 (HKCU)    [需管理员]'
        Write-Host '       Desktop: HKCU\SOFTWARE\Policies\Claude\disableAutoUpdates = 1' -ForegroundColor DarkGray
        Write-Host '       CLI:     settings.json -> env.DISABLE_AUTOUPDATER = "1"（先备份）' -ForegroundColor DarkGray
        Write-Host '       范围: 仅当前 Windows 账户；HKLM 有策略值时会整体覆盖 HKCU' -ForegroundColor DarkGray

        Write-Host '  3) 禁止自动更新 - 整台机器 (HKLM)    [需管理员]'
        Write-Host '       Desktop: HKLM\SOFTWARE\Policies\Claude\disableAutoUpdates = 1' -ForegroundColor DarkGray
        Write-Host '       CLI:     同上；settings.json 在用户目录，只能改当前账户那份' -ForegroundColor DarkGray
        Write-Host '       范围: 机器上所有账户的 Desktop；优先级高于 HKCU' -ForegroundColor DarkGray

        Write-Host '  4) 恢复自动更新 - 当前用户 (HKCU)    [需管理员]'
        Write-Host '       Desktop: 删 HKCU 下 disableAutoUpdates；键内无其他值则连键删掉' -ForegroundColor DarkGray
        Write-Host '       CLI:     从 settings.json 移除 env.DISABLE_AUTOUPDATER' -ForegroundColor DarkGray
        Write-Host '       注意: HKLM 单独设过的话还需再执行 5，否则仍是禁止状态' -ForegroundColor DarkGray

        Write-Host '  5) 恢复自动更新 - 整台机器 (HKLM)    [需管理员]'
        Write-Host '       Desktop: 删 HKLM 下 disableAutoUpdates；空策略键一并清理' -ForegroundColor DarkGray
        Write-Host '       CLI:     同 4（settings.json 始终是当前用户那一份）' -ForegroundColor DarkGray
        Write-Host '       注意: HKCU 单独设过的话还需再执行 4' -ForegroundColor DarkGray

        Write-Host '  6) 只处理 CLI（改 settings.json）    (无需权限)'
        Write-Host '  7) 只恢复 CLI                        (无需权限)'
        Write-Host '  q) 退出'
        Write-Host ''
        $c = Read-Host '请选择'

        switch ($c) {
            '1' { Show-Status }
            '2' { Invoke-Apply -Enable $true  -TargetScope 'user' }
            '3' { Invoke-Apply -Enable $true  -TargetScope 'machine' }
            '4' { Invoke-Apply -Enable $false -TargetScope 'user' }
            '5' { Invoke-Apply -Enable $false -TargetScope 'machine' }
            '6' { try { [void](Set-CliLock -Enable $true);  Show-Aftermath -Locked $true;  Show-Status } catch { Write-Err2 $_.Exception.Message } }
            '7' { try { [void](Set-CliLock -Enable $false); Show-Aftermath -Locked $false; Show-Status } catch { Write-Err2 $_.Exception.Message } }
            'q' { return }
            'Q' { return }
            default { Write-Warn2 '无效选项' }
        }
        $script:Changed = $false
    }
}

switch ($Action) {
    'status' { Show-Status }
    'lock'   { Invoke-Apply -Enable $true  -TargetScope $Scope }
    'unlock' { Invoke-Apply -Enable $false -TargetScope $Scope }
    'menu'   { Invoke-Menu }
}

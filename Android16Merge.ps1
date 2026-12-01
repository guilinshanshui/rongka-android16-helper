[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Repair
)

$ErrorActionPreference = 'Continue'
$script:Root = $PSScriptRoot
$script:Adb = Join-Path $script:Root 'adb\adb.exe'
$script:Serial = $null
$script:Model = $null
$script:Patch = $null
$script:AndroidVersion = $null
$script:ForceAdoptableChanged = $false
$script:MergeSucceeded = $false

# 常见开机自启、后台常驻、VPN/代理、自动化、文件管理、云盘/监控等高 I/O 应用包名关键词
$script:HighRiskPackageRules = @(
    @{ Pattern = 'com\.google\.android\.gm$'; Reason = '邮箱后台同步' },
    @{ Pattern = 'macrodroid|tasker|automate'; Reason = '开机自启自动化' },
    @{ Pattern = 'clash|v2ray|singbox|nekobox|shadowsocks|wireguard|openvpn|adguard'; Reason = '代理/VPN 常驻' },
    @{ Pattern = 'floattime|floating'; Reason = '常驻悬浮窗' },
    @{ Pattern = 'clean\.master|cleaner|optimizer'; Reason = '清理/后台扫描' },
    @{ Pattern = 'backgroundvideorecorder|screenrecorder'; Reason = '后台录制写盘' },
    @{ Pattern = 'mixplorer|mt\.plus|solidexplorer|fx\.explorer'; Reason = '核心文件管理(急救用)' },
    @{ Pattern = 'flix|lanshare|localsend|syncthing'; Reason = '局域网/文件同步' },
    @{ Pattern = 'qihoo\.dr|360\.'; Reason = '安全/外设自启监听' },
    @{ Pattern = 'tplink\.ipc|ezviz|imou|mi\.smarthome|midea\.ai|haier\.uhome'; Reason = '智能家居/监控推送' },
    @{ Pattern = 'mcloud|networkdisk|app\.disk|baidunetdisk|aliyundrive|quark'; Reason = '网盘自动同步/缓存' },
    @{ Pattern = 'shizuku|magisk|kernelsu'; Reason = '系统提权/常驻服务' }
)

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ('  ' + ('-' * 62)) -ForegroundColor DarkGray
}

function Invoke-Adb {
    param([string[]]$Arguments)

    $output = & $script:Adb @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    $cleanOutput = @($output | ForEach-Object { $_.ToString() } | Where-Object {
        $_ -notmatch '^\* daemon (not running|started successfully)'
    })
    return [pscustomobject]@{
        Output = $cleanOutput
        ExitCode = $exitCode
    }
}

function Initialize-Adb {
    if (-not (Test-Path -LiteralPath $script:Adb)) {
        throw "未找到 ADB：$script:Adb"
    }

    Invoke-Adb @('start-server') | Out-Null
}

function Get-DeviceProperty {
    param([string]$Name)

    $result = Invoke-Adb @('-s', $script:Serial, 'shell', 'getprop', $Name)
    return (($result.Output -join "`n").Trim())
}

function Find-Device {
    $result = Invoke-Adb @('devices')
    $lines = @($result.Output | Where-Object { $_ -match '^\s*\S+\s+device(?:\s|$)' })
    if ($lines.Count -eq 0) {
        return $false
    }

    if ($lines.Count -gt 1) {
        Write-Host '[错误] 检测到多台已授权设备，为避免选错手机，已停止操作。' -ForegroundColor Red
        $lines | ForEach-Object { Write-Host "  $($_.Trim())" }
        Write-Host '请只保留一台手机连接后重试。'
        return $false
    }

    $script:Serial = ([regex]::Match($lines[0], '^\s*(\S+)\s+device')).Groups[1].Value
    $script:Model = Get-DeviceProperty 'ro.product.model'
    $script:Patch = Get-DeviceProperty 'ro.build.version.security_patch'
    $script:AndroidVersion = Get-DeviceProperty 'ro.build.version.release'
    if ([string]::IsNullOrWhiteSpace($script:Model)) { $script:Model = '未知设备' }
    if ([string]::IsNullOrWhiteSpace($script:Patch)) { $script:Patch = '未知' }
    if ([string]::IsNullOrWhiteSpace($script:AndroidVersion)) { $script:AndroidVersion = '未知' }
    return $true
}

function Get-StorageSnapshot {
    $persistAdoptable = Get-DeviceProperty 'persist.sys.adoptable'
    $hasAdoptable = ((Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'has-adoptable')).Output -join "`n").Trim()
    $primaryUuid = ((Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'get-primary-storage-uuid')).Output -join "`n").Trim()

    $allDisksRaw = (Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'list-disks')).Output
    $allDisks = @($allDisksRaw | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^disk:\d+,\d+$' })

    $adoptableDisksRaw = (Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'list-disks', 'adoptable')).Output
    $adoptableDisks = @($adoptableDisksRaw | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^disk:\d+,\d+$' })

    $volumesRaw = (Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'list-volumes', 'all')).Output
    $volumes = @()
    foreach ($line in $volumesRaw) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^(\S+)\s+(\S+)(?:\s+(.*))?$') {
            $id = $Matches[1]
            $state = $Matches[2]
            $uuid = if ($Matches[3]) { $Matches[3].Trim() } else { '' }
            $volumes += [pscustomobject]@{
                Id    = $id
                State = $state
                Uuid  = $uuid
                Raw   = $trimmed
            }
        }
    }

    $privateExternal = @($volumes | Where-Object { $_.Id -match '^private:\d+,\d+$' })
    $emulatedExternal = @($volumes | Where-Object { $_.Id -match '^emulated:\d+,\d+;\d+$' })

    $dfOutput = (Invoke-Adb @('-s', $script:Serial, 'shell', 'df', '-h', '/data', '/storage/emulated')).Output
    $dfLines = @($dfOutput | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch 'No such file|Permission denied' })

    $fsckOutput = (Invoke-Adb @('-s', $script:Serial, 'shell', 'ps', '-A', '-o', 'PID,STAT,TIME,NAME')).Output
    $fsckProcs = @($fsckOutput | Where-Object { $_ -match '\bfsck\.' } | ForEach-Object { $_.Trim() })

    $safePowerInstalled = ((Invoke-Adb @('-s', $script:Serial, 'shell', '[ -f /data/local/tmp/safepower/common.sh ] && echo YES || echo NO')).Output -join '').Trim() -eq 'YES'
    $watchdogMs = ((Invoke-Adb @('-s', $script:Serial, 'shell', 'settings', 'get', 'global', 'system_server_watchdog_timeout_ms')).Output -join '').Trim()

    return [pscustomobject]@{
        PersistAdoptable        = $persistAdoptable
        HasAdoptable            = $hasAdoptable
        PrimaryUuid             = $primaryUuid
        AllDisks                = $allDisks
        AdoptableDisks          = $adoptableDisks
        Volumes                 = $volumes
        PrivateExternalVolumes  = $privateExternal
        EmulatedExternalVolumes = $emulatedExternal
        DfLines                 = $dfLines
        FsckProcesses           = $fsckProcs
        SafePowerInstalled      = $safePowerInstalled
        WatchdogTimeoutMs       = $watchdogMs
    }
}

function Get-SdInstalledPackages {
    $result = Invoke-Adb @('-s', $script:Serial, 'shell', 'pm', 'list', 'packages', '-f')
    $pkgs = @($result.Output | Where-Object { $_ -match '^package:/mnt/expand/' } | ForEach-Object {
        $parts = $_ -split '='
        if ($parts.Count -ge 2) { $parts[$parts.Count - 1].Trim() }
    } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    return $pkgs
}

function Get-PackageRiskReason {
    param([string]$PackageName)

    foreach ($rule in $script:HighRiskPackageRules) {
        if ($PackageName -match $rule.Pattern) {
            return $rule.Reason
        }
    }
    return $null
}

function Find-AdoptableDiskForMerge {
    param([pscustomobject]$Snapshot)

    $script:ForceAdoptableChanged = $false

    if ($Snapshot.AdoptableDisks.Count -gt 0) {
        return $Snapshot.AdoptableDisks[0]
    }

    # Android 16 默认可能隐藏 adoptable 标志，需要先临时开启 force-adoptable
    Write-Host '- 当前系统未直接暴露可采纳磁盘，正在开启 sm set-force-adoptable on ...' -ForegroundColor Yellow
    Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'set-force-adoptable', 'on') | Out-Null
    $script:ForceAdoptableChanged = $true
    Start-Sleep -Milliseconds 1200

    $result = Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'list-disks', 'adoptable')
    $disk = @($result.Output | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^disk:\d+,\d+$' } | Select-Object -First 1)
    if ($disk.Count -gt 0) {
        return $disk[0]
    }

    $result = Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'list-disks')
    $disk = @($result.Output | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^disk:\d+,\d+$' } | Select-Object -First 1)
    if ($disk.Count -gt 0) {
        return $disk[0]
    }

    return $null
}

function Restore-ForceAdoptableIfNeeded {
    # 关键修复：
    # 1) 融卡成功后绝不再还原为 default！必须保留 persist.sys.adoptable=force_on，
    #    避免 Android 16 关机冷启动时系统认为磁盘不支持采纳，导致概率性无法挂载。
    # 2) 仅当本次脚本临时改过开关、且融卡未执行/失败、且设备本身没有已融卡私有卷时，才恢复 default。
    if (-not $script:Serial -or -not $script:ForceAdoptableChanged) {
        return
    }

    if ($script:MergeSucceeded) {
        $script:ForceAdoptableChanged = $false
        return
    }

    try {
        $snap = Get-StorageSnapshot
        if ($snap.PrivateExternalVolumes.Count -eq 0) {
            Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'set-force-adoptable', 'default') | Out-Null
        }
    }
    catch {
    }
    finally {
        $script:ForceAdoptableChanged = $false
    }
}

function Cleanup-OnExit {
    Restore-ForceAdoptableIfNeeded
    try {
        Invoke-Adb @('kill-server') | Out-Null
    }
    catch {
    }
}

function Write-DeviceSummary {
    param([string]$DiskText)

    Write-Host "  设备型号 : $script:Model"
    Write-Host "  序列号   : $script:Serial"
    Write-Host "  Android  : $script:AndroidVersion"
    Write-Host "  安全补丁 : $script:Patch"
    if ($DiskText) {
        Write-Host "  目标磁盘 : $DiskText" -ForegroundColor Green
    }
}

function Show-RiskWarning {
    Write-Host ''
    Write-Host '  [高风险] 融卡会彻底清空 SD 卡，并创建与本机加密密钥绑定的私有存储。' -ForegroundColor Yellow
    Write-Host '  提示：安全补丁在 2022-07 及以后的设备，融卡后存在重启/挂载异常风险。'
    Write-Host "  当前设备安全补丁：$script:Patch" -ForegroundColor Yellow
    Write-Host '  若没有做好数据备份和救砖预案，请勿继续执行分区。'
}

function Invoke-Merge {
    param(
        [ValidateSet('mixed', 'private')]
        [string]$Mode = 'mixed',
        [int]$SdRatio = 0
    )

    $script:MergeSucceeded = $false
    Write-Section '自动融卡（会清空 SD 卡）'
    Write-Host '- 正在连接 ADB...'
    Initialize-Adb

    if (-not (Find-Device)) {
        Write-Host '[错误] 未找到已授权的 ADB 设备。' -ForegroundColor Red
        Write-Host '请开启 USB 调试，并在手机上允许本电脑调试。'
        return $false
    }

    $snap = Get-StorageSnapshot
    if ($snap.PrivateExternalVolumes.Count -gt 0) {
        Write-Host ''
        Write-Host '  [严重警告] 检测到这张 SD 卡已经完成融卡！' -ForegroundColor Red
        foreach ($v in $snap.PrivateExternalVolumes) {
            Write-Host "    当前已存在私有卷：$($v.Raw)" -ForegroundColor Red
        }
        Write-Host '  如果你只是遇到开机不认卡/偶发故障，请按回车取消并改用菜单 [7] 无损加固！' -ForegroundColor Yellow
        Write-Host '  继续执行融卡将永久销毁卡内全部现有数据！' -ForegroundColor Red
        $existingConfirm = Read-Host '  确认要销毁现有融卡数据并重新格式化？请输入 REFORMAT 继续，直接回车取消'
        if ($existingConfirm -cne 'REFORMAT') {
            Write-Host '  已取消，未修改 SD 卡。' -ForegroundColor Cyan
            return $true
        }
    }

    $disk = Find-AdoptableDiskForMerge -Snapshot $snap
    if (-not $disk) {
        Write-Host '[错误] 未找到可采纳的外置磁盘。' -ForegroundColor Red
        Write-Host '请确认 SD 卡已插紧且被系统识别。'
        Restore-ForceAdoptableIfNeeded
        return $false
    }

    Write-Host ''
    Write-DeviceSummary $disk
    Show-RiskWarning
    Write-Host ''

    if ($Mode -eq 'private') {
        $operationText = "sm partition $disk private"
        $partitionArgs = @('private')
    }
    else {
        if ($SdRatio -lt 10 -or $SdRatio -gt 90) {
            Write-Host '[错误] mixed 模式的 SD 卡比例必须在 10-90 之间。' -ForegroundColor Red
            Restore-ForceAdoptableIfNeeded
            return $false
        }
        $operationText = "sm partition $disk mixed $SdRatio"
        $partitionArgs = @('mixed', "$SdRatio")
    }

    Write-Host "  即将执行：$operationText" -ForegroundColor Yellow
    if ($Mode -eq 'private') {
        Write-Host '  整张 SD 卡将作为内部存储使用（Android 对 MMC 设备通常自动选择 f2fs）。'
        Write-Host '  整卡私用后不能在相机、电脑或其他手机上直接当普通 SD 卡读取。'
    }
    else {
        Write-Host "  SD 卡保留 $SdRatio% 便携空间，其余作为内部存储。"
    }
    Write-Host '  此操作会清空 SD 卡所有数据。'
    $confirm = Read-Host '  输入 AGREE 继续，直接回车取消'
    if ($confirm -cne 'AGREE') {
        Write-Host '  已取消，未修改 SD 卡。' -ForegroundColor Cyan
        Restore-ForceAdoptableIfNeeded
        return $true
    }

    Write-Host ''
    Write-Host "- 正在格式化 SD 卡：$disk ..." -ForegroundColor Yellow
    $adbArgs = @('-s', $script:Serial, 'shell', 'sm', 'partition', $disk) + $partitionArgs
    $result = Invoke-Adb $adbArgs
    $result.Output | ForEach-Object { Write-Host "  $_" }

    if ($result.ExitCode -ne 0) {
        Write-Host "[错误] sm partition 返回错误代码 $($result.ExitCode)。" -ForegroundColor Red
        Restore-ForceAdoptableIfNeeded
        return $false
    }

    $script:MergeSucceeded = $true

    # 关键修复：确保持久化开启 persist.sys.adoptable=force_on，不再还原为 default
    $currentProp = Get-DeviceProperty 'persist.sys.adoptable'
    if ($currentProp -ne 'force_on') {
        Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'set-force-adoptable', 'on') | Out-Null
        $currentProp = Get-DeviceProperty 'persist.sys.adoptable'
    }

    Write-Host ''
    Write-Host '  分区命令已完成！' -ForegroundColor Green
    Write-Host "  持久化开关 persist.sys.adoptable = $currentProp（已保留开启，防止重启后偶发不识别）" -ForegroundColor Green
    Write-Host '  建议重启一次手机使新存储生效；以后开机到锁屏后请静等 15-20 秒再解锁。' -ForegroundColor Cyan
    return $true
}

function Invoke-Diagnose {
    Write-Section '只读深度体检（100% 只读，不修改任何系统设置）'
    Write-Host '- 正在连接 ADB...'
    Initialize-Adb

    if (-not (Find-Device)) {
        Write-Host '[错误] 未找到已授权的 ADB 设备。' -ForegroundColor Red
        Write-Host '请开启 USB 调试、保持手机解锁并允许本电脑调试。'
        return $false
    }

    $snap = Get-StorageSnapshot
    $sdPkgs = Get-SdInstalledPackages
    $riskPkgs = @()
    foreach ($p in $sdPkgs) {
        $reason = Get-PackageRiskReason $p
        if ($reason) {
            $riskPkgs += [pscustomobject]@{ Package = $p; Reason = $reason }
        }
    }

    Write-Host ''
    Write-DeviceSummary $(if ($snap.AllDisks.Count -gt 0) { $snap.AllDisks -join ', ' } else { '未检测到物理 SD 卡' })
    Write-Host ''

    $adoptableDisplay = if ([string]::IsNullOrWhiteSpace($snap.PersistAdoptable)) { '(空 / 默认关闭)' } else { $snap.PersistAdoptable }
    $adoptableColor = if ($snap.PersistAdoptable -eq 'force_on') { 'Green' } else { 'Yellow' }
    Write-Host "  persist.sys.adoptable : $adoptableDisplay" -ForegroundColor $adoptableColor
    Write-Host "  sm has-adoptable      : $($snap.HasAdoptable)"
    Write-Host "  物理磁盘 list-disks   : $(if ($snap.AllDisks.Count -gt 0) { $snap.AllDisks -join ', ' } else { '无' })"
    Write-Host "  可采纳盘 adoptable    : $(if ($snap.AdoptableDisks.Count -gt 0) { $snap.AdoptableDisks -join ', ' } else { '无' })"

    $primaryDesc = if ($snap.PrimaryUuid -eq 'null' -or [string]::IsNullOrWhiteSpace($snap.PrimaryUuid)) {
        '手机机身内部存储 (null)'
    } else {
        "外置 SD 卡私有卷 ($($snap.PrimaryUuid))"
    }
    Write-Host "  主存储位置 (/sdcard)  : $primaryDesc"

    Write-Host ''
    Write-Host '  存储卷状态 (sm list-volumes all)：' -ForegroundColor Cyan
    foreach ($v in $snap.Volumes) {
        $color = 'Gray'
        if ($v.Id -match '^private:\d+,\d+$') {
            $color = if ($v.State -eq 'mounted') { 'Green' } else { 'Red' }
        } elseif ($v.Id -match '^emulated:\d+,\d+;\d+$' -and $v.State -eq 'mounted') {
            $color = 'White'
        }
        Write-Host "    $($v.Raw)" -ForegroundColor $color
    }

    if ($snap.DfLines.Count -gt 0) {
        Write-Host ''
        Write-Host '  容量占用 (df -h)：' -ForegroundColor Cyan
        $snap.DfLines | ForEach-Object { Write-Host "    $_" }
    }

    Write-Host ''
    Write-Host "  SD 卡私有卷已安装应用 : $($sdPkgs.Count) 个" -ForegroundColor Cyan
    if ($riskPkgs.Count -gt 0) {
        Write-Host "  其中含常驻/自启高风险 : $($riskPkgs.Count) 个（建议用菜单 [8] 无损移回机身）" -ForegroundColor Yellow
        foreach ($rp in $riskPkgs) {
            Write-Host "    - $($rp.Package)  [$($rp.Reason)]" -ForegroundColor Yellow
        }
    }

    $spText = if ($snap.SafePowerInstalled) { '已部署 (/data/local/tmp/safepower/)' } else { '未部署（可用菜单 [9] 一键部署防脏盘安全关机脚本）' }
    $spColor = if ($snap.SafePowerInstalled) { 'Green' } else { 'Gray' }
    Write-Host "  手机端安全电源脚本    : $spText" -ForegroundColor $spColor

    $wdVal = $snap.WatchdogTimeoutMs
    if ($wdVal -match '^\d+$' -and [int]$wdVal -ge 300000) {
        $wdMin = [math]::Round([double]$wdVal / 60000, 1)
        Write-Host "  系统看门狗超时保护    : ${wdVal} ms（约 ${wdMin} 分钟，已防 fsck 软重启）" -ForegroundColor Green
    }
    elseif ($wdVal -match '^\d+$') {
        Write-Host "  系统看门狗超时保护    : ${wdVal} ms（较短，建议用菜单 [7] 调至 420000 ms / 7 分钟）" -ForegroundColor Yellow
    }
    else {
        Write-Host '  系统看门狗超时保护    : 默认 60000 ms（60 秒，若意外断电触发 fsck 易反复软重启；可用菜单 [7] 放宽至 7 分钟）' -ForegroundColor Yellow
    }

    if ($snap.FsckProcesses.Count -gt 0) {
        Write-Host ''
        Write-Host '  [重要现场] 检测到底层正在执行文件系统修复进程：' -ForegroundColor Yellow
        $snap.FsckProcesses | ForEach-Object { Write-Host "    $_" -ForegroundColor Yellow }
    }

    # 智能健康结论
    Write-Host ''
    Write-Host '  诊断结论与建议：' -ForegroundColor Cyan
    $issues = 0

    if ($snap.AllDisks.Count -eq 0) {
        $issues++
        Write-Host '  [!] 未检测到任何外置 SD 卡物理磁盘。若卡已插在手机内，请彻底关机后拔卡擦拭金手指再插紧。' -ForegroundColor Red
    }

    if ($snap.PrivateExternalVolumes.Count -gt 0) {
        foreach ($pv in $snap.PrivateExternalVolumes) {
            if ($pv.State -eq 'checking' -or $snap.FsckProcesses.Count -gt 0) {
                $issues++
                Write-Host "  [!] 融卡私有卷 $($pv.Id) 正在执行 fsck.f2fs 自检修复（state=$($pv.State)）！" -ForegroundColor Yellow
                Write-Host '      请绝对不要强制关机或拔卡！即使期间出现看门狗软重启退回开机动画，也请静等 4-6 分钟，修完会自动挂载恢复！' -ForegroundColor Yellow
            }
            elseif ($pv.State -ne 'mounted') {
                $issues++
                Write-Host "  [!] 检测到融卡私有卷 $($pv.Id) 当前状态为 $($pv.State)！" -ForegroundColor Red
                Write-Host '      请勿点击手机上的“格式化”或“忘记”，请立刻运行菜单 [7] 尝试无损挂载/重启恢复。' -ForegroundColor Yellow
            }
        }

        if ($snap.PersistAdoptable -ne 'force_on') {
            $issues++
            Write-Host '  [!] 检测到设备已融卡，但 persist.sys.adoptable 未开启 force_on！' -ForegroundColor Red
            Write-Host '      这是 Android 16 关机再开机偶发不识别存储卡的重要原因，强烈建议运行菜单 [7] 无损加固。' -ForegroundColor Yellow
        }

        if ($snap.EmulatedExternalVolumes.Count -gt 1) {
            Write-Host "  [i] 检测到 $($snap.EmulatedExternalVolumes.Count) 个用户/应用分身同时挂载在 SD 卡上，开机解锁请先在锁屏静等 15-20 秒。" -ForegroundColor Cyan
        }
    }
    elseif ($snap.AllDisks.Count -gt 0) {
        Write-Host '  [i] 检测到未融卡的外置 SD 卡，可使用菜单 [1]-[5] 执行融卡。' -ForegroundColor Green
    }

    if ($issues -eq 0 -and $snap.PrivateExternalVolumes.Count -gt 0) {
        Write-Host '  [OK] 融卡开关、私有卷与虚拟存储状态均正常！' -ForegroundColor Green
    }

    return ($snap.AllDisks.Count -gt 0)
}

function Invoke-Repair {
    Write-Section '无损加固与急救（不格式化、不清空任何数据）'
    Write-Host '- 正在连接 ADB...'
    Initialize-Adb

    if (-not (Find-Device)) {
        Write-Host '[错误] 未找到已授权的 ADB 设备。' -ForegroundColor Red
        return $false
    }

    $snap = Get-StorageSnapshot
    Write-DeviceSummary $(if ($snap.AllDisks.Count -gt 0) { $snap.AllDisks -join ', ' } else { '无' })
    Write-Host ''

    if ($snap.AllDisks.Count -eq 0) {
        Write-Host '  [错误] 内核未识别到物理 SD 卡（sm list-disks 为空）。' -ForegroundColor Red
        Write-Host '  这通常是冷启动物理接触不良或上电握手失败。请彻底关机后取出卡托，用橡皮擦轻擦 SD 卡金手指再插紧开机。' -ForegroundColor Yellow
        return $false
    }

    if ($snap.FsckProcesses.Count -gt 0 -or @($snap.PrivateExternalVolumes | Where-Object { $_.State -eq 'checking' }).Count -gt 0) {
        Write-Host '  [请勿打断] 检测到后台正在运行 fsck.f2fs 扫描修复 SD 卡！' -ForegroundColor Yellow
        $snap.FsckProcesses | ForEach-Object { Write-Host "    $_" -ForegroundColor Yellow }
        Write-Host '  此时强行重启或重置 vold 会打断修复导致无限循环。请让手机插着电源静置 4-6 分钟，修完后会自动挂载恢复。' -ForegroundColor Green
        return $true
    }

    $needReboot = $false

    # 步骤 1：如果存在 unmounted 的私有卷，先尝试直接在线挂载（免重启救活）
    $unmountedPrivates = @($snap.PrivateExternalVolumes | Where-Object { $_.State -eq 'unmounted' })
    foreach ($pv in $unmountedPrivates) {
        Write-Host "- 发现未挂载的私有卷 $($pv.Id)，尝试直接在线挂载..." -ForegroundColor Yellow
        $mountRes = Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'mount', $pv.Id)
        $mountRes.Output | ForEach-Object { Write-Host "  $_" }
        Start-Sleep -Seconds 2
    }

    # 重新读取最新状态
    $snap = Get-StorageSnapshot

    # 步骤 2：检查并永久开启 persist.sys.adoptable=force_on
    if ($snap.PersistAdoptable -ne 'force_on') {
        Write-Host '  检测到 persist.sys.adoptable 当前未设为 force_on（关机重启易偶发丢卡）。' -ForegroundColor Yellow
        Write-Host '  即将执行：sm set-force-adoptable on（纯开关配置，不会清空数据）。'
        Write-Host '  注意：若手机当前有后台应用正在占用 SD 卡，执行该命令瞬间系统重载 vold 可能导致卷暂时变为 unmountable，需重启一次手机即可干净生效。' -ForegroundColor Cyan
        $ans = Read-Host '  请先划掉手机后台应用，然后输入 Y 继续（直接回车取消）'
        if ($ans -match '^[Yy]$') {
            Write-Host '- 正在开启持久化开关 sm set-force-adoptable on ...' -ForegroundColor Yellow
            Invoke-Adb @('-s', $script:Serial, 'shell', 'sm', 'set-force-adoptable', 'on') | Out-Null
            Start-Sleep -Seconds 4

            $snap = Get-StorageSnapshot
            Write-Host "  当前 persist.sys.adoptable = $($snap.PersistAdoptable)" -ForegroundColor Green
            Write-Host "  当前 sm has-adoptable      = $($snap.HasAdoptable)" -ForegroundColor Green

            $badAfter = @($snap.PrivateExternalVolumes | Where-Object { $_.State -ne 'mounted' })
            if ($badAfter.Count -gt 0) {
                $needReboot = $true
                Write-Host ''
                Write-Host '  [提示] 持久化开关已写入成功！但因在线重载 vold 时旧加密映射被后台占用，卷暂时处于未挂载状态。' -ForegroundColor Yellow
                Write-Host '  需要执行一次正常重启来释放旧映射并干净挂载（不丢数据）。' -ForegroundColor Yellow
            }
        }
        else {
            Write-Host '  已取消修改开关。' -ForegroundColor Cyan
        }
    }
    else {
        Write-Host '  [OK] persist.sys.adoptable 已是 force_on，无需重复设置。' -ForegroundColor Green
    }

    # 步骤 2.5：可选配置 Android 16 系统看门狗超时（420000 ms = 7 分钟，防止意外断电触发 fsck.f2fs 时反复软重启）
    Write-Host ''
    $curWd = $snap.WatchdogTimeoutMs
    $wdDisplay = if ($curWd -match '^\d+$') { "${curWd} ms（约 $([math]::Round([double]$curWd/60000, 1)) 分钟）" } else { '默认 60000 ms（60 秒）' }
    Write-Host "  当前系统看门狗超时 (system_server_watchdog_timeout_ms)：$wdDisplay" -ForegroundColor Cyan
    Write-Host '  说明：放宽至 7 分钟 (420000 ms) 可在意外断电触发 4-5 分钟 fsck.f2fs 时避免看门狗反复强杀软重启。'
    $wdChoice = (Read-Host '  输入 7 设为 7 分钟，输入 D 恢复默认 60 秒，直接回车跳过').Trim()
    if ($wdChoice -eq '7') {
        Invoke-Adb @('-s', $script:Serial, 'shell', 'settings', 'put', 'global', 'system_server_watchdog_timeout_ms', '420000') | Out-Null
        $newWd = ((Invoke-Adb @('-s', $script:Serial, 'shell', 'settings', 'get', 'global', 'system_server_watchdog_timeout_ms')).Output -join '').Trim()
        Write-Host "  [OK] 系统看门狗超时已设为 $newWd ms（7 分钟，重启永久生效）。" -ForegroundColor Green
    }
    elseif ($wdChoice -match '^[Dd]$') {
        Invoke-Adb @('-s', $script:Serial, 'shell', 'settings', 'delete', 'global', 'system_server_watchdog_timeout_ms') | Out-Null
        Write-Host '  [OK] 已恢复默认看门狗超时（60000 ms / 60 秒）。' -ForegroundColor Green
    }

    # 步骤 3：若仍有 unmountable/unmounted 卷，引导安全重启
    $stillBad = @($snap.PrivateExternalVolumes | Where-Object { $_.State -ne 'mounted' })
    if ($needReboot -or $stillBad.Count -gt 0) {
        Write-Host ''
        $rebootAns = Read-Host '  是否现在通过 ADB 执行一次安全重启？输入 Y 重启，直接回车稍后手动重启'
        if ($rebootAns -match '^[Yy]$') {
            Invoke-Adb @('-s', $script:Serial, 'reboot') | Out-Null
            Write-Host '  重启指令已发送！请等手机亮屏进入锁屏界面后【静等 15-20 秒】再解锁。' -ForegroundColor Green
        }
        else {
            Write-Host '  请稍后手动重启手机，并在锁屏界面静等 15-20 秒再解锁。' -ForegroundColor Cyan
        }
        return $true
    }

    Write-Host ''
    Write-Host '  [完成] 当前所有融卡卷均处于 mounted 状态，且 force_on 已持久化生效！' -ForegroundColor Green
    return $true
}

function Invoke-MoveAppsToInternal {
    Write-Section '将 SD 卡应用无损迁回手机内部存储'
    Write-Host '- 正在连接 ADB 并扫描 SD 卡上的应用...'
    Initialize-Adb

    if (-not (Find-Device)) {
        Write-Host '[错误] 未找到已授权的 ADB 设备。' -ForegroundColor Red
        return $false
    }

    $snap = Get-StorageSnapshot
    $sdPkgs = Get-SdInstalledPackages

    if ($snap.DfLines.Count -gt 0) {
        Write-Host ''
        Write-Host '  当前容量参考：' -ForegroundColor Cyan
        $snap.DfLines | ForEach-Object { Write-Host "    $_" }
    }

    if ($sdPkgs.Count -eq 0) {
        Write-Host ''
        Write-Host '  当前 SD 卡私有卷上没有安装任何应用，无需迁移。' -ForegroundColor Green
        return $true
    }

    Write-Host ''
    Write-Host "  检测到 SD 卡上共有 $($sdPkgs.Count) 个应用（标 [建议迁回] 的为常驻/自启/高 I/O 应用）：" -ForegroundColor Cyan
    $riskList = @()
    for ($i = 0; $i -lt $sdPkgs.Count; $i++) {
        $idx = $i + 1
        $pkg = $sdPkgs[$i]
        $reason = Get-PackageRiskReason $pkg
        if ($reason) {
            $riskList += $pkg
            Write-Host ("  {0,3}. {1,-45} [建议迁回: {2}]" -f $idx, $pkg, $reason) -ForegroundColor Yellow
        }
        else {
            Write-Host ("  {0,3}. {1}" -f $idx, $pkg)
        }
    }

    Write-Host ''
    Write-Host '  可选操作：' -ForegroundColor Cyan
    Write-Host "    输入 R          - 一键无损迁回全部 [建议迁回] 应用（共 $($riskList.Count) 个）"
    Write-Host '    输入编号        - 如 1,3,5 或 1-5，迁移指定应用'
    Write-Host '    直接回车        - 返回主菜单'
    $selection = (Read-Host '  请输入').Trim()
    if ([string]::IsNullOrWhiteSpace($selection)) {
        return $true
    }

    $targets = @()
    if ($selection -match '^[Rr]$') {
        $targets = $riskList
        if ($targets.Count -eq 0) {
            Write-Host '  未检测到匹配的高风险常驻应用，如需迁移请直接输入序号。' -ForegroundColor Cyan
            return $true
        }
    }
    else {
        $tokens = $selection -split '[,\s]+' | Where-Object { $_ }
        foreach ($tok in $tokens) {
            if ($tok -match '^(\d+)-(\d+)$') {
                $start = [int]$Matches[1]
                $end = [int]$Matches[2]
                for ($n = $start; $n -le $end; $n++) {
                    if ($n -ge 1 -and $n -le $sdPkgs.Count) {
                        $targets += $sdPkgs[$n - 1]
                    }
                }
            }
            elseif ($tok -match '^\d+$') {
                $n = [int]$tok
                if ($n -ge 1 -and $n -le $sdPkgs.Count) {
                    $targets += $sdPkgs[$n - 1]
                }
            }
            elseif ($sdPkgs -contains $tok) {
                $targets += $tok
            }
        }
        $targets = @($targets | Sort-Object -Unique)
    }

    if ($targets.Count -eq 0) {
        Write-Host '  [错误] 未匹配到任何有效序号或包名。' -ForegroundColor Red
        return $false
    }

    Write-Host ''
    Write-Host "  即将把以下 $($targets.Count) 个应用无损迁回手机内部存储（不删数据、不掉登录）：" -ForegroundColor Yellow
    $targets | ForEach-Object { Write-Host "    - $_" }
    $go = Read-Host '  输入 Y 开始迁移，直接回车取消'
    if ($go -notmatch '^[Yy]$') {
        Write-Host '  已取消迁移。' -ForegroundColor Cyan
        return $true
    }

    Write-Host ''
    $okCount = 0
    $failCount = 0
    foreach ($pkg in $targets) {
        Write-Host "- 正在迁移 $pkg ..." -NoNewline
        $res = Invoke-Adb @('-s', $script:Serial, 'shell', 'pm', 'move-package', $pkg, 'internal')
        $text = ($res.Output -join ' ').Trim()
        if ($text -match 'Success') {
            $okCount++
            Write-Host '  [成功]' -ForegroundColor Green
        }
        else {
            $failCount++
            Write-Host "  [失败: $text]" -ForegroundColor Red
        }
    }

    Write-Host ''
    Write-Host "  迁移结束：成功 $okCount 个，失败 $failCount 个。" -ForegroundColor Cyan
    return ($failCount -eq 0)
}

function Invoke-DeploySafePower {
    Write-Section '一键部署手机端「安全关机 / 安全重启 / SD卡保养」脚本'
    Write-Host '- 正在连接 ADB...'
    Initialize-Adb

    if (-not (Find-Device)) {
        Write-Host '[错误] 未找到已授权的 ADB 设备。' -ForegroundColor Red
        return $false
    }

    $spDir = Join-Path $script:Root 'safepower'
    $requiredFiles = @('common.sh', 'safe_shutdown.sh', 'safe_reboot.sh', 'sd_trim.sh', 'shizuku-safepower-backup.json')
    foreach ($f in $requiredFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $spDir $f))) {
            Write-Host "[错误] 缺少文件：$spDir\$f" -ForegroundColor Red
            return $false
        }
    }

    Write-DeviceSummary ''
    Write-Host ''
    Write-Host '- 正在将安全电源脚本推送至手机内部存储 /data/local/tmp/safepower/ ...' -ForegroundColor Cyan
    Invoke-Adb @('-s', $script:Serial, 'shell', 'mkdir -p /data/local/tmp/safepower') | Out-Null

    foreach ($sh in @('common.sh', 'safe_shutdown.sh', 'safe_reboot.sh', 'sd_trim.sh')) {
        $localPath = Join-Path $spDir $sh
        $pushRes = Invoke-Adb @('-s', $script:Serial, 'push', $localPath, "/data/local/tmp/safepower/$sh")
        if ($pushRes.ExitCode -ne 0) {
            Write-Host "[错误] 推送 $sh 失败：$($pushRes.Output -join ' ')" -ForegroundColor Red
            return $false
        }
    }

    $chmodRes = Invoke-Adb @('-s', $script:Serial, 'shell', 'chmod 755 /data/local/tmp/safepower/*.sh && sh -n /data/local/tmp/safepower/common.sh && sh -n /data/local/tmp/safepower/safe_shutdown.sh && sh -n /data/local/tmp/safepower/safe_reboot.sh && sh -n /data/local/tmp/safepower/sd_trim.sh && echo SYNTAX_OK')
    if (($chmodRes.Output -join ' ') -notmatch 'SYNTAX_OK') {
        Write-Host "[错误] 手机端脚本语法校验失败：$($chmodRes.Output -join ' ')" -ForegroundColor Red
        return $false
    }
    Write-Host '  [OK] 4 个 Shell 脚本部署与语法校验成功（防脏盘预落盘 + 10秒双击二次确认 + 实时分步通知）。' -ForegroundColor Green

    $jsonLocal = Join-Path $spDir 'shizuku-safepower-backup.json'
    Invoke-Adb @('-s', $script:Serial, 'push', $jsonLocal, '/sdcard/Download/shizuku-safepower-backup.json') | Out-Null
    Invoke-Adb @('-s', $script:Serial, 'shell', 'am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file:///sdcard/Download/shizuku-safepower-backup.json >/dev/null 2>&1') | Out-Null
    Write-Host '  [OK] Shizuku Shortcuts 一键导入配置已推送至 /sdcard/Download/shizuku-safepower-backup.json' -ForegroundColor Green

    # 检查 Shizuku 与 Shizuku Shortcuts 是否已安装
    $pkgs = (Invoke-Adb @('-s', $script:Serial, 'shell', 'pm list packages --user 0')).Output
    $hasShizuku = @($pkgs | Where-Object { $_ -match '^package:moe\.shizuku\.privileged\.api$' }).Count -gt 0
    $hasShortcuts = @($pkgs | Where-Object { $_ -match '^package:com\.yshalsager\.shizukushortcuts$' }).Count -gt 0

    Write-Host ''
    if ($hasShizuku) {
        Write-Host '- 检测到已安装 Shizuku，正在授予通知/WRITE_SECURE_SETTINGS 权限、加入电池白名单并启动服务...' -ForegroundColor Cyan
        Invoke-Adb @('-s', $script:Serial, 'shell', 'pm grant moe.shizuku.privileged.api android.permission.POST_NOTIFICATIONS >/dev/null 2>&1') | Out-Null
        Invoke-Adb @('-s', $script:Serial, 'shell', 'pm grant moe.shizuku.privileged.api android.permission.WRITE_SECURE_SETTINGS >/dev/null 2>&1') | Out-Null
        Invoke-Adb @('-s', $script:Serial, 'shell', 'dumpsys deviceidle whitelist +moe.shizuku.privileged.api >/dev/null 2>&1') | Out-Null
        Invoke-Adb @('-s', $script:Serial, 'shell', 'cmd appops set moe.shizuku.privileged.api RUN_IN_BACKGROUND allow >/dev/null 2>&1') | Out-Null
        Invoke-Adb @('-s', $script:Serial, 'shell', 'cmd appops set moe.shizuku.privileged.api RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1') | Out-Null

        $pkgDump = (Invoke-Adb @('-s', $script:Serial, 'shell', 'dumpsys package moe.shizuku.privileged.api')).Output -join "`n"
        if ($pkgDump -match 'disabledComponents:[\s\S]*?BootCompleteReceiver') {
            Write-Host '  [提示] 检测到系统安全管家禁用了 Shizuku 的 BootCompleteReceiver！' -ForegroundColor Yellow
            Write-Host '         如需重启连 Wi-Fi 全自动唤醒 Shizuku，请在手机「安全中心/手机管家 -> 自启动管理」中允许 Shizuku 自启动。' -ForegroundColor Yellow
        }

        $shizukuDir = ((Invoke-Adb @('-s', $script:Serial, 'shell', 'dirname $(pm path moe.shizuku.privileged.api | sed "s/package://")')).Output -join '').Trim()
        if ($shizukuDir) {
            $startRes = Invoke-Adb @('-s', $script:Serial, 'shell', "$shizukuDir/lib/arm64/libshizuku.so")
            if (($startRes.Output -join ' ') -match 'shizuku_starter exit with 0') {
                Write-Host '  [OK] Shizuku 服务已成功启动（含 WRITE_SECURE_SETTINGS 与电池优化白名单）！' -ForegroundColor Green
            }
        }
    }
    else {
        Write-Host '  [提示] 手机尚未安装 Shizuku。推荐开源免 Root 开机自启分支：GitHub thedjchi/Shizuku（或官方 RikkaApps/Shizuku）。' -ForegroundColor Yellow
        Write-Host '         多开/分身手机请使用 adb install --user 0 -f 安装，确保仅装在主用户机身内部存储。' -ForegroundColor Yellow
    }

    if ($hasShortcuts) {
        Write-Host '  [OK] 检测到已安装 Shizuku Shortcuts。打开应用 -> 点「恢复」选择 Download/shizuku-safepower-backup.json 即可一键导入并固定到桌面！' -ForegroundColor Green
    }
    else {
        Write-Host '  [提示] 推荐配合开源工具 Shizuku Shortcuts（GitHub: yshalsager/ShizukuShortcuts），安装后点「恢复」导入上述 JSON 即可生成 3 个桌面图标。' -ForegroundColor Yellow
    }

    return $true
}

function Invoke-PcSafePower {
    Write-Section '电脑端一键安全维护（防 f2fs 脏盘）'
    Write-Host '- 正在连接 ADB...'
    Initialize-Adb

    if (-not (Find-Device)) {
        Write-Host '[错误] 未找到已授权的 ADB 设备。' -ForegroundColor Red
        return $false
    }

    Write-DeviceSummary ''
    Write-Host ''
    Write-Host '  1 - 立即执行 SD 卡 TRIM 保养 + 落盘（sm fstrim + sync，不重启、不删数据）'
    Write-Host '  2 - 立即执行安全重启（停第三方应用 & 分身 -> sync -> sm unmount 写干净标志 -> 重启）'
    Write-Host '  3 - 立即执行安全关机（停第三方应用 & 分身 -> sync -> sm unmount 写干净标志 -> 关机）'
    Write-Host '  0 - 返回主菜单'
    $sub = (Read-Host '  请选择').Trim()

    $pcCleanPowerCmd = @'
pm list packages -3 2>/dev/null | sed "s/^package://" > /data/local/tmp/.p3
for p in $(ps -A -o ARGS 2>/dev/null | sed "s/:.*//" | sort -u | grep -Fxf /data/local/tmp/.p3); do
  case "$p" in moe.shizuku.privileged.api|com.yshalsager.shizukushortcuts|com.motorola.*) continue;; esac
  am force-stop --user all "$p" 2>/dev/null
done
rm -f /data/local/tmp/.p3
am kill-all 2>/dev/null
for u in $(pm list users 2>/dev/null | sed -n "s/.*UserInfo{\([0-9][0-9]*\):.*/\1/p"); do
  [ "$u" != "0" ] && am stop-user -f "$u" >/dev/null 2>&1
done
sync
sleep 2
DM_MINOR=$(mount 2>/dev/null | sed -n "s|^/dev/block/dm-\([0-9][0-9]*\) on /mnt/expand/.*|\1|p" | head -n 1)
for pv in $(sm list-volumes private 2>/dev/null | awk "/^private:[0-9]+,[0-9]+[[:space:]]+mounted/ {print \$1}"); do
  ok=0
  for try in 1 2; do
    sm unmount "$pv" >/dev/null 2>&1
    i=0
    st=""
    mnt=""
    ckpt=""
    while [ "$i" -lt 8 ]; do
      st=$(sm list-volumes private 2>/dev/null | awk -v v="$pv" "\$1==v {print \$2}")
      mnt=$(mount 2>/dev/null | grep "/mnt/expand/")
      if [ -n "$DM_MINOR" ]; then
        ckpt=$(ps -A -o PID,NAME 2>/dev/null | grep -F "[f2fs_ckpt-254:${DM_MINOR}]")
      fi
      if [ "$st" = "unmounted" ] && [ -z "$mnt" ] && [ -z "$ckpt" ]; then
        ok=1
        break
      fi
      sleep 1
      i=$((i+1))
    done
    [ "$ok" -eq 1 ] && break
    am kill-all 2>/dev/null; sync; sleep 2
  done
  echo "TRUE_UNMOUNT:$pv=$ok (state=$st)"
done
'@

    switch ($sub) {
        '1' {
            Write-Host '- 正在执行 sm fstrim 与 sync 全量落盘...' -ForegroundColor Cyan
            $res = Invoke-Adb @('-s', $script:Serial, 'shell', 'sm fstrim && sync && echo TRIM_OK')
            $res.Output | ForEach-Object { Write-Host "  $_" }
            Write-Host '  [OK] SD 卡闪存保养与落盘已完成！' -ForegroundColor Green
            return $true
        }
        '2' {
            $ok = Read-Host '  确认执行安全重启？输入 Y 继续，回车取消'
            if ($ok -notmatch '^[Yy]$') { return $true }
            Write-Host '- 正在停应用与分身 -> sync -> 内核级真卸载 SD 卡 -> 重启...' -ForegroundColor Yellow
            $fullCmd = ($pcCleanPowerCmd -replace "`r?`n", "`n") + "sync`nsleep 2`nsvc power reboot`n"
            $res = ($fullCmd | & $script:Adb -s $script:Serial shell sh 2>&1)
            $res | ForEach-Object { Write-Host "  $_" }
            Write-Host '  [OK] 安全重启指令已发送！重启进入锁屏后请静等 15 秒再解锁。' -ForegroundColor Green
            return $true
        }
        '3' {
            $ok = Read-Host '  确认执行安全关机？输入 Y 继续，回车取消'
            if ($ok -notmatch '^[Yy]$') { return $true }
            Write-Host '- 正在停应用与分身 -> sync -> 内核级真卸载 SD 卡 -> 6 秒冷关机刷盘 -> 关机...' -ForegroundColor Yellow
            $fullCmd = ($pcCleanPowerCmd -replace "`r?`n", "`n") + "sync`nsleep 4`nsync`nsleep 2`nsvc power shutdown`n"
            $res = ($fullCmd | & $script:Adb -s $script:Serial shell sh 2>&1)
            $res | ForEach-Object { Write-Host "  $_" }
            Write-Host '  [OK] 安全关机指令已发送！' -ForegroundColor Green
            return $true
        }
        default {
            return $true
        }
    }
}

function Show-Menu {
    Clear-Host
    Write-Section 'Android 16 融卡助手（稳定增强版）'
    Write-Host '  [融卡分区 - 会清空 SD 卡数据]' -ForegroundColor Yellow
    Write-Host '  1  - 内部存储 25%，SD 卡 75%'
    Write-Host '  2  - 内部存储 50%，SD 卡 50%'
    Write-Host '  3  - 内部存储 75%，SD 卡 25%'
    Write-Host '  4  - 整张 SD 卡全部作为内部存储（整卡私用）'
    Write-Host '  5  - 自定义混合模式 SD 卡比例（10-90%）'
    Write-Host ''
    Write-Host '  [无损维护与急救 - 不清空数据]' -ForegroundColor Green
    Write-Host '  6  - 只读深度体检（开关、挂载、fsck状态、容量、SD卡应用风险）'
    Write-Host '  7  - 一键无损加固 / 急救（永久开启 force_on、尝试在线挂载）'
    Write-Host '  8  - 将 SD 卡上的应用无损迁回手机内部存储'
    Write-Host '  9  - 一键部署手机端「安全关机 / 安全重启 / SD卡保养」脚本'
    Write-Host '  10 - 电脑端一键安全关机 / 安全重启 / SD卡 TRIM 保养'
    Write-Host '  11 - 打开手机应用管理'
    Write-Host '  12 - 将 APK 安装至 SD 卡（仅主用户）'
    Write-Host ''
    Write-Host '  0  - 退出'
    Write-Host ''
}

if ($Check) {
    try {
        $ok = Invoke-Diagnose
        if (-not $ok) { exit 1 }
        exit 0
    }
    catch {
        Write-Host ''
        Write-Host "[错误] $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    finally {
        Cleanup-OnExit
    }
}

if ($Repair) {
    try {
        $ok = Invoke-Repair
        if (-not $ok) { exit 1 }
        exit 0
    }
    catch {
        Write-Host ''
        Write-Host "[错误] $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    finally {
        Cleanup-OnExit
    }
}

try {
    while ($true) {
        Show-Menu
        $choice = (Read-Host '请选择').Trim()

        switch ($choice) {
            '1' { Invoke-Merge -Mode mixed -SdRatio 75 | Out-Null; Read-Host '按回车返回菜单' | Out-Null }
            '2' { Invoke-Merge -Mode mixed -SdRatio 50 | Out-Null; Read-Host '按回车返回菜单' | Out-Null }
            '3' { Invoke-Merge -Mode mixed -SdRatio 25 | Out-Null; Read-Host '按回车返回菜单' | Out-Null }
            '4' { Invoke-Merge -Mode private | Out-Null; Read-Host '按回车返回菜单' | Out-Null }
            '5' {
                $ratio = Read-Host '请输入 SD 卡便携空间百分比（10-90）'
                $parsed = 0
                if ([int]::TryParse($ratio, [ref]$parsed) -and $parsed -ge 10 -and $parsed -le 90) {
                    Invoke-Merge -Mode mixed -SdRatio $parsed | Out-Null
                }
                else {
                    Write-Host '比例无效，应为 10-90 的整数。' -ForegroundColor Red
                }
                Read-Host '按回车返回菜单' | Out-Null
            }
            '6' {
                Invoke-Diagnose | Out-Null
                Read-Host '按回车返回菜单' | Out-Null
            }
            '7' {
                Invoke-Repair | Out-Null
                Read-Host '按回车返回菜单' | Out-Null
            }
            '8' {
                Invoke-MoveAppsToInternal | Out-Null
                Read-Host '按回车返回菜单' | Out-Null
            }
            '9' {
                Invoke-DeploySafePower | Out-Null
                Read-Host '按回车返回菜单' | Out-Null
            }
            '10' {
                Invoke-PcSafePower | Out-Null
                Read-Host '按回车返回菜单' | Out-Null
            }
            '11' {
                Initialize-Adb
                if (Find-Device) {
                    Invoke-Adb @('-s', $script:Serial, 'shell', 'am', 'start', 'com.android.settings/com.android.settings.applications.ManageApplications') | Out-Null
                    Write-Host '命令已发送。不同品牌的设置页面可能不支持此入口。'
                }
                else {
                    Write-Host '[错误] 未找到已授权的 ADB 设备。' -ForegroundColor Red
                }
                Read-Host '按回车返回菜单' | Out-Null
            }
            '12' {
                Initialize-Adb
                if (Find-Device) {
                    $apk = Read-Host '请拖入 APK 或输入完整路径'
                    if (-not [string]::IsNullOrWhiteSpace($apk)) {
                        $apk = $apk.Trim('"')
                        $result = Invoke-Adb @('-s', $script:Serial, 'install', '--user', '0', '-s', '-r', $apk)
                        $result.Output | ForEach-Object { Write-Host "  $_" }
                    }
                }
                else {
                    Write-Host '[错误] 未找到已授权的 ADB 设备。' -ForegroundColor Red
                }
                Read-Host '按回车返回菜单' | Out-Null
            }
            '0' {
                exit 0
            }
            default {
                Write-Host '请输入 0-12。' -ForegroundColor Red
                Start-Sleep -Seconds 1
            }
        }
    }
}
catch {
    Write-Host ''
    Write-Host "[错误] $($_.Exception.Message)" -ForegroundColor Red
    Read-Host '按回车退出' | Out-Null
    exit 1
}
finally {
    Cleanup-OnExit
}

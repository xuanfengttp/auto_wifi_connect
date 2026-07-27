# net_recovery.ps1 - USB 无线网卡断网自动恢复工具
param([switch]$Debug)

# --- 配置 ---
$script:LogDir = Join-Path $PSScriptRoot "logs"
$script:LogFile = Join-Path $script:LogDir "net_recovery.log"
$script:MaxLogSize = 1MB
$script:MaxLogBackups = 3

# 恢复超时配置（秒）
$script:WaitWifiConnectTimeout = 30
$script:WaitAdapterResetTimeout = 45
$script:WaitUsbResetTimeout = 60
$script:CheckIntervalSeconds = 2

# 恢复状态
$script:ConsecutiveFailures = 0
$script:IsRecovering = $false

# 退避间隔表
$script:BackoffSchedule = @(10, 30, 60, 120)

# 缓存：启动时获取
$script:AdapterName = $null
$script:AdapterInstanceId = $null
$script:IsAdmin = $false

# 确保日志目录存在
function Initialize-Logger {
    if (-not (Test-Path $script:LogDir)) {
        New-Item -Path $script:LogDir -ItemType Directory -Force | Out-Null
    }
    Rotate-Log
}

# 日志轮转
function Rotate-Log {
    if (-not (Test-Path $script:LogFile)) { return }
    $size = (Get-Item $script:LogFile).Length
    if ($size -lt $script:MaxLogSize) { return }
    # 轮转：删除最旧的，依次重命名
    for ($i = $script:MaxLogBackups; $i -ge 1; $i--) {
        $oldFile = "$script:LogFile.$i"
        if ($i -eq $script:MaxLogBackups) {
            if (Test-Path $oldFile) { Remove-Item $oldFile -Force }
        }
        $newerFile = if ($i -eq 1) { $script:LogFile } else { "$script:LogFile.$($i-1)" }
        if (Test-Path $newerFile) {
            Move-Item $newerFile $oldFile -Force
        }
    }
}

# 写入日志（同时输出终端和文件）
function Write-Log {
    param(
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO',
        [string]$Message
    )
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$timestamp] [$Level] $Message"

    # 终端彩色输出
    $color = switch ($Level) {
        'INFO'  { 'Green' }
        'WARN'  { 'Yellow' }
        'ERROR' { 'Red' }
    }
    Write-Host $line -ForegroundColor $color

    # 写入文件
    Add-Content -Path $script:LogFile -Value $line -Encoding UTF8
}

# 调试日志（仅在 -Debug 模式下输出）
function Write-DebugLog {
    param([string]$Message)
    if ($Debug) {
        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $line = "[$timestamp] [DEBUG] $Message"
        Write-Host $line -ForegroundColor Cyan
        Add-Content -Path $script:LogFile -Value $line -Encoding UTF8
    }
}

# 检测管理员权限
function Test-AdminPermission {
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($currentUser)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 获取无线网卡名称
# 获取无线网卡名称（使用 Get-NetAdapter 避免 netsh 中文编码问题）
function Get-WirelessAdapterName {
    try {
        $adapter = Get-NetAdapter -ErrorAction Stop | Where-Object {
            $_.MediaType -eq '802.11' -or
            $_.InterfaceDescription -like '*Wireless*' -or
            $_.InterfaceDescription -like '*WiFi*' -or
            $_.InterfaceDescription -like '*Wi-Fi*' -or
            $_.InterfaceDescription -like '*WLAN*' -or
            $_.InterfaceDescription -like '*802.11*' -or
            $_.Name -like '*WLAN*' -or
            $_.Name -like '*Wi-Fi*' -or
            $_.Name -like '*WiFi*'
        } | Select-Object -First 1
        if (-not $adapter) { return $null }
        return $adapter.Name
    } catch {
        return $null
    }
}

# 获取无线网卡 PnP InstanceId（用于 Step 3 USB 重置）
function Get-WirelessAdapterInstanceId {
    try {
        $netAdapters = Get-PnpDevice -Class Net -ErrorAction Stop
        foreach ($adapter in $netAdapters) {
            if ($adapter.FriendlyName -like "*Wireless*" -or $adapter.FriendlyName -like "*WiFi*" -or $adapter.FriendlyName -like "*Wi-Fi*" -or $adapter.FriendlyName -like "*WLAN*") {
                return $adapter.InstanceId
            }
        }
        return $null
    } catch {
        return $null
    }
}

# 检测是否有 Internet 连通性
function Test-InternetConnectivity {
    try {
        $profile = Get-NetConnectionProfile -ErrorAction Stop
        # 多配置文件时 $profile 是数组，-contains 正确处理
        if ($profile -is [array]) {
            return ($profile.IPv4Connectivity -contains 'Internet')
        }
        return ($profile.IPv4Connectivity -eq 'Internet')
    } catch {
        return $false
    }
}

# 获取当前连接的 WiFi SSID（使用 Get-NetConnectionProfile 避免 netsh 编码问题）
function Get-CurrentWifiSSID {
    try {
        $profile = Get-NetConnectionProfile -ErrorAction Stop
        if (-not $profile) { return $null }
        # 多配置文件时取第一个无线连接的
        if ($profile -is [array]) {
            $wifi = $profile | Where-Object { $_.InterfaceAlias -eq $script:AdapterName } | Select-Object -First 1
            if (-not $wifi) { $wifi = $profile[0] }
            return $wifi.Name
        }
        return $profile.Name
    } catch {
        return $null
    }
}

# 获取历史 WiFi 连接列表（按最近使用排序）
# 优先使用 XML 配置文件解析（可按时间排序，无编码问题），回退到 netsh
function Get-WifiProfiles {
    $profiles = @()

    # 方法 1：从 ProgramData XML 文件获取（可按 LastWriteTime 排序）
    try {
        $wlanPath = 'C:\ProgramData\Microsoft\Wlansvc\Profiles\Interfaces'
        $xmlProfiles = @()
        if (Test-Path $wlanPath) {
            Get-ChildItem $wlanPath -Directory -ErrorAction Stop | ForEach-Object {
                Get-ChildItem $_.FullName -Filter '*.xml' -ErrorAction SilentlyContinue | ForEach-Object {
                    try {
                        [xml]$xml = Get-Content $_.FullName -ErrorAction Stop
                        if ($xml.WLANProfile -and $xml.WLANProfile.name) {
                            $xmlProfiles += [PSCustomObject]@{
                                Name = $xml.WLANProfile.name
                                LastUsed = $_.LastWriteTime
                            }
                        }
                    } catch { <# 跳过无法解析的 XML #> }
                }
            }
        }
        if ($xmlProfiles.Count -gt 0) {
            $profiles = @($xmlProfiles | Sort-Object LastUsed -Descending | Select-Object -ExpandProperty Name)
            Write-DebugLog "Get-WifiProfiles: 从 XML 获取 $($profiles.Count) 个配置文件"
            return $profiles
        }
    } catch {
        Write-DebugLog "Get-WifiProfiles: XML 方式失败，回退到 netsh - $_"
    }

    # 方法 2：netsh 回退（设置 UTF8 编码避免中文乱码）
    try {
        $savedEncoding = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        try {
            $output = netsh wlan show profiles 2>&1 | Out-String
        } finally {
            [Console]::OutputEncoding = $savedEncoding
        }

        if ($LASTEXITCODE -ne 0) { return @() }
        foreach ($line in ($output -split "`n" | Select-String ':\s+.+$')) {
            $parts = $line.ToString() -split ':\s+', 2
            if ($parts.Count -eq 2) {
                $name = $parts[1].Trim()
                if ($name -and $name -ne '<None>' -and $name -ne '<无>') { $profiles += $name }
            }
        }
        Write-DebugLog "Get-WifiProfiles: 从 netsh 获取 $($profiles.Count) 个配置文件"
    } catch {
        Write-DebugLog "Get-WifiProfiles: netsh 也失败 - $_"
    }

    return $profiles
}

# 连接到指定 WiFi
function Connect-Wifi {
    param([string]$SSID)
    Write-Log -Level 'INFO' -Message "正在连接 WiFi: $SSID"

    $savedEncoding = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    try {
        $result = netsh wlan connect "name=`"$SSID`"" 2>&1 | Out-String
        $exitCode = $LASTEXITCODE
    } finally {
        [Console]::OutputEncoding = $savedEncoding
    }

    $success = $exitCode -eq 0
    if (-not $success) {
        $errLine = ($result -split "`n" | Select-String 'error|failed|not found|denied|no profile' -CaseSensitive:$false | Select-Object -First 1)
        $errMsg = if ($errLine) { $errLine.ToString().Trim() } else { "未知错误 (exit=$exitCode)" }
        Write-Log -Level 'WARN' -Message "连接 $SSID 失败：$errMsg"
    }
    return $success
}

# 轮询等待 Internet 恢复（带超时）
# 返回 $true 表示恢复了，$false 表示超时
function Wait-InternetRestored {
    param(
        [int]$TimeoutSeconds,
        [string]$OperationName = '操作'
    )
    $endTime = (Get-Date).AddSeconds($TimeoutSeconds)
    Write-Log -Level 'INFO' -Message "等待网络恢复（${OperationName}，最长 ${TimeoutSeconds}s）..."
    while ((Get-Date) -lt $endTime) {
        if (Test-InternetConnectivity) {
            $elapsed = [math]::Round(($TimeoutSeconds - ($endTime - (Get-Date)).TotalSeconds), 0)
            Write-Log -Level 'INFO' -Message "网络已恢复（耗时 ${elapsed}s）"
            return $true
        }
        Start-Sleep -Seconds $script:CheckIntervalSeconds
    }
    Write-Log -Level 'WARN' -Message "等待超时（${TimeoutSeconds}s），网络未恢复"
    return $false
}

# 尝试所有历史 SSID 重连，返回第一个成功的 SSID 或 $null
function Try-ReconnectAllProfiles {
    $profiles = Get-WifiProfiles
    if ($profiles.Count -eq 0) {
        Write-Log -Level 'WARN' -Message '没有历史 WiFi 配置，跳过重连'
        return $null
    }
    # 过滤掉当前已断开的 SSID（避免浪费时间重连已知失败的 WiFi）
    $currentSSID = Get-CurrentWifiSSID
    if ($currentSSID -and $profiles -contains $currentSSID) {
        $profiles = @($profiles | Where-Object { $_ -ne $currentSSID })
        Write-DebugLog "已排除当前 SSID: $currentSSID"
        if ($profiles.Count -eq 0) {
            Write-Log -Level 'WARN' -Message '排除当前 SSID 后无其他可用配置'
            return $null
        }
    }
    Write-Log -Level 'INFO' -Message "历史 WiFi 列表：$($profiles -join ', ')"
    foreach ($ssid in $profiles) {
        if (Connect-Wifi -SSID $ssid) {
            if (Wait-InternetRestored -TimeoutSeconds $script:WaitWifiConnectTimeout -OperationName "连接 $ssid") {
                return $ssid
            }
        }
    }
    return $null
}

# Step 1: 重连 WiFi（最轻量）
function Invoke-RecoveryStep1 {
    Write-Log -Level 'INFO' -Message '--- Step 1: 尝试直接重连 WiFi ---'
    $ssid = Try-ReconnectAllProfiles
    if ($ssid) {
        Write-Log -Level 'INFO' -Message "Step 1 成功，已连接到 $ssid"
        return $true
    }
    Write-Log -Level 'WARN' -Message 'Step 1 失败，所有 SSID 均无法连接'
    return $false
}

# Step 2: 重置网卡 + 重连（中等力度）
function Invoke-RecoveryStep2 {
    Write-Log -Level 'INFO' -Message '--- Step 2: 重置网卡 ---'
    Write-Log -Level 'INFO' -Message "禁用网卡：$($script:AdapterName)"

    $savedEncoding = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    try {
        $result = netsh interface set interface "$($script:AdapterName)" disable 2>&1 | Out-String
        $success = $LASTEXITCODE -eq 0
    } finally {
        [Console]::OutputEncoding = $savedEncoding
    }

    if (-not $success) {
        Write-Log -Level 'ERROR' -Message "禁用网卡失败：$result"
        return $false
    }

    Start-Sleep -Seconds 3

    Write-Log -Level 'INFO' -Message "启用网卡：$($script:AdapterName)"

    $savedEncoding = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    try {
        $result = netsh interface set interface "$($script:AdapterName)" enable 2>&1 | Out-String
        $success = $LASTEXITCODE -eq 0
    } finally {
        [Console]::OutputEncoding = $savedEncoding
    }

    if (-not $success) {
        Write-Log -Level 'ERROR' -Message "启用网卡失败：$result"
        return $false
    }

    if (-not (Wait-InternetRestored -TimeoutSeconds $script:WaitAdapterResetTimeout -OperationName '网卡重置就绪')) {
        Write-Log -Level 'INFO' -Message '网卡已重新启动，尝试重连 WiFi...'
    }

    $ssid = Try-ReconnectAllProfiles
    if ($ssid) {
        Write-Log -Level 'INFO' -Message "Step 2 成功，已连接到 $ssid"
        return $true
    }
    Write-Log -Level 'WARN' -Message 'Step 2 失败'
    return $false
}

# Step 3: 重置 USB 设备 + 重连（最强力度）
function Invoke-RecoveryStep3 {
    if (-not $script:IsAdmin) {
        Write-Log -Level 'WARN' -Message '--- Step 3: 需要管理员权限，跳过 ---'
        return $false
    }
    if (-not $script:AdapterInstanceId) {
        Write-Log -Level 'WARN' -Message '--- Step 3: 未获取到设备实例 ID，跳过 ---'
        return $false
    }

    Write-Log -Level 'INFO' -Message '--- Step 3: 重置 USB 无线网卡 ---'
    Write-Log -Level 'INFO' -Message "重启设备：$($script:AdapterInstanceId)"

    $result = pnputil /restart-device "$($script:AdapterInstanceId)" 2>&1 | Out-String
    $success = $LASTEXITCODE -eq 0
    if (-not $success) {
        Write-Log -Level 'ERROR' -Message "USB 设备重置失败：$result"
        return $false
    }

    Write-Log -Level 'INFO' -Message '设备重置命令已执行，等待设备重新枚举...'

    if (-not (Wait-InternetRestored -TimeoutSeconds $script:WaitUsbResetTimeout -OperationName 'USB 设备重新枚举')) {
        Write-Log -Level 'INFO' -Message 'USB 设备已重置，尝试重连 WiFi...'
    }

    $ssid = Try-ReconnectAllProfiles
    if ($ssid) {
        Write-Log -Level 'INFO' -Message "Step 3 成功，已连接到 $ssid"
        return $true
    }
    Write-Log -Level 'WARN' -Message 'Step 3 失败'
    return $false
}

# 根据连续失败次数返回退避秒数
function Get-BackoffSeconds {
    [int]$consecutive = $script:ConsecutiveFailures
    if ($consecutive -lt $script:BackoffSchedule.Count) {
        return $script:BackoffSchedule[$consecutive]
    }
    return $script:BackoffSchedule[-1]  # 封顶 120s
}

# 可中断的等待——退避期间如果收到新的 WMI 事件则立即返回
function Wait-Backoff {
    param([int]$Seconds)
    Write-Log -Level 'WARN' -Message "退避等待 ${Seconds}s（连续失败 $($script:ConsecutiveFailures) 次）"
    $endTime = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $endTime) {
        # 检查是否有新事件
        $newEvent = Get-Event -SourceIdentifier "NetworkAdapterChange" -ErrorAction SilentlyContinue
        if ($newEvent) {
            Write-Log -Level 'INFO' -Message '等待期间检测到新网络事件，中断退避'
            Remove-Event -EventIdentifier $newEvent.EventIdentifier
            return $false  # 被中断
        }
        Start-Sleep -Seconds 1
    }
    return $true  # 正常完成
}

# 恢复编排函数（严格升级 Step1→2→3，带并发保护和退避）
function Start-Recovery {
    if ($script:IsRecovering) {
        Write-DebugLog '已有恢复流程在进行中，忽略重复触发'
        return
    }
    $script:IsRecovering = $true
    try {
        Write-Log -Level 'WARN' -Message '###### 开始恢复流程 ######'

        # 先确认当前确实无网络
        if (Test-InternetConnectivity) {
            Write-Log -Level 'INFO' -Message '网络已恢复（可能在事件处理前自行恢复），无需操作'
            $script:ConsecutiveFailures = 0
            return
        }

        # 严格升级：Step 1 → Step 2 → Step 3
        $recovered = Invoke-RecoveryStep1
        if (-not $recovered) {
            $recovered = Invoke-RecoveryStep2
        }
        if (-not $recovered) {
            $recovered = Invoke-RecoveryStep3
        }

        if ($recovered) {
            $script:ConsecutiveFailures = 0
            Write-Log -Level 'INFO' -Message '###### 恢复成功 ######'
        } else {
            $script:ConsecutiveFailures++
            $backoff = Get-BackoffSeconds
            Write-Log -Level 'ERROR' -Message "###### 恢复失败（连续 $($script:ConsecutiveFailures) 次）######"
            $backoffResult = Wait-Backoff -Seconds $backoff
            if (-not $backoffResult) {
                Write-Log -Level 'INFO' -Message '退避被网络事件中断，立即检查网络状态'
                # 退避被中断后立即重新检查，如果网络仍断则重新开始恢复
                if (-not (Test-InternetConnectivity)) {
                    # 递归调用，IsRecovering 会被 finally 重置后重新获取
                    # 需要先释放锁
                    $script:IsRecovering = $false
                    Start-Recovery
                    return
                } else {
                    Write-Log -Level 'INFO' -Message '网络已恢复，无需重新恢复'
                    $script:ConsecutiveFailures = 0
                }
            }
        }
    } finally {
        $script:IsRecovering = $false
    }
}

function Initialize-Environment {
    Write-Log -Level 'INFO' -Message '=== 网络自动恢复工具启动 ==='

    $script:IsAdmin = Test-AdminPermission
    if (-not $script:IsAdmin) {
        Write-Log -Level 'WARN' -Message '未以管理员权限运行，USB 设备重置功能不可用（仅支持 Step 1+2）'
    } else {
        Write-Log -Level 'INFO' -Message '管理员权限已检测'
    }

    $script:AdapterName = Get-WirelessAdapterName
    if (-not $script:AdapterName) {
        Write-Log -Level 'ERROR' -Message '未检测到无线网卡，脚本退出'
        exit 1
    }
    Write-Log -Level 'INFO' -Message "无线网卡：$($script:AdapterName)"

    if ($script:IsAdmin) {
        $script:AdapterInstanceId = Get-WirelessAdapterInstanceId
        if ($script:AdapterInstanceId) {
            Write-Log -Level 'INFO' -Message "设备实例 ID：$($script:AdapterInstanceId)"
        } else {
            Write-Log -Level 'WARN' -Message '未能获取 USB 设备实例 ID，Step 3 不可用'
        }
    }
}

# --- WMI 事件注册 ---
function Register-NetworkMonitor {
    $query = @"
SELECT * FROM __InstanceModificationEvent
WITHIN 2
WHERE TargetInstance ISA 'Win32_NetworkAdapter'
  AND TargetInstance.NetConnectionStatus <> PreviousInstance.NetConnectionStatus
"@
    Register-WmiEvent -Query $query -SourceIdentifier "NetworkAdapterChange" -ErrorAction Stop | Out-Null
    Write-Log -Level 'INFO' -Message '网络状态监控已注册（WMI 事件）'
}

# --- 清理函数 ---
function Invoke-Cleanup {
    Write-Log -Level 'INFO' -Message '正在退出，清理资源...'
    # 取消 WMI 事件订阅
    Unregister-Event -SourceIdentifier "NetworkAdapterChange" -ErrorAction SilentlyContinue
    # 移除待处理事件
    Get-Event -SourceIdentifier "NetworkAdapterChange" -ErrorAction SilentlyContinue | Remove-Event
    Write-Log -Level 'INFO' -Message '=== 网络自动恢复工具已退出 ==='
}

# --- 主循环 ---
function MainLoop {
    Register-NetworkMonitor

    Write-Log -Level 'INFO' -Message "开始监听网络状态变化..."

    while ($true) {
        try {
            # 阻塞等待 WMI 事件
            $event = Wait-Event -SourceIdentifier "NetworkAdapterChange"
            # 立即移除事件，避免 Wait-Backoff 重复消费
            Remove-Event -EventIdentifier $event.EventIdentifier

            Write-DebugLog "收到网络适配器状态变更事件"

            # 检查是否有 Internet 连通
            if (-not (Test-InternetConnectivity)) {
                Write-Log -Level 'WARN' -Message '检测到网络断开！'
                Start-Recovery
            } else {
                Write-DebugLog '网络正常，忽略事件'
            }
        } catch {
            Write-Log -Level 'ERROR' -Message "主循环异常：$_"
            # 尝试重新注册 WMI 订阅（订阅可能因 WMI 服务重启等原因丢失）
            Unregister-Event -SourceIdentifier "NetworkAdapterChange" -ErrorAction SilentlyContinue
            try {
                Register-NetworkMonitor
                Write-Log -Level 'INFO' -Message 'WMI 订阅已重新注册'
            } catch {
                Write-Log -Level 'ERROR' -Message "WMI 订阅重新注册失败：$_"
            }
            Start-Sleep -Seconds 5
        }
    }
}

# --- 脚本入口 ---
Initialize-Logger
Initialize-Environment

try {
    MainLoop
} finally {
    Invoke-Cleanup
}

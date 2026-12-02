param(
    [Parameter(Mandatory = $true)]
    [string]$ConfigPath,
    [switch]$GatewayOnly,
    [int]$ParentProcessId = 0
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$configDirectory = Split-Path -Parent $ConfigPath
$stopPath = $ConfigPath + '.stop'
$logPath = Join-Path $configDirectory 'telegram.log'
$mutex = $null
$botToken = $null
$updateOffset = 0
$scheduledAction = $null
$pendingConfirmations = @{}
$script:pidPath = $ConfigPath + '.pid'
$script:gatewayPidPath = $ConfigPath + '.gateway.pid'
$script:timerPath = $ConfigPath + '.timer.json'
$script:awaitingTimerInput = $null
$script:deviceDirectory = Join-Path $configDirectory 'devices'
$script:deviceRegistryPath = Join-Path $script:deviceDirectory 'registry.json'
$script:gatewayPort = 47821
$script:gatewayRequestTimes = @{}

function Write-BotLog {
    param([string]$Message)
    $safeMessage = $Message
    if ($script:botToken) {
        $safeMessage = $safeMessage.Replace($script:botToken, '[REDACTED]')
    }
    $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $safeMessage
    Add-Content -LiteralPath $script:logPath -Value $line -Encoding UTF8
}

function Read-BotConfig {
    $data = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $ownerId = [string]$data.AllowedUserId
    $ownerChatId = [string]$data.AllowedChatId
    $paired = $ownerId -match '^\d{5,15}$' -and $ownerChatId -match '^\d{5,15}$' -and $ownerId -eq $ownerChatId
    $unpaired = [string]::IsNullOrWhiteSpace($ownerId) -and
        [string]::IsNullOrWhiteSpace($ownerChatId) -and
        [string]$data.PairingCodeHash -match '^[A-Fa-f0-9]{64}$'
    if ($data.Version -ne 1 -or
        [string]::IsNullOrWhiteSpace([string]$data.TokenProtected) -or
        (-not $paired -and -not $unpaired)) {
        throw 'Настройки бота повреждены или не содержат доверенного владельца.'
    }
    return $data
}

function Save-BotConfig {
    param([object]$Data)
    $temporaryPath = $script:ConfigPath + '.tmp'
    ConvertTo-Json -InputObject $Data -Depth 5 |
        Set-Content -LiteralPath $temporaryPath -Encoding UTF8
    Move-Item -LiteralPath $temporaryPath -Destination $script:ConfigPath -Force
}

function Invoke-TelegramApi {
    param(
        [string]$Method,
        [hashtable]$Body
    )
    $uri = 'https://api.telegram.org/bot' + $script:botToken + '/' + $Method
    try {
        $response = Invoke-RestMethod -Uri $uri -Method Post -Body $Body -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 35
    } catch {
        $message = $_.Exception.Message.Replace($script:botToken, '[REDACTED]')
        throw ('Telegram API ' + $Method + ': ' + $message)
    }
    if (-not $response.ok) {
        throw ('Telegram API ' + $Method + ' вернул ошибку: ' + [string]$response.description)
    }
    return $response.result
}

function Send-BotMessage {
    param(
        [long]$ChatId,
        [string]$Text,
        [object]$Keyboard
    )
    $body = @{
        chat_id = $ChatId.ToString()
        text = $Text
    }
    if ($null -ne $Keyboard) {
        $body.reply_markup = ConvertTo-Json -InputObject $Keyboard -Depth 8 -Compress
    }
    $null = Invoke-TelegramApi -Method 'sendMessage' -Body $body
}

function Get-DeviceRegistry {
    if (-not (Test-Path -LiteralPath $script:deviceRegistryPath)) {
        return @{ Version = 1; Devices = @() }
    }
    $registry = Get-Content -LiteralPath $script:deviceRegistryPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($registry.Version -ne 1 -or $null -eq $registry.Devices) {
        throw 'Реестр устройств повреждён.'
    }
    return $registry
}

function Save-DeviceRegistry {
    param([object]$Registry)
    if (-not (Test-Path -LiteralPath $script:deviceDirectory)) {
        New-Item -ItemType Directory -Path $script:deviceDirectory -Force | Out-Null
    }
    $temporaryPath = $script:deviceRegistryPath + '.tmp'
    ConvertTo-Json -InputObject $Registry -Depth 8 |
        Set-Content -LiteralPath $temporaryPath -Encoding UTF8
    Move-Item -LiteralPath $temporaryPath -Destination $script:deviceRegistryPath -Force
}

function Get-PairingCodeHash {
    param([string]$Code)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString(
            $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Code.ToUpperInvariant()))
        ).Replace('-', '')
    } finally {
        $sha.Dispose()
    }
}

function Find-PendingDevicePairing {
    param([string]$Code)
    if ($Code -notmatch '^[A-Fa-f0-9]{12}$' -or
        -not (Test-Path -LiteralPath $script:deviceDirectory)) {
        return $null
    }
    $expectedHash = Get-PairingCodeHash -Code $Code
    foreach ($path in Get-ChildItem -LiteralPath $script:deviceDirectory -Filter 'pending-*.json' -File) {
        $pending = Get-Content -LiteralPath $path.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        $expiry = [DateTime]::MinValue
        if ([string]$pending.CodeHash -match '^[A-Fa-f0-9]{64}$' -and
            [string]::Equals(
                [string]$pending.CodeHash,
                $expectedHash,
                [StringComparison]::OrdinalIgnoreCase
            ) -and
            [DateTime]::TryParse(
                [string]$pending.ExpiresAtUtc,
                [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::RoundtripKind,
                [ref]$expiry
            ) -and
            $expiry.ToUniversalTime() -gt [DateTime]::UtcNow -and
            -not [string]$pending.ClaimedByUserId) {
            return @{ Pairing = $pending; Path = $path.FullName }
        }
    }
    return $null
}

function Claim-PendingDevicePairing {
    param(
        [string]$Code,
        [string]$OwnerId
    )
    $match = Find-PendingDevicePairing -Code $Code
    if ($null -eq $match) {
        return $null
    }
    $pending = $match.Pairing
    $pending.ClaimedByUserId = $OwnerId
    $pending.ClaimedAtUtc = [DateTime]::UtcNow.ToString('o')
    $temporaryPath = $match.Path + '.tmp'
    ConvertTo-Json -InputObject $pending -Depth 5 |
        Set-Content -LiteralPath $temporaryPath -Encoding UTF8
    Move-Item -LiteralPath $temporaryPath -Destination $match.Path -Force
    return $pending
}

function Approve-PendingDevicePairing {
    param(
        [string]$DeviceId,
        [string]$OwnerId
    )
    if ($DeviceId -notmatch '^[A-Fa-f0-9]{32}$') {
        return $null
    }
    $pendingPath = Join-Path $script:deviceDirectory ('pending-' + $DeviceId.ToLowerInvariant() + '.json')
    if (-not (Test-Path -LiteralPath $pendingPath)) {
        return $null
    }
    $pending = Get-Content -LiteralPath $pendingPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $expiry = [DateTime]::MinValue
    if ([string]$pending.ClaimedByUserId -ne $OwnerId -or
        -not [DateTime]::TryParse(
            [string]$pending.ExpiresAtUtc,
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind,
            [ref]$expiry
        ) -or $expiry.ToUniversalTime() -lt [DateTime]::UtcNow) {
        return $null
    }

    $registry = Get-DeviceRegistry
    $devices = @($registry.Devices | Where-Object { [string]$_.DeviceId -ne $DeviceId })
    $device = [ordered]@{
        DeviceId = $DeviceId.ToLowerInvariant()
        Name = [string]$pending.DeviceName
        Platform = [string]$pending.Platform
        AddedAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    $registry.Devices = @($devices) + @($device)
    Save-DeviceRegistry -Registry $registry
    Remove-Item -LiteralPath $pendingPath -Force
    return $device
}

function Remove-PendingDevicePairing {
    param([string]$DeviceId)
    if ($DeviceId -notmatch '^[A-Fa-f0-9]{32}$') {
        return
    }
    $pendingPath = Join-Path $script:deviceDirectory ('pending-' + $DeviceId.ToLowerInvariant() + '.json')
    if (Test-Path -LiteralPath $pendingPath) {
        Remove-Item -LiteralPath $pendingPath -Force
    }
}

function Test-PrivateNetworkAddress {
    param([Net.IPAddress]$Address)
    if ($Address.IsIPv4MappedToIPv6) {
        $Address = $Address.MapToIPv4()
    }
    if ([Net.IPAddress]::IsLoopback($Address)) {
        return $true
    }
    $bytes = $Address.GetAddressBytes()
    if ($Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) {
        return $bytes[0] -eq 10 -or
            ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or
            ($bytes[0] -eq 192 -and $bytes[1] -eq 168) -or
            ($bytes[0] -eq 169 -and $bytes[1] -eq 254)
    }
    return $bytes[0] -eq 252 -or $bytes[0] -eq 253 -or $Address.IsIPv6LinkLocal
}

function Write-GatewayResponse {
    param(
        [Net.HttpListenerContext]$Context,
        [int]$StatusCode,
        [hashtable]$Payload
    )
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Payload -Compress -Depth 5))
    $Context.Response.StatusCode = $StatusCode
    $Context.Response.ContentType = 'application/json; charset=utf-8'
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.Close()
}

function Invoke-GatewayRequest {
    param([Net.HttpListenerContext]$Context)
    if (-not (Test-PrivateNetworkAddress -Address $Context.Request.RemoteEndPoint.Address)) {
        Write-GatewayResponse -Context $Context -StatusCode 403 -Payload @{ error = 'Доступ разрешён только из локальной сети.' }
        return
    }
    $remoteAddress = $Context.Request.RemoteEndPoint.Address.ToString()
    $windowStart = [DateTime]::UtcNow.AddMinutes(-1)
    $recentRequests = @($script:gatewayRequestTimes[$remoteAddress] | Where-Object { $_ -gt $windowStart })
    if ($recentRequests.Count -ge 30) {
        Write-GatewayResponse -Context $Context -StatusCode 429 -Payload @{ error = 'Слишком много запросов. Подождите минуту.' }
        return
    }
    $script:gatewayRequestTimes[$remoteAddress] = @($recentRequests) + @([DateTime]::UtcNow)

    $path = $Context.Request.Url.AbsolutePath.TrimEnd('/')
    if ($Context.Request.HttpMethod -eq 'POST' -and $path -eq '/v1/pair/start') {
        if ($Context.Request.ContentLength64 -lt 0) {
            Write-GatewayResponse -Context $Context -StatusCode 411 -Payload @{ error = 'Не указан размер запроса.' }
            return
        }
        if ($Context.Request.ContentLength64 -gt 4096) {
            Write-GatewayResponse -Context $Context -StatusCode 413 -Payload @{ error = 'Слишком большой запрос.' }
            return
        }
        $reader = New-Object IO.StreamReader($Context.Request.InputStream, $Context.Request.ContentEncoding)
        try {
            $body = $reader.ReadToEnd() | ConvertFrom-Json
        } finally {
            $reader.Dispose()
        }
        $deviceId = [string]$body.deviceId
        $deviceName = [string]$body.deviceName
        $platform = [string]$body.platform
        if ($deviceId -notmatch '^[A-Fa-f0-9]{32}$' -or
            [string]::IsNullOrWhiteSpace($deviceName) -or
            $deviceName.Length -gt 64 -or
            $platform -notin @('macOS', 'Windows')) {
            Write-GatewayResponse -Context $Context -StatusCode 400 -Payload @{ error = 'Некорректные данные устройства.' }
            return
        }
        $deviceName = ($deviceName -replace '[\x00-\x1F]', '').Trim()
        if ([string]::IsNullOrWhiteSpace($deviceName)) {
            Write-GatewayResponse -Context $Context -StatusCode 400 -Payload @{ error = 'Имя устройства не может быть пустым.' }
            return
        }
        $config = Read-BotConfig
        if ([string]$config.AllowedUserId -notmatch '^\d{5,15}$') {
            Write-GatewayResponse -Context $Context -StatusCode 409 -Payload @{ error = 'Сначала привяжите владельца Telegram к боту.' }
            return
        }
        $registry = Get-DeviceRegistry
        if (@($registry.Devices | Where-Object { [string]$_.DeviceId -eq $deviceId }).Count -gt 0) {
            Write-GatewayResponse -Context $Context -StatusCode 409 -Payload @{ error = 'Это устройство уже привязано.' }
            return
        }
        if (-not (Test-Path -LiteralPath $script:deviceDirectory)) {
            New-Item -ItemType Directory -Path $script:deviceDirectory -Force | Out-Null
        }
        $randomBytes = New-Object byte[] 6
        $random = [Security.Cryptography.RandomNumberGenerator]::Create()
        try {
            $random.GetBytes($randomBytes)
        } finally {
            $random.Dispose()
        }
        $code = [BitConverter]::ToString($randomBytes).Replace('-', '')
        $expires = [DateTime]::UtcNow.AddMinutes(5)
        $pending = [ordered]@{
            Version = 1
            DeviceId = $deviceId.ToLowerInvariant()
            DeviceName = $deviceName
            Platform = $platform
            CodeHash = Get-PairingCodeHash -Code $code
            ExpiresAtUtc = $expires.ToString('o')
            ClaimedByUserId = ''
            ClaimedAtUtc = ''
        }
        $pendingPath = Join-Path $script:deviceDirectory ('pending-' + $deviceId.ToLowerInvariant() + '.json')
        $temporaryPath = $pendingPath + '.tmp'
        ConvertTo-Json -InputObject $pending -Depth 5 |
            Set-Content -LiteralPath $temporaryPath -Encoding UTF8
        Move-Item -LiteralPath $temporaryPath -Destination $pendingPath -Force
        Write-GatewayResponse -Context $Context -StatusCode 200 -Payload @{
            code = $code
            expiresAt = $expires.ToString('o')
        }
        return
    }

    if ($Context.Request.HttpMethod -eq 'GET' -and $path -eq '/v1/pair/status') {
        $deviceId = [string]$Context.Request.QueryString['deviceId']
        if ($deviceId -notmatch '^[A-Fa-f0-9]{32}$') {
            Write-GatewayResponse -Context $Context -StatusCode 400 -Payload @{ error = 'Некорректный идентификатор устройства.' }
            return
        }
        $registry = Get-DeviceRegistry
        $device = @($registry.Devices | Where-Object { [string]$_.DeviceId -eq $deviceId }) | Select-Object -First 1
        if ($null -ne $device) {
            Write-GatewayResponse -Context $Context -StatusCode 200 -Payload @{ state = 'paired' }
            return
        }
        $pendingPath = Join-Path $script:deviceDirectory ('pending-' + $deviceId.ToLowerInvariant() + '.json')
        if (Test-Path -LiteralPath $pendingPath) {
            $pending = Get-Content -LiteralPath $pendingPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $expiry = [DateTime]::MinValue
            if ([DateTime]::TryParse(
                [string]$pending.ExpiresAtUtc,
                [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::RoundtripKind,
                [ref]$expiry
            ) -and $expiry.ToUniversalTime() -gt [DateTime]::UtcNow) {
                Write-GatewayResponse -Context $Context -StatusCode 200 -Payload @{ state = 'pending' }
                return
            }
        }
        Write-GatewayResponse -Context $Context -StatusCode 200 -Payload @{ state = 'expired' }
        return
    }

    Write-GatewayResponse -Context $Context -StatusCode 404 -Payload @{ error = 'Неизвестный адрес шлюза.' }
}

function Start-DeviceGateway {
    $createdNew = $false
    $gatewayMutex = New-Object System.Threading.Mutex($false, 'Local\FanPilotDeviceGateway', [ref]$createdNew)
    if (-not $createdNew) {
        return
    }
    $listener = New-Object Net.HttpListener
    try {
        if (-not (Test-Path -LiteralPath $script:deviceDirectory)) {
            New-Item -ItemType Directory -Path $script:deviceDirectory -Force | Out-Null
        }
        $listener.Prefixes.Add('http://+:' + $script:gatewayPort + '/')
        $listener.Start()
        Set-Content -LiteralPath $script:gatewayPidPath -Value $PID -Encoding ASCII
        Write-BotLog ('Шлюз сопряжения устройств запущен на локальной сети, порт ' + $script:gatewayPort + '.')
        $pending = $listener.BeginGetContext($null, $null)
        while (-not (Test-Path -LiteralPath $script:stopPath)) {
            if ($ParentProcessId -gt 0 -and
                $null -eq (Get-Process -Id $ParentProcessId -ErrorAction SilentlyContinue)) {
                break
            }
            if (-not $pending.AsyncWaitHandle.WaitOne(1000)) {
                continue
            }
            $context = $listener.EndGetContext($pending)
            $pending = $listener.BeginGetContext($null, $null)
            try {
                Invoke-GatewayRequest -Context $context
            } catch {
                Write-BotLog ('Ошибка шлюза сопряжения: ' + $_.Exception.Message)
                try {
                    Write-GatewayResponse -Context $context -StatusCode 500 -Payload @{ error = 'Внутренняя ошибка шлюза.' }
                } catch {
                    $context.Response.Close()
                }
            }
        }
    } finally {
        if ($listener.IsListening) {
            $listener.Stop()
        }
        $listener.Close()
        if (Test-Path -LiteralPath $script:gatewayPidPath) {
            $runningPid = Get-Content -LiteralPath $script:gatewayPidPath -Raw -ErrorAction SilentlyContinue
            if ([string]$runningPid -eq [string]$PID) {
                Remove-Item -LiteralPath $script:gatewayPidPath -Force -ErrorAction SilentlyContinue
            }
        }
        $gatewayMutex.Dispose()
    }
}

function Start-DeviceGatewayWorker {
    if (Test-Path -LiteralPath $script:gatewayPidPath) {
        $gatewayPid = 0
        if ([int]::TryParse(
            (Get-Content -LiteralPath $script:gatewayPidPath -Raw -ErrorAction SilentlyContinue),
            [ref]$gatewayPid
        ) -and (Get-Process -Id $gatewayPid -ErrorAction SilentlyContinue)) {
            return
        }
        Remove-Item -LiteralPath $script:gatewayPidPath -Force -ErrorAction SilentlyContinue
    }
    $powerShellPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' +
        $PSCommandPath + '" -ConfigPath "' + $ConfigPath + '" -GatewayOnly -ParentProcessId ' + $PID
    Start-Process -FilePath $powerShellPath -ArgumentList $arguments -WindowStyle Hidden | Out-Null
}

if ($GatewayOnly) {
    try {
        Start-DeviceGateway
        exit 0
    } catch {
        Write-BotLog ('Шлюз сопряжения остановлен из-за ошибки: ' + $_.Exception.Message)
        throw
    }
}

function Invoke-ImmediatePowerAction {
    param(
        [ValidateSet('shutdown', 'restart')]
        [string]$Action,
        [long]$ChatId
    )
    $verb = if ($Action -eq 'shutdown') { 'Выключение' } else { 'Перезагрузка' }
    Send-BotMessage -ChatId $ChatId -Text "⛔ $verb отключено: сначала требуется безопасная установка обновлений Windows."
    Write-BotLog "Отклонено действие ${Action}: обязательный сценарий установки обновлений ещё не реализован."
}

function Invoke-SessionAction {
    param(
        [ValidateSet('sleep', 'lock')]
        [string]$Action,
        [long]$ChatId
    )
    if (-not ('FanPilotSessionActions' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class FanPilotSessionActions
{
    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool LockWorkStation();

    [DllImport("powrprof.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool SetSuspendState(bool hibernate, bool forceCritical, bool disableWakeEvent);
}
'@ -ErrorAction Stop
    }
    if ($Action -eq 'lock') {
        Send-BotMessage -ChatId $ChatId -Text '🔒 Блокирую текущий сеанс Windows.'
        if (-not [FanPilotSessionActions]::LockWorkStation()) {
            throw 'Windows не смогла заблокировать текущий интерактивный сеанс.'
        }
        Write-BotLog 'Владелец заблокировал сеанс Windows через Telegram.'
    } else {
        Send-BotMessage -ChatId $ChatId -Text '🌙 Перевожу компьютер в спящий режим.'
        if (-not [FanPilotSessionActions]::SetSuspendState($false, $false, $false)) {
            throw 'Windows не смогла перейти в спящий режим; проверьте поддержку сна в настройках питания.'
        }
        Write-BotLog 'Владелец перевёл компьютер в спящий режим через Telegram.'
    }
}

function ConvertTo-DelaySeconds {
    param([string]$Text)
    $pattern = '(?i)(?<value>\d{1,9})\s*(?<unit>дней|дня|день|дн|д|days?|d|часов|часа|час|ч|hours?|h|минут|минута|минуты|мин|м|minutes?|mins?|m|секунд|секунда|секунды|сек|с|seconds?|secs?|s)(?=\s|$)'
    $matches = [regex]::Matches($Text, $pattern)
    if ($matches.Count -eq 0) {
        throw 'Не понял длительность. Примеры: 30 секунд, 15 мин, 2 часа, 1 день или 1ч 30м.'
    }

    $remaining = [regex]::Replace($Text, $pattern, '')
    $remaining = [regex]::Replace($remaining, '(?i)[\s,;и]+', '')
    if ($remaining.Length -gt 0) {
        throw 'Укажи только число и единицу времени, например: 15 мин или 2 часа.'
    }

    [long]$totalSeconds = 0
    foreach ($match in $matches) {
        [long]$value = 0
        if (-not [long]::TryParse($match.Groups['value'].Value, [ref]$value) -or $value -le 0) {
            throw 'Длительность должна содержать положительные числа.'
        }
        $unit = $match.Groups['unit'].Value.ToLowerInvariant()
        if ($unit -match '^(д|дн|день|дня|дней|d|day|days)$') {
            $multiplier = 86400
        } elseif ($unit -match '^(ч|час|часа|часов|h|hour|hours)$') {
            $multiplier = 3600
        } elseif ($unit -match '^(м|мин|минута|минуты|минут|m|min|mins|minute|minutes)$') {
            $multiplier = 60
        } else {
            $multiplier = 1
        }
        if ($value -gt [long]::MaxValue / $multiplier) {
            throw 'Это время слишком велико.'
        }
        $totalSeconds += $value * $multiplier
        if ($totalSeconds -gt 315360000) {
            throw 'Максимальная длительность таймера — 10 лет.'
        }
    }
    if ($totalSeconds -le 0) {
        throw 'Длительность должна быть больше нуля.'
    }
    return $totalSeconds
}

function Start-ShutdownTimer {
    param(
        [string]$DurationText,
        [long]$ChatId
    )
    Send-BotMessage -ChatId $ChatId -Text '⛔ Таймер выключения отключён: сначала требуется безопасная установка обновлений Windows.'
    Write-BotLog 'Отклонена установка таймера: обязательный сценарий установки обновлений ещё не реализован.'
}

function Clear-ManagedShutdownTimer {
    if (-not (Test-Path -LiteralPath $script:timerPath)) {
        return $null
    }
    $process = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\shutdown.exe') -ArgumentList @('/a') -Wait -PassThru -NoNewWindow
    Remove-Item -LiteralPath $script:timerPath -Force -ErrorAction Stop
    $script:scheduledAction = $null
    return [int]$process.ExitCode
}

function Stop-ShutdownTimer {
    param([long]$ChatId)
    $script:awaitingTimerInput = $null
    $exitCode = Clear-ManagedShutdownTimer
    if ($null -eq $exitCode) {
        Send-BotMessage -ChatId $ChatId -Text 'Таймер FanPilot не запущен.'
    } elseif ($exitCode -eq 0) {
        Send-BotMessage -ChatId $ChatId -Text '✅ Таймер выключения отменён.'
        Write-BotLog 'Владелец отменил таймер выключения.'
    } elseif ($exitCode -eq 1116) {
        Send-BotMessage -ChatId $ChatId -Text 'Активного таймера Windows уже нет.'
        Write-BotLog 'Удалена устаревшая запись о таймере выключения.'
    } else {
        throw 'Windows не смогла отменить таймер выключения.'
    }
}

function Answer-Callback {
    param(
        [string]$CallbackId,
        [string]$Text
    )
    if (-not $CallbackId) {
        return
    }
    $body = @{ callback_query_id = $CallbackId }
    if ($Text) {
        $body.text = $Text
        $body.show_alert = 'false'
    }
    try {
        $null = Invoke-TelegramApi -Method 'answerCallbackQuery' -Body $body
    } catch {
        Write-BotLog ('Telegram не подтвердил визуальное нажатие кнопки; команда продолжает обрабатываться: ' + $_.Exception.Message)
    }
}

function Get-MainKeyboard {
    return @{
        inline_keyboard = @(
            @(
                @{ text = '📊 Статус ПК'; callback_data = 'status' },
                @{ text = '🌅 Разбудить устройство'; callback_data = 'wake' }
            ),
            @(
                @{ text = '💻 Устройства'; callback_data = 'devices' }
            ),
            @(
                @{ text = '🌙 Сон'; callback_data = 'sleep' },
                @{ text = '🔒 Блокировка'; callback_data = 'lock' }
            ),
            @(
                @{ text = '⏻ Завершение работы'; callback_data = 'shutdown' },
                @{ text = '🔄 Перезагрузка'; callback_data = 'restart' }
            ),
            @(
                @{ text = '⏲ Таймер выключения'; callback_data = 'timer' },
                @{ text = '✖️ Отменить таймер'; callback_data = 'cancel' }
            ),
            @(
                @{ text = '🔊 Громкость +'; callback_data = 'volume_up' },
                @{ text = '🔉 Громкость -'; callback_data = 'volume_down' },
                @{ text = '🔇 Выкл.Звук'; callback_data = 'mute' }
            )

        )
    }
}

function Get-WebAppReplyKeyboard {
    if (-not $script:webAppUrl) {
        return $null
    }
    $button = @{
        text = '✨ Открыть панель FanPilot'
        web_app = @{ url = $script:webAppUrl }
    }
    return @{
        keyboard = @(,(@($button)))
        is_persistent = $true
        resize_keyboard = $true
        one_time_keyboard = $false
        input_field_placeholder = 'Управление FanPilot'
    }
}

function Send-WebAppReplyKeyboard {
    param([long]$ChatId)
    $keyboard = Get-WebAppReplyKeyboard
    if ($null -ne $keyboard) {
        Send-BotMessage -ChatId $ChatId -Text '✨ Веб-панель FanPilot доступна с кнопки под строкой ввода.' -Keyboard $keyboard
    }
}

function Get-DeviceStatus {
    $operatingSystem = Get-CimInstance Win32_OperatingSystem
    $computer = [Environment]::MachineName
    $bootTime = $operatingSystem.LastBootUpTime
    $uptime = (Get-Date) - $bootTime
    $power = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
    $powerText = if ($power) { 'от батареи/ИБП' } else { 'стационарное питание' }
    return "🖥 $computer`n🟢 Компьютер включён`n⏱ Время работы: $([int]$uptime.TotalHours) ч $($uptime.Minutes) мин`n🔋 Питание: $powerText"
}

function Get-DevicesSummary {
    $registry = Get-DeviceRegistry
    $devices = @($registry.Devices | Where-Object { $null -ne $_ })
    if ($devices.Count -eq 0) {
        return 'Пока нет привязанных устройств. Запустите привязку в приложении и отправьте боту /pair КОД.'
    }

    $lines = @('💻 Сопряжённые устройства:')
    foreach ($device in $devices | Select-Object -First 30) {
        $id = [string]$device.DeviceId
        $shortId = if ($id.Length -gt 8) { $id.Substring($id.Length - 8) } else { $id }
        $lines += ('• ' + [string]$device.Name + ' (' + [string]$device.Platform + ') · ' + $shortId)
    }
    if ($devices.Count -gt 30) {
        $lines += ('Показаны первые 30 из ' + $devices.Count + ' устройств.')
    }
    return ($lines -join "`n")
}

function Send-WakePacket {
    param([string]$MacAddress)
    if ($MacAddress -notmatch '^(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$') {
        throw 'Для Wake-on-LAN не задан правильный целевой MAC-адрес.'
    }
    $bytes = [byte[]]@($MacAddress -split '[:-]' | ForEach-Object { [Convert]::ToByte($_, 16) })
    $packet = New-Object byte[] 102
    for ($i = 0; $i -lt 6; $i++) {
        $packet[$i] = 255
    }
    for ($i = 0; $i -lt 16; $i++) {
        [Array]::Copy($bytes, 0, $packet, 6 + ($i * 6), 6)
    }
    $udp = New-Object Net.Sockets.UdpClient
    try {
        $udp.EnableBroadcast = $true
        $endpoint = New-Object Net.IPEndPoint([Net.IPAddress]::Broadcast, 9)
        if ($udp.Send($packet, $packet.Length, $endpoint) -ne $packet.Length) {
            throw 'Wake-on-LAN пакет отправлен не полностью.'
        }
    } finally {
        $udp.Dispose()
    }
}

function Register-PairedOwner {
    param(
        [string]$PairCode,
        [string]$FromId,
        [string]$ChatId,
        [string]$ChatType
    )
    if ($ChatType -ne 'private' -or $FromId -notmatch '^\d{5,15}$' -or $FromId -ne $ChatId) {
        return $false
    }
    $config = Read-BotConfig
    if ($config.AllowedUserId -or -not $config.PairingCodeHash -or -not $config.PairingExpiresUtc) {
        return $false
    }
    $expiry = [DateTime]::MinValue
    if (-not [DateTime]::TryParse(
        [string]$config.PairingExpiresUtc,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind,
        [ref]$expiry
    ) -or $expiry.ToUniversalTime() -lt [DateTime]::UtcNow) {
        return $false
    }

    $bytes = [Text.Encoding]::UTF8.GetBytes($PairCode.ToUpperInvariant())
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $receivedHash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
    } finally {
        $sha.Dispose()
    }
    if (-not [string]::Equals($receivedHash, [string]$config.PairingCodeHash, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }

    $config.AllowedUserId = $FromId
    $config.AllowedChatId = $ChatId
    $config.PairingCodeHash = ''
    $config.PairingExpiresUtc = ''
    Save-BotConfig -Data $config
    $script:ownerId = $FromId
    return $true
}

try {
    $createdNew = $false
    $script:instanceMutex = New-Object System.Threading.Mutex($false, 'Local\FanPilotTelegramBot', [ref]$createdNew)
    if (-not $createdNew) {
        Write-BotLog 'Другой экземпляр бота уже выполняется.'
        exit 0
    }

    $config = Read-BotConfig
    $protected = ConvertTo-SecureString ([string]$config.TokenProtected)
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($protected)
    try {
        $script:botToken = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }

    if ($script:botToken -notmatch '^\d{5,15}:[A-Za-z0-9_-]{25,}$') {
        throw 'Защищённый токен бота не соответствует ожидаемому формату.'
    }
    $script:ownerId = [string]$config.AllowedUserId
    $script:targetMac = [string]$config.WakeMac
    $script:webAppUrl = [string]$config.WebAppUrl
    if ($script:webAppUrl) {
        $parsedWebAppUrl = $null
        if (-not [Uri]::TryCreate($script:webAppUrl, [UriKind]::Absolute, [ref]$parsedWebAppUrl) -or
            $parsedWebAppUrl.Scheme -ne 'https' -or
            -not [string]::IsNullOrEmpty($parsedWebAppUrl.UserInfo)) {
            throw 'Ссылка Mini App должна быть безопасным HTTPS-адресом без данных входа.'
        }
    }
    Start-DeviceGatewayWorker

    $null = Invoke-TelegramApi -Method 'deleteWebhook' -Body @{ drop_pending_updates = 'true' }
    $bot = Invoke-TelegramApi -Method 'getMe' -Body @{}
    $null = Invoke-TelegramApi -Method 'deleteMyCommands' -Body @{}
    Set-Content -LiteralPath $script:pidPath -Value $PID -Encoding ASCII
    $ownerPaired = [bool]$script:ownerId
    $pairExpiry = [DateTime]::MinValue
    $pairingActive = $false
    if (-not $ownerPaired -and $config.PairingExpiresUtc -and [DateTime]::TryParse(
        [string]$config.PairingExpiresUtc,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind,
        [ref]$pairExpiry
    )) {
        $pairingActive = $pairExpiry.ToUniversalTime() -gt [DateTime]::UtcNow
    }
    if (-not $ownerPaired -and -not $pairingActive) {
        throw 'Владелец не сопряжён или код привязки истёк. Выпустите новый код в FanPilot и запустите бота снова.'
    }
    Write-BotLog ('Бот запущен; имя: ' + [string]$bot.username + '; требуется привязка владельца: ' + (-not $ownerPaired) + '.')
    if ($ownerPaired) {
        try {
            Send-WebAppReplyKeyboard -ChatId ([long]$script:ownerId)
            Send-BotMessage -ChatId ([long]$script:ownerId) -Text '✅ FanPilot снова в сети. Выключение, перезагрузка и таймер отключены до внедрения обязательной установки обновлений.' -Keyboard (Get-MainKeyboard)
            Write-BotLog 'Обновлённое меню управления отправлено привязанному владельцу.'
        } catch {
            Write-BotLog ('Не удалось отправить владельцу обновлённое меню: ' + $_.Exception.Message)
        }
    }

    while (-not (Test-Path -LiteralPath $script:stopPath)) {
        try {
            $body = @{
                offset = $script:updateOffset.ToString()
                timeout = '20'
                allowed_updates = '["message","callback_query"]'
            }
            $updates = @(Invoke-TelegramApi -Method 'getUpdates' -Body $body)
            foreach ($update in $updates) {
                $script:updateOffset = [long]$update.update_id + 1
                $message = $update.message
                $callback = $update.callback_query
                $fromId = if ($callback) { [string]$callback.from.id } elseif ($message) { [string]$message.from.id } else { '' }
                $chatId = if ($callback) { [string]$callback.message.chat.id } elseif ($message) { [string]$message.chat.id } else { '' }
                $chatType = if ($callback) { [string]$callback.message.chat.type } elseif ($message) { [string]$message.chat.type } else { '' }

                if (-not $script:ownerId) {
                    if ($message -and [string]$message.text -match '^/pair(?:@\w+)?\s+([A-Fa-f0-9]{10})$') {
                        $pairCode = $Matches[1]
                        if (Register-PairedOwner -PairCode $pairCode -FromId $fromId -ChatId $chatId -ChatType $chatType) {
                            Send-BotMessage -ChatId ([long]$chatId) -Text '✅ Этот Telegram-аккаунт привязан как единственный владелец. Теперь управление доступно только в вашем личном чате.'
                            Send-WebAppReplyKeyboard -ChatId ([long]$chatId)
                            Send-BotMessage -ChatId ([long]$chatId) -Text 'Выберите действие:' -Keyboard (Get-MainKeyboard)
                            Write-BotLog ('Владелец успешно сопряжён: ' + $fromId + '.')
                        } else {
                            Write-BotLog ('Отклонён неверный, просроченный или непубличный код привязки.')
                        }
                    }
                    continue
                }

                if ($fromId -ne $script:ownerId -or $chatId -ne $script:ownerId -or $chatType -ne 'private') {
                    if ($callback) {
                        Answer-Callback -CallbackId ([string]$callback.id) -Text 'Доступ запрещён.'
                    }
                    continue
                }

                if ($message -and $message.web_app_data) {
                    try {
                        $webAppPayload = ConvertFrom-Json -InputObject ([string]$message.web_app_data.data)
                        $webAppAction = [string]$webAppPayload.action
                        if ($webAppAction -notin @('status', 'wake', 'shutdown', 'restart', 'sleep', 'lock', 'timer', 'cancel')) {
                            throw 'Неизвестное действие панели.'
                        }
                        if ($webAppAction -eq 'status') {
                            Send-BotMessage -ChatId ([long]$chatId) -Text (Get-DeviceStatus) -Keyboard (Get-MainKeyboard)
                        } elseif ($webAppAction -eq 'wake') {
                            if ($script:targetMac -notmatch '^(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$') {
                                throw 'Wake-on-LAN не настроен. Сначала задайте MAC-адрес в FanPilot.'
                            }
                            Send-WakePacket -MacAddress $script:targetMac
                            Send-BotMessage -ChatId ([long]$chatId) -Text ('🌅 Wake-on-LAN отправлен на ' + $script:targetMac + '.')
                            Write-BotLog ('Владелец отправил Wake-on-LAN на ' + $script:targetMac + '.')
                        } elseif ($webAppAction -in @('shutdown', 'restart')) {
                            Invoke-ImmediatePowerAction -Action $webAppAction -ChatId ([long]$chatId)
                        } elseif ($webAppAction -in @('sleep', 'lock')) {
                            Invoke-SessionAction -Action $webAppAction -ChatId ([long]$chatId)
                        } elseif ($webAppAction -eq 'timer') {
                            $script:awaitingTimerInput = @{ ChatId = [long]$chatId; Expires = (Get-Date).AddMinutes(10) }
                            Send-BotMessage -ChatId ([long]$chatId) -Text '⏲ Напишите через сколько выключить ПК: например «30 секунд», «15 мин», «2 часа», «1 день» или «1ч 30м». Напишите «отмена», чтобы выйти.'
                        } else {
                            Stop-ShutdownTimer -ChatId ([long]$chatId)
                        }
                    } catch {
                        Send-BotMessage -ChatId ([long]$chatId) -Text ('Не удалось выполнить запрос панели: ' + $_.Exception.Message) -Keyboard (Get-MainKeyboard)
                        Write-BotLog ('Ошибка запроса Mini App: ' + $_.Exception.Message)
                    }
                    continue
                }

                if ($callback) {
                    $data = [string]$callback.data
                    switch -Regex ($data) {
                        '^ask:wake$' { $data = 'wake'; break }
                        '^ask:shutdown$' { $data = 'shutdown'; break }
                        '^ask:restart$' { $data = 'restart'; break }
                    }
                    Answer-Callback -CallbackId ([string]$callback.id) -Text 'Выполняю…'
                    try {
                        if ($data -match '^pair:approve:([A-Fa-f0-9]{32})$') {
                            $deviceId = $Matches[1]
                            $device = Approve-PendingDevicePairing -DeviceId $deviceId -OwnerId $script:ownerId
                            if ($null -eq $device) {
                                Send-BotMessage -ChatId ([long]$chatId) -Text 'Запрос привязки истёк или больше недоступен. Запросите новый код в приложении.'
                            } else {
                                Send-BotMessage -ChatId ([long]$chatId) -Text ('✅ Устройство добавлено: ' + [string]$device.Name + ' (' + [string]$device.Platform + ').')
                            }
                        } elseif ($data -match '^pair:reject:([A-Fa-f0-9]{32})$') {
                            $deviceId = $Matches[1]
                            Remove-PendingDevicePairing -DeviceId $deviceId
                            Send-BotMessage -ChatId ([long]$chatId) -Text 'Запрос привязки отклонён.'
                        } elseif ($data -eq 'devices') {
                            Send-BotMessage -ChatId ([long]$chatId) -Text (Get-DevicesSummary) -Keyboard (Get-MainKeyboard)
                        } elseif ($data -eq 'menu') {
                            Send-BotMessage -ChatId ([long]$chatId) -Text 'Выберите нужное действие:' -Keyboard (Get-MainKeyboard)
                        } elseif ($data -eq 'status') {
                            Send-BotMessage -ChatId ([long]$chatId) -Text (Get-DeviceStatus) -Keyboard (Get-MainKeyboard)
                        } elseif ($data -eq 'wake') {
                            if ($script:targetMac -notmatch '^(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$') {
                                throw 'Wake-on-LAN не настроен. Укажите MAC-адрес устройства в FanPilot.'
                            }
                            Send-WakePacket -MacAddress $script:targetMac
                            Send-BotMessage -ChatId ([long]$chatId) -Text ('🌅 Wake-on-LAN отправлен на ' + $script:targetMac + '.')
                            Write-BotLog ('Владелец отправил Wake-on-LAN на ' + $script:targetMac + '.')
                        } elseif ($data -in @('shutdown', 'restart')) {
                            Invoke-ImmediatePowerAction -Action $data -ChatId ([long]$chatId)
                        } elseif ($data -in @('sleep', 'lock')) {
                            Invoke-SessionAction -Action $data -ChatId ([long]$chatId)
                        } elseif ($data -eq 'timer') {
                            $script:awaitingTimerInput = @{ ChatId = [long]$chatId; Expires = (Get-Date).AddMinutes(10) }
                            Send-BotMessage -ChatId ([long]$chatId) -Text '⏲ Напишите через сколько выключить ПК: например «30 секунд», «15 мин», «2 часа», «1 день» или «1ч 30м». Напишите «отмена», чтобы выйти.'
                        } elseif ($data -eq 'cancel') {
                            Stop-ShutdownTimer -ChatId ([long]$chatId)
                        } else {
                            Send-BotMessage -ChatId ([long]$chatId) -Text 'Неизвестная кнопка. Откройте меню командой /start.' -Keyboard (Get-MainKeyboard)
                        }
                    } catch {
                        Send-BotMessage -ChatId ([long]$chatId) -Text ('⚠️ ' + $_.Exception.Message) -Keyboard (Get-MainKeyboard)
                        Write-BotLog ('Команда завершилась ошибкой: ' + $_.Exception.Message)
                    }
                    continue
                }

                $text = ([string]$message.text).Trim()
                if ($text -match '^/pair(?:@\w+)?\s+([A-Fa-f0-9]{12})$') {
                    $pairCode = $Matches[1]
                    $pendingMatch = Claim-PendingDevicePairing -Code $pairCode -OwnerId $script:ownerId
                    if ($null -eq $pendingMatch) {
                        Send-BotMessage -ChatId ([long]$chatId) -Text 'Код неверный, уже использован или истёк. Запросите новый код в приложении.'
                    } else {
                        $deviceId = [string]$pendingMatch.DeviceId
                        $shortId = $deviceId.Substring($deviceId.Length - 8)
                        $keyboard = @{
                            inline_keyboard = @(
                                @(
                                    @{ text = '✅ Подтвердить'; callback_data = 'pair:approve:' + $deviceId },
                                    @{ text = '✖️ Отклонить'; callback_data = 'pair:reject:' + $deviceId }
                                )
                            )
                        }
                        Send-BotMessage -ChatId ([long]$chatId) `
                            -Text ('Новое устройство просит доступ:`n🖥 ' + [string]$pendingMatch.DeviceName + `
                                "`n💻 " + [string]$pendingMatch.Platform + "`n🔑 ID …" + $shortId +
                                "`n`nСверьте ID в приложении и подтвердите только своё устройство.") `
                            -Keyboard $keyboard
                    }
                    continue
                } elseif ($text -match '^/devices(?:@\w+)?$') {
                    Send-BotMessage -ChatId ([long]$chatId) -Text (Get-DevicesSummary) -Keyboard (Get-MainKeyboard)
                    continue
                }

                if ($script:awaitingTimerInput -and
                    $script:awaitingTimerInput.ChatId -eq [long]$chatId -and
                    $script:awaitingTimerInput.Expires -ge (Get-Date) -and
                    $text -notmatch '^/') {
                    if ($text -match '^(?i:отмена|cancel)$') {
                        $script:awaitingTimerInput = $null
                        Send-BotMessage -ChatId ([long]$chatId) -Text 'Настройка таймера отменена.' -Keyboard (Get-MainKeyboard)
                    } else {
                        try {
                            Start-ShutdownTimer -DurationText $text -ChatId ([long]$chatId)
                            $script:awaitingTimerInput = $null
                            Send-BotMessage -ChatId ([long]$chatId) -Text 'Меню управления:' -Keyboard (Get-MainKeyboard)
                        } catch {
                            $script:awaitingTimerInput.Expires = (Get-Date).AddMinutes(10)
                            Send-BotMessage -ChatId ([long]$chatId) -Text ('⚠️ ' + $_.Exception.Message + "`nПопробуйте ещё раз или напишите «отмена».")
                        }
                    }
                    continue
                }

                if ($text -match '^/(?:start|menu)(?:@\w+)?$') {
                    Send-WebAppReplyKeyboard -ChatId ([long]$chatId)
                    Send-BotMessage -ChatId ([long]$chatId) -Text '👋 FanPilot — пульт управления вашим ПК. Выберите действие кнопкой ниже.' -Keyboard (Get-MainKeyboard)
                } elseif ($text -match '^/status(?:@\w+)?$') {
                    Send-BotMessage -ChatId ([long]$chatId) -Text (Get-DeviceStatus) -Keyboard (Get-MainKeyboard)
                } elseif ($text -match '^/timer(?:@\w+)?$') {
                    $script:awaitingTimerInput = @{ ChatId = [long]$chatId; Expires = (Get-Date).AddMinutes(10) }
                    Send-BotMessage -ChatId ([long]$chatId) -Text '⏲ Напишите через сколько выключить ПК: например «30 секунд», «15 мин», «2 часа», «1 день» или «1ч 30м». Напишите «отмена», чтобы выйти.'
                } elseif ($text -match '^/cancel(?:@\w+)?$') {
                    Stop-ShutdownTimer -ChatId ([long]$chatId)
                } elseif ($text -match '^/shutdown(?:@\w+)?$') {
                    Invoke-ImmediatePowerAction -Action 'shutdown' -ChatId ([long]$chatId)
                } elseif ($text -match '^/restart(?:@\w+)?$') {
                    Invoke-ImmediatePowerAction -Action 'restart' -ChatId ([long]$chatId)
                } elseif ($text -match '^/sleep(?:@\w+)?$') {
                    Invoke-SessionAction -Action 'sleep' -ChatId ([long]$chatId)
                } elseif ($text -match '^/lock(?:@\w+)?$') {
                    Invoke-SessionAction -Action 'lock' -ChatId ([long]$chatId)
                } elseif ($text -match '^/help(?:@\w+)?$') {
                    Send-WebAppReplyKeyboard -ChatId ([long]$chatId)
                    Send-BotMessage -ChatId ([long]$chatId) -Text 'Используйте кнопки для управления компьютером. Выключение, перезагрузка и таймер временно отключены до внедрения обязательной установки обновлений Windows.' -Keyboard (Get-MainKeyboard)
                } elseif ($text -match '^/pair(?:@\w+)?\s+([A-Fa-f0-9]{10})$') {
                    Send-BotMessage -ChatId ([long]$chatId) -Text 'Бот уже привязан. Повторное сопряжение отклонено.'
                } else {
                    Send-BotMessage -ChatId ([long]$chatId) -Text 'Неизвестная команда. Используйте кнопки ниже.' -Keyboard (Get-MainKeyboard)
                }
            }
        } catch {
            Write-BotLog ('Ошибка цикла: ' + $_.Exception.Message)
            Start-Sleep -Seconds 3
        }
    }
    Write-BotLog 'Получен запрос на штатную остановку.'
} catch {
    Write-BotLog ('Бот остановлен из-за ошибки: ' + $_.Exception.Message)
    throw
} finally {
    if (Test-Path -LiteralPath $script:pidPath) {
        $runningPid = Get-Content -LiteralPath $script:pidPath -Raw -ErrorAction SilentlyContinue
        if ([string]$runningPid -eq [string]$PID) {
            Remove-Item -LiteralPath $script:pidPath -Force -ErrorAction SilentlyContinue
        }
    }
    if ($null -ne $script:instanceMutex) {
        $script:instanceMutex.Dispose()
    }
    if ($script:botToken) {
        $script:botToken = $null
    }
}

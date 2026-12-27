param(
    [Parameter(Mandatory=$true)][string]$ServerUrl,
    [Parameter(Mandatory=$true)][string]$ClientToken,
    [string]$UsbIpHost = "",
    [int]$PollSeconds = 3
)

if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Host "PowerShell 7+ is required. Current version: $($PSVersionTable.PSVersion)" -ForegroundColor Red
    Write-Host "Install: winget install Microsoft.PowerShell" -ForegroundColor Yellow
    Start-Sleep -Seconds 10
    exit 1
}

$ErrorActionPreference = "Stop"

try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$OutputEncoding = [System.Text.Encoding]::UTF8

$DataDir     = "C:\ProgramData\usbip-agent"
$GenFile     = Join-Path $DataDir "last-gen.txt"
$LabelsCache = Join-Path $DataDir "labels-cache.json"
$LoopErrFile = Join-Path $DataDir "last-error.txt"
$EtagFile    = Join-Path $DataDir "script-etag.txt"
$LastUpdateFile = Join-Path $DataDir "last-update.txt"
$LabelScanSeconds = 60
$UpdateCheckInterval = 100
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

if (-not $UsbIpHost) {
    $UsbIpHost = ([System.Uri]$ServerUrl).Host
}

$headers = @{ "X-Client-Token" = $ClientToken }

$script:localEtag = ''
if (Test-Path -LiteralPath $EtagFile) {
    $script:localEtag = (Get-Content -LiteralPath $EtagFile -Raw).Trim()
}

function Resolve-UsbIp {
    $candidates = @(
        'C:\Program Files\USBip\usbip.exe',
        'C:\Program Files (x86)\USBip\usbip.exe'
    )
    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path) { return $path }
    }
    $cmd = Get-Command 'usbip.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

function Invoke-UsbIp([string]$Exe, [string[]]$Arguments) {
    $ErrorActionPreference = "Continue"
    $lines = @(& $Exe @Arguments 2>&1 | ForEach-Object { "$_" })
    return @{ Code = $LASTEXITCODE; Lines = $lines; Text = ($lines -join ' ').Trim() }
}

function Send-Heartbeat {
    return Invoke-RestMethod -Uri "$ServerUrl/api.php?action=state&client=1" -Headers $headers -TimeoutSec 5
}

function Send-Ack($Body) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 3))
    Invoke-RestMethod -Method Post -Uri "$ServerUrl/api.php?action=client-ack" -Headers $headers -ContentType "application/json; charset=utf-8" -Body $bytes -TimeoutSec 5 | Out-Null
}

function Test-ScriptUpdate {
    if (Test-Path -LiteralPath $LastUpdateFile) {
        try {
            $lastUpdate = [DateTime]::Parse((Get-Content -LiteralPath $LastUpdateFile -Raw).Trim())
            if ((Get-Date) - $lastUpdate -lt (New-TimeSpan -Minutes 5)) {
                return $false
            }
        } catch {}
    }

    $newFile = "$ScriptPath.new"
    $batFile = "$DataDir\update-restart.bat"

    try {
        $reqHeaders = @{}
        if ($script:localEtag) {
            $reqHeaders['If-None-Match'] = $script:localEtag
        }

        $response = Invoke-WebRequest -Uri "$ServerUrl/api.php?action=download&file=client-sync.ps1" -Headers $reqHeaders -UseBasicParsing -TimeoutSec 5 -SkipHttpErrorCheck

        if ($response.StatusCode -eq 304) {
            return $false
        }

        if ($response.StatusCode -ne 200) {
            return $false
        }

        $newEtag = $response.Headers['ETag']
        if (-not $newEtag -or $newEtag -eq $script:localEtag) {
            return $false
        }

        [System.IO.File]::WriteAllText($newFile, $response.Content, [System.Text.Encoding]::UTF8)
    } catch {
        return $false
    }

    $batContent = @"
@echo off
timeout /t 2 /nobreak >nul
copy /y "$newFile" "$ScriptPath"
echo $newEtag> "$EtagFile"
schtasks /run /tn "UsbipAgent"
del "%~f0"
"@
    [System.IO.File]::WriteAllText($batFile, $batContent, [System.Text.Encoding]::ASCII)

    Set-Content -LiteralPath $LastUpdateFile -Value (Get-Date).ToString('o') -NoNewline

    Start-Process -FilePath "cmd.exe" -ArgumentList "/c `"$batFile`"" -WindowStyle Hidden
    Stop-ScheduledTask -TaskName UsbipAgent -ErrorAction SilentlyContinue

    return $true
}

function Sync-Devices([string]$Exe) {
    $errors = @()
    $attached = 0
    $beat = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $port = Invoke-UsbIp $Exe @('port')
        if ($port.Code -ne 0) { $errors += "usbip port: $($port.Text)" }
        foreach ($line in $port.Lines) {
            if ($line -match 'Port\s+(\d+):') {
                $res = Invoke-UsbIp $Exe @('detach', '-p', $Matches[1])
                if ($res.Code -ne 0) { $errors += "detach: $($res.Text)" }
            }
        }
        Start-Sleep -Milliseconds 400

        $list = Invoke-UsbIp $Exe @('list', '-r', $UsbIpHost)
        if ($list.Code -ne 0) { $errors += "usbip list: $($list.Text)" }
        $busIds = @()
        foreach ($line in $list.Lines) {
            if ($line -match '^\s*([0-9]+-[0-9\.]+)\s*:') { $busIds += $Matches[1] }
        }

        foreach ($b in $busIds) {
            $res = Invoke-UsbIp $Exe @('attach', '-r', $UsbIpHost, '-b', $b)
            if ($res.Code -eq 0) { $attached++ } else { $errors += "attach ${b}: $($res.Text)" }
            Start-Sleep -Milliseconds 500
            if ($beat.Elapsed.TotalSeconds -ge 5) {
                try { Send-Heartbeat | Out-Null } catch {}
                $beat.Restart()
            }
        }
    } catch {
        $errors += $_.Exception.Message
    }

    $message = $null
    if ($errors.Count -gt 0) {
        $message = $errors -join '; '
        if ($message.Length -gt 500) { $message = $message.Substring(0, 500) }
    }
    $allFailed = bool
    return @{ attached = $attached; error = $message; allFailed = $allFailed }
}

function Sync-Ports([string]$Exe, $State) {
    $port = Invoke-UsbIp $Exe @('port')
    $errors = @()
    if ($State.resync_requested) {
        $bound = @($State.resync.bound)
        $number = $null
        $detached = $false
        foreach ($line in $port.Lines) {
            if ($line -match 'Port\s+(\d+):') { $number = $Matches[1] }
            elseif ($null -ne $number -and $line -match 'usbip://[^/]+/([0-9]+-[0-9\.]+)') {
                if ($bound -notcontains $Matches[1]) {
                    $res = Invoke-UsbIp $Exe @('detach', '-p', $number)
                    if ($res.Code -eq 0) { $detached = $true } else { $errors += "detach: $($res.Text)" }
                }
                $number = $null
            }
        }
        if ($detached) {
            Start-Sleep -Milliseconds 400
            $port = Invoke-UsbIp $Exe @('port')
        }
    }
    if ($port.Code -ne 0) { $errors += "usbip port: $($port.Text)" }
    $count = @($port.Lines | Where-Object { $_ -match 'Port\s+\d+:' }).Count
    if ($port.Code -ne 0) { $count = [int]$State.client.attached_count }

    if (-not $State.resync_requested -and ($port.Code -ne 0 -or $count -eq [int]$State.client.attached_count)) { return }

    $body = @{
        generation     = [int]$State.client.last_ack_generation
        attached_count = $count
        error          = $State.client.last_error
    }
    if ($errors.Count -gt 0) { $body.error = $errors -join '; ' }
    if ($State.resync_requested) { $body.resync_ack = [long]$State.resync.seq }
    Send-Ack $body
}

function Get-DiscoveredLabels([string]$Exe) {
    $imported = @{}
    foreach ($line in (Invoke-UsbIp $Exe @('port')).Lines) {
        if ($line -match '\(([0-9a-fA-F]{4}):([0-9a-fA-F]{4})\)') {
            $imported["$($Matches[1]):$($Matches[2])".ToLowerInvariant()] = $true
        }
    }

    $labels = @{}
    if ($imported.Count -eq 0) { return $labels }

    foreach ($dev in (Get-PnpDevice -PresentOnly -InstanceId 'USB\VID_*' -ErrorAction SilentlyContinue)) {
        if ($dev.InstanceId -notmatch '^USBVID_([0-9A-F]{4})&PID_([0-9A-F]{4})([^&]+)$') { continue }
        $vidPid = "$($Matches[1]):$($Matches[2])".ToLowerInvariant()
        $serial = $Matches[3]
        if (-not $imported.ContainsKey($vidPid)) { continue }

        $prop = Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_BusReportedDeviceDesc' -ErrorAction SilentlyContinue
        $label = "$($prop.Data)".Trim()
        if (-not $label) { $label = "$($dev.FriendlyName)".Trim() }
        if (-not $label) { continue }
        if ($label.Length -gt 120) { $label = $label.Substring(0, 120) }
        $labels["${vidPid}:$serial"] = $label
    }
    return $labels
}

function Get-LabelsHash($Labels) {
    $text = ($Labels.Keys | Sort-Object | ForEach-Object { "$($_.ToLowerInvariant())=$($Labels[$_])" }) -join "`n"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '')
    } finally {
        $sha.Dispose()
    }
}

function Send-LabelsIfChanged([string]$Exe, $Client) {
    if ($Client.last_error) { return }
    $labels = Get-DiscoveredLabels $Exe
    if ($labels.Count -eq 0) { return }

    $hash = Get-LabelsHash $labels
    $cached = $null
    if (Test-Path -LiteralPath $LabelsCache) {
        try { $cached = (Get-Content -LiteralPath $LabelsCache -Raw | ConvertFrom-Json).hash } catch {}
    }
    if ($hash -eq $cached) { return }

    Send-Ack @{
        generation        = [int]$Client.last_ack_generation
        attached_count    = [int]$Client.attached_count
        error             = $null
        discovered_labels = $labels
    }
    @{ hash = $hash; sent_at = (Get-Date).ToUniversalTime().ToString('o') } |
        ConvertTo-Json | Set-Content -LiteralPath $LabelsCache -Encoding ASCII
}

$pending = $null
$reportedMissingGen = 0
$failedGen = 0
$nextLabelScan = Get-Date
$updateCheckCounter = 0

while ($true) {
    try {
        $state = Send-Heartbeat

        $updateCheckCounter++
        if ($updateCheckCounter -ge $UpdateCheckInterval) {
            $updateCheckCounter = 0
            if (Test-ScriptUpdate) {
                return
            }
        }

        $remoteGen = [int]$state.generation
        $localGen = 0
        if (Test-Path $GenFile) { $localGen = [int]"$(Get-Content $GenFile -Raw)".Trim() }

        if ($remoteGen -ne $localGen -and $remoteGen -ne $failedGen -and (-not $pending -or $pending.body.generation -ne $remoteGen)) {
            $exe = Resolve-UsbIp
            if ($exe) {
                $result = Sync-Devices $exe
                $pending = @{
                    commit = -not $result.allFailed
                    failed = $result.allFailed
                    body   = @{ generation = $remoteGen; attached_count = $result.attached; error = $result.error }
                }
            } elseif ($reportedMissingGen -ne $remoteGen) {
                $checked = 'C:\Program Files\USBip\usbip.exe; C:\Program Files (x86)\USBip\usbip.exe; PATH'
                $pending = @{
                    commit = $false
                    body   = @{ generation = $remoteGen; attached_count = 0; error = "usbip.exe not found (checked: $checked)" }
                }
            }
        }

        if ($pending) {
            Send-Ack $pending.body
            if ($pending.commit) {
                Set-Content -Path $GenFile -Value $pending.body.generation -NoNewline
                $nextLabelScan = (Get-Date).AddSeconds(5)
            } elseif ($pending.failed) {
                $failedGen = $pending.body.generation
            } else {
                $reportedMissingGen = $pending.body.generation
            }
            $pending = $null
        } else {
            $exe = Resolve-UsbIp
            if ($exe) {
                Sync-Ports $exe $state
                if ((Get-Date) -ge $nextLabelScan) {
                    $nextLabelScan = (Get-Date).AddSeconds($LabelScanSeconds)
                    Send-LabelsIfChanged $exe $state.client
                }
            }
        }
    } catch {
        try { Set-Content -LiteralPath $LoopErrFile -Value "$(Get-Date -Format o) $($_.Exception.Message)" -Encoding UTF8 } catch {}
    }

    Start-Sleep -Seconds $PollSeconds
}

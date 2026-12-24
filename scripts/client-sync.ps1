param(
    [Parameter(Mandatory=$true)][string]$ServerUrl,
    [Parameter(Mandatory=$true)][string]$ClientToken,
    [string]$UsbIpHost = "",
    [int]$PollSeconds = 3
)

# Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.
$ErrorActionPreference = "Stop"

try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$OutputEncoding = [System.Text.Encoding]::UTF8

$DataDir     = "C:\ProgramData\usbip-agent"
$GenFile     = Join-Path $DataDir "last-gen.txt"
$LabelsCache = Join-Path $DataDir "labels-cache.json"
$LoopErrFile = Join-Path $DataDir "last-error.txt"
$LabelScanSeconds = 60
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

if (-not $UsbIpHost) {
    $UsbIpHost = ([System.Uri]$ServerUrl).Host
}

$headers = @{ "X-Client-Token" = $ClientToken }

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
    # Local override: with "Stop", PS 5.1 turns any native stderr line into an exception.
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
            # The panel treats 15 s of silence as offline; a long sync must keep beating.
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
    $allFailed = [bool]($busIds.Count -gt 0 -and $attached -eq 0 -and $message)
    return @{ attached = $attached; error = $message; allFailed = $allFailed }
}

# Detaches only on an explicit resync, and only ports whose busid Proxmox no longer binds.
# Do not use "usbip list -r" here: usbipd omits devices that are currently attached.
# Never attaches and never touches last-gen.txt.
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
    # A failed POST needs no retry state: the next tick sees the same request again.
    Send-Ack $body
}

# Returns @{ "vid:pid:serial" = "USB product name" } for devices imported via usbip only.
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
        # A serial containing '&' is generated by Windows, not reported by the device.
        if ($dev.InstanceId -notmatch '^USB\\VID_([0-9A-F]{4})&PID_([0-9A-F]{4})\\([^&\\]+)$') { continue }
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

# client-ack overwrites all client fields, so echo the server's current values back.
function Send-LabelsIfChanged([string]$Exe, $Client) {
    # client-ack always overwrites last_error: defer labels so a live error is not wiped.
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

$pending = $null          # ack not yet accepted by the panel
$reportedMissingGen = 0   # generation already reported as "usbip.exe not found"
$failedGen = 0            # every attach failed; do not repeat until a new generation or restart
$nextLabelScan = Get-Date

while ($true) {
    try {
        $state = Send-Heartbeat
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
                # Not committed: the sync runs as soon as usbip.exe appears.
                $checked = 'C:\Program Files\USBip\usbip.exe; C:\Program Files (x86)\USBip\usbip.exe; PATH'
                $pending = @{
                    commit = $false
                    body   = @{ generation = $remoteGen; attached_count = 0; error = "usbip.exe not found (checked: $checked)" }
                }
            }
        }

        if ($pending) {
            # A failed POST is retried alone, without detaching and attaching again.
            Send-Ack $pending.body
            if ($pending.commit) {
                Set-Content -Path $GenFile -Value $pending.body.generation -NoNewline
                # Give Windows time to enumerate the attached devices.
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
        # Keep looping; record why, because an unreachable panel cannot show it.
        try { Set-Content -LiteralPath $LoopErrFile -Value "$(Get-Date -Format o) $($_.Exception.Message)" -Encoding UTF8 } catch {}
    }

    Start-Sleep -Seconds $PollSeconds
}
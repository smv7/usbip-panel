$ErrorActionPreference = "Stop"
$ServerUrl   = "__SERVER_URL__"
$ClientToken = "__CLIENT_TOKEN__"
$UsbIpHost   = "__USBIP_HOST__"
$InstallDir  = "C:\ProgramData\usbip-agent"
$ScriptPath  = Join-Path $InstallDir "client-sync.ps1"

$pwshPath = Get-Command pwsh.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source
if (-not $pwshPath) {
    Write-Host "PowerShell 7+ is required but not found." -ForegroundColor Red
    Write-Host "Install with: winget install Microsoft.PowerShell" -ForegroundColor Yellow
    exit 1
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
Invoke-RestMethod -Uri "$ServerUrl/api.php?action=download&file=client-sync.ps1" -OutFile $ScriptPath

$taskName = "UsbipAgent"
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue

$arg = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptPath`" -ServerUrl `"$ServerUrl`" -ClientToken `"$ClientToken`" -UsbIpHost `"$UsbIpHost`""
$action = New-ScheduledTaskAction -Execute "pwsh.exe" -Argument $arg
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings | Out-Null
Start-ScheduledTask -TaskName $taskName

Write-Host "UsbipAgent installed and started successfully." -ForegroundColor Green

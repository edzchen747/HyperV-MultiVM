# Registers MultiVMSetup bootstrap.ps1 as an elevated At-LogOn Scheduled Task
# and saves host.json so bootstrap.ps1 knows where the host VMChannel SMB share lives.
param(
    [string]$HostName = '',
    [string]$ChannelShareName = 'VMChannel'
)

$ErrorActionPreference = 'Stop'

# Try to auto-detect HostName from existing guest-config.json, host.json, or UNC path
if ([string]::IsNullOrWhiteSpace($HostName)) {
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'VMIdentity.ps1')) {
        . (Join-Path $PSScriptRoot 'VMIdentity.ps1')
        $existingCfg = Get-GuestConfig -SearchDir $PSScriptRoot
        if (-not [string]::IsNullOrWhiteSpace($existingCfg.HostName)) {
            $HostName = $existingCfg.HostName
        }
        if (-not [string]::IsNullOrWhiteSpace($existingCfg.ChannelShareName)) {
            $ChannelShareName = $existingCfg.ChannelShareName
        }
    }
}
if ([string]::IsNullOrWhiteSpace($HostName) -and $PSScriptRoot -match '^\\\\([^\\]+)\\([^\\]+)') {
    $HostName = $Matches[1]
    $ChannelShareName = $Matches[2]
}
if ([string]::IsNullOrWhiteSpace($HostName)) {
    $HostName = Read-Host 'Enter your Hyper-V host computer name (e.g. MY-DESKTOP)'
}
if ([string]::IsNullOrWhiteSpace($HostName)) {
    throw 'HostName is required so the VM can reach the host VMChannel SMB share.'
}

$hostJsonPath = Join-Path $PSScriptRoot 'host.json'
@{
    HostName         = $HostName.Trim()
    ChannelShareName = $ChannelShareName.Trim()
} | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $hostJsonPath -Encoding UTF8

$bootstrapPath = Join-Path $PSScriptRoot 'bootstrap.ps1'
Register-ScheduledTask -TaskName "MultiVM Bootstrap" -Action (New-ScheduledTaskAction -Execute "mshta.exe" -Argument ('vbscript:Execute("CreateObject(""Wscript.Shell"").Run ""powershell -NoLogo -ExecutionPolicy Bypass -Command """"& ''' + $bootstrapPath + '''"""""", 0 : window.close")')) -Trigger (New-ScheduledTaskTrigger -AtLogOn) -RunLevel Highest -Force | Out-Null

Write-Host "[OK] Saved host config to '$hostJsonPath' (\\$HostName\$ChannelShareName)" -ForegroundColor Green
Write-Host "[OK] Registered Scheduled Task 'MultiVM Bootstrap' -> $bootstrapPath" -ForegroundColor Green

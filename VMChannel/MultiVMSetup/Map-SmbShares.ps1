# Maps configured host SMB shares from guest-config.json (plus VMChannel).
$ErrorActionPreference = "Continue"

. (Join-Path $PSScriptRoot "VMIdentity.ps1")
$cfg = Get-GuestConfig -SearchDir $PSScriptRoot

if ([string]::IsNullOrWhiteSpace($cfg.HostName)) {
    Write-Warning "HostName is not set in guest-config.json or host.json. Cannot map SMB shares."
    exit 1
}

$hostName    = $cfg.HostName
$channelName = if ([string]::IsNullOrWhiteSpace($cfg.ChannelShareName)) { 'VMChannel' } else { $cfg.ChannelShareName }

foreach ($m in @($cfg.MappedShares)) {
    if (-not $m.Drive -or -not $m.Share) { continue }
    $drive = ([string]$m.Drive).TrimEnd(':') + ':'
    $unc   = "\\$hostName\$($m.Share)"
    net use $drive "$unc" /persistent:yes | Out-Null
}

net use "\\$hostName\$channelName" /persistent:yes | Out-Null

# Shared VM identity & guest configuration helpers (dot-sourced by bootstrap.ps1, init.ps1, Map-SmbShares.ps1).
# A VM's identity is always <BaseName>-<LastMACSection>, even before the rename
# takes effect (e.g. a fresh clone still named <BaseName>-99).

function Get-GuestConfig {
    param(
        [string]$SearchDir = $PSScriptRoot
    )

    $cfg = [ordered]@{
        HostName              = ''
        BaseName              = 'WinVM'
        OriginGuestName       = 'WinVM-99'
        ChannelShareName      = 'VMChannel'
        MappedShares          = @()
        EnableParsecAutoLogin = $true
        EnableSteamSync       = $true
        SteamSourceDir        = 'Z:\Steam'
        ConfigSource          = $null
    }

    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($SearchDir)) {
        $candidates.Add((Join-Path $SearchDir 'guest-config.json'))
        $candidates.Add((Join-Path $SearchDir 'host.json'))
        $parentDir = Split-Path -Parent $SearchDir
        if ($parentDir) {
            $candidates.Add((Join-Path $parentDir 'guest-config.json'))
        }
    }
    $docsRoot = [Environment]::GetFolderPath('MyDocuments')
    if (-not [string]::IsNullOrWhiteSpace($docsRoot)) {
        $candidates.Add((Join-Path $docsRoot 'MultiVMSetup\guest-config.json'))
        $candidates.Add((Join-Path $docsRoot 'MultiVMSetup\host.json'))
    }

    foreach ($path in $candidates) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try {
            $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if (-not $raw) { continue }
            $props = $raw.PSObject.Properties.Name
            if (($props -contains 'HostName') -and -not [string]::IsNullOrWhiteSpace([string]$raw.HostName) -and [string]::IsNullOrWhiteSpace($cfg.HostName)) {
                $cfg.HostName = [string]$raw.HostName
            }
            if (($props -contains 'BaseName') -and -not [string]::IsNullOrWhiteSpace([string]$raw.BaseName)) {
                $cfg.BaseName = [string]$raw.BaseName
            }
            if (($props -contains 'OriginGuestName') -and -not [string]::IsNullOrWhiteSpace([string]$raw.OriginGuestName)) {
                $cfg.OriginGuestName = [string]$raw.OriginGuestName
            }
            if (($props -contains 'ChannelShareName') -and -not [string]::IsNullOrWhiteSpace([string]$raw.ChannelShareName)) {
                $cfg.ChannelShareName = [string]$raw.ChannelShareName
            }
            if (($props -contains 'MappedShares') -and $null -ne $raw.MappedShares) {
                $cfg.MappedShares = @($raw.MappedShares)
            }
            if (($props -contains 'EnableParsecAutoLogin') -and $null -ne $raw.EnableParsecAutoLogin) {
                $cfg.EnableParsecAutoLogin = [bool]$raw.EnableParsecAutoLogin
            }
            if (($props -contains 'EnableSteamSync') -and $null -ne $raw.EnableSteamSync) {
                $cfg.EnableSteamSync = [bool]$raw.EnableSteamSync
            }
            if (($props -contains 'SteamSourceDir') -and -not [string]::IsNullOrWhiteSpace([string]$raw.SteamSourceDir)) {
                $cfg.SteamSourceDir = [string]$raw.SteamSourceDir
            }
            if (-not $cfg.ConfigSource) { $cfg.ConfigSource = $path }
            # Stop once we loaded a full guest-config.json (if we only loaded host.json, keep looking for guest-config.json)
            if ((Split-Path -Leaf $path) -ieq 'guest-config.json' -and -not [string]::IsNullOrWhiteSpace($cfg.HostName)) {
                break
            }
        } catch {}
    }

    # If OriginGuestName was not explicitly set in file, derive from BaseName
    if ([string]::IsNullOrWhiteSpace($cfg.OriginGuestName)) {
        $cfg.OriginGuestName = "$($cfg.BaseName)-99"
    }

    return [pscustomobject]$cfg
}

function Get-PrimaryMacAddress {
    # 1. Prefer active physical (non-virtual) network adapters
    try {
        $adapter = Get-NetAdapter -ErrorAction Stop |
            Where-Object { $_.Status -eq 'Up' -and $_.MacAddress -and (-not $_.Virtual) } |
            Select-Object -First 1
        if ($adapter) {
            return $adapter.MacAddress.Replace(":", "-")
        }
        # Fallback to any Up adapter with a valid 6-octet MAC (common inside VMs where NICs may report Virtual=$true)
        $anyUp = Get-NetAdapter -ErrorAction Stop |
            Where-Object { $_.Status -eq 'Up' -and $_.MacAddress -match '^([0-9A-Fa-f]{2}[-:]){5}[0-9A-Fa-f]{2}$' -and $_.MacAddress -notmatch '^(00[-:]){5}00$' } |
            Select-Object -First 1
        if ($anyUp) {
            return $anyUp.MacAddress.Replace(":", "-")
        }
    } catch {}

    # 2. Fallback to WMI/CIM IP-enabled adapters
    try {
        $nic = Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter "IPEnabled=True" -ErrorAction Stop |
            Where-Object { $_.MACAddress -match '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$' } |
            Select-Object -First 1
        if ($nic) {
            return $nic.MACAddress.Replace(":", "-")
        }
    } catch {}

    # 3. Last resort: ipconfig /all (strictly 6-octet MAC, excluding all-zero/tunnel adapters)
    $ipMatches = ipconfig /all | Select-String "Physical Address"
    foreach ($line in $ipMatches) {
        $parts = $line.ToString().Split(":")
        if ($parts.Count -ge 2) {
            $mac = $parts[1].Trim()
            if ($mac -match '^([0-9A-Fa-f]{2}-){5}[0-9A-Fa-f]{2}$' -and $mac -notmatch '^(00-){5}00$') {
                return $mac
            }
        }
    }

    return $null
}

function Get-VMTargetName {
    param(
        [string]$BaseName = ''
    )
    if ([string]::IsNullOrWhiteSpace($BaseName)) {
        $cfg = Get-GuestConfig -SearchDir $PSScriptRoot
        $BaseName = $cfg.BaseName
    }
    $mac = Get-PrimaryMacAddress
    if ($mac) {
        return "${BaseName}-" + ($mac.Split('-'))[-1].ToUpperInvariant()
    }
    return $env:COMPUTERNAME
}

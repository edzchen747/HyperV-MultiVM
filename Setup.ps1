#Requires -Version 5.1
<#
.SYNOPSIS
    Interactive first-time setup wizard for HyperV-MultiVM.
.DESCRIPTION
    Checks prerequisites (PowerShell 7+, Hyper-V), detects host hardware to recommend
    sensible VM resource limits, writes local config.json and VMChannel/guest-config.json,
    optionally helps source a Windows 11 ISO or create the Origin VM, configures host SMB
    shares via Setup-SmbShares.ps1, and optionally creates an elevated Start Menu shortcut.
.EXAMPLE
    .\Setup.ps1
.EXAMPLE
    .\Setup.ps1 -VerifyOnly
.EXAMPLE
    .\Setup.ps1 -NonInteractive
#>
[CmdletBinding()]
param(
    [switch]$VerifyOnly,
    [switch]$NonInteractive,
    [switch]$NoElevate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$WorkspaceRoot = $PSScriptRoot
$ConfigPath    = Join-Path $WorkspaceRoot 'config.json'
$ExamplePath   = Join-Path $WorkspaceRoot 'config.example.json'
$SmbScript     = Join-Path $WorkspaceRoot 'Setup-SmbShares.ps1'

function Write-Section {
    param([string]$Title)
    Write-Host "`n=== $Title ===" -ForegroundColor Cyan
}

function Write-Ok   { param([string]$Msg) Write-Host "  [OK]   $Msg" -ForegroundColor Green }
function Write-Warn { param([string]$Msg) Write-Host "  [WARN] $Msg" -ForegroundColor Yellow }
function Write-Info { param([string]$Msg) Write-Host "  [INFO] $Msg" -ForegroundColor Gray }

function Read-Default {
    param(
        [string]$Prompt,
        [string]$Default
    )
    if ($NonInteractive) { return $Default }
    $inputVal = Read-Host "$Prompt [$Default]"
    if ([string]::IsNullOrWhiteSpace($inputVal)) { return $Default }
    return $inputVal.Trim()
}

function Read-IntDefault {
    param(
        [string]$Prompt,
        [int]$Default,
        [int]$Min = 0,
        [int]$Max = [int]::MaxValue
    )
    if ($NonInteractive) { return $Default }
    while ($true) {
        $raw = Read-Host "$Prompt [$Default]"
        if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
        $parsed = 0
        if ([int]::TryParse($raw.Trim(), [ref]$parsed) -and $parsed -ge $Min -and $parsed -le $Max) {
            return $parsed
        }
        Write-Warn "Please enter a whole number between $Min and $Max."
    }
}

function Read-YesNo {
    param(
        [string]$Prompt,
        [bool]$Default = $true
    )
    if ($NonInteractive) { return $Default }
    $hint = if ($Default) { 'Y/n' } else { 'y/N' }
    $raw = Read-Host "$Prompt [$hint]"
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    return ($raw.Trim() -match '^(y|yes)$')
}

function Resolve-PathRelative {
    param([string]$PathValue, [string]$BaseDir)
    if ([System.IO.Path]::IsPathRooted($PathValue)) { return $PathValue }
    return (Join-Path $BaseDir $PathValue)
}

function Get-RecommendedVmLimits {
    param(
        [double]$TotalRamGB,
        [int]$LogicalCpus,
        [int]$TargetConcurrentVms
    )
    if ($TargetConcurrentVms -lt 1) { $TargetConcurrentVms = 1 }

    # Reserve ~2 threads for host OS + Parsec/networking overhead
    $usableCpus = [math]::Max(2, $LogicalCpus - 2)
    $cpuCount   = [int][math]::Floor($usableCpus / $TargetConcurrentVms)
    $cpuCount   = [math]::Max(2, [math]::Min(8, $cpuCount))

    # Reserve ~15% host CPU headroom; cap each VM so no single guest starves others
    $cpuMax     = [int][math]::Floor(85 / $TargetConcurrentVms)
    $cpuMax     = [math]::Max(15, [math]::Min(100, $cpuMax))
    # Round to nearest 5%
    $cpuMax     = [int]([math]::Round($cpuMax / 5.0) * 5)

    # Guarantee a fair floor without over-committing >50% total host CPU
    $cpuReserve = [int][math]::Floor(40 / $TargetConcurrentVms)
    $cpuReserve = [math]::Max(5, [math]::Min($cpuMax, $cpuReserve))
    $cpuReserve = [int]([math]::Round($cpuReserve / 5.0) * 5)

    # Reserve ~8 GB for host Windows + GPU driver overhead, align startup RAM to 512 MB
    $usableRamGB = [math]::Max(4.0, $TotalRamGB - 8.0)
    $perVmMB     = [int]([math]::Floor(($usableRamGB * 1024.0 / $TargetConcurrentVms) / 512.0) * 512)
    $memMB       = [math]::Max(2048, [math]::Min(16384, $perVmMB))

    return [pscustomobject]@{
        CpuCount   = $cpuCount
        CpuMax     = $cpuMax
        CpuReserve = $cpuReserve
        MemoryMB   = $memMB
    }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

Write-Host @"
============================================================
  HyperV-MultiVM — Setup Wizard
============================================================
"@ -ForegroundColor Magenta

# 1. Prerequisites check
Write-Section '1. Prerequisites & Hardware Detection'

$pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
if ($pwshCmd) {
    $pwshVer = & $pwshCmd.Source -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>$null
    Write-Ok "PowerShell 7 detected: $pwshVer ($($pwshCmd.Source))"
} else {
    Write-Warn 'PowerShell 7 (pwsh) not found. VM-Manager.ps1 requires PowerShell 7+.'
    Write-Info 'Install via: winget install --id Microsoft.PowerShell --source winget'
}

$hvMod = Get-Module -ListAvailable -Name Hyper-V -ErrorAction SilentlyContinue
if ($hvMod) {
    Write-Ok 'Hyper-V PowerShell module is installed.'
} else {
    Write-Warn 'Hyper-V PowerShell module not detected. Enable Hyper-V via Windows Features (Pro/Enterprise/Education).'
    Write-Info 'Enable via (Admin): Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All'
}

$totalRamGB  = 16.0
$logicalCpus = [Environment]::ProcessorCount
$gpuName     = 'Unknown'
try {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    $totalRamGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    $gpus = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
    if ($gpus.Count -gt 0) { $gpuName = $gpus -join ', ' }
} catch {}

Write-Ok "Host: $env:COMPUTERNAME | RAM: ${totalRamGB} GB | Logical CPUs: $logicalCpus | GPU: $gpuName"
if ($isAdmin) {
    Write-Ok 'Running with Administrator privileges.'
} else {
    Write-Warn 'Running without Administrator privileges (SMB share / Start Menu / Origin VM creation will prompt for elevation or skip).'
}

if ($VerifyOnly) {
    Write-Section 'Verification Mode'
    if (Test-Path -LiteralPath $ConfigPath) {
        Write-Ok "Found local config: $ConfigPath"
    } else {
        Write-Warn "No local config.json found yet (run .\Setup.ps1 to create one)."
    }
    if (Test-Path -LiteralPath $SmbScript) {
        & $SmbScript -VerifyOnly
    }
    exit 0
}

# 2. Load existing config.json or config.example.json as defaults
$seed = $null
if (Test-Path -LiteralPath $ConfigPath) {
    try {
        $seed = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        Write-Info "Loaded existing values from config.json as defaults."
    } catch {}
}
if (-not $seed -and (Test-Path -LiteralPath $ExamplePath)) {
    try {
        $seed = Get-Content -LiteralPath $ExamplePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    } catch {}
}

$seedVal = {
    param([string]$Name, $Fallback)
    if ($seed -and ($seed.PSObject.Properties.Name -contains $Name) -and $null -ne $seed.$Name) {
        if (-not ($seed.$Name -is [string] -and [string]::IsNullOrWhiteSpace($seed.$Name))) {
            return $seed.$Name
        }
    }
    return $Fallback
}

# 3. Core naming & paths
Write-Section '2. VM Naming, Paths & Network'
$baseName     = Read-Default -Prompt 'VM Base Name (VMs will be named <BaseName>-1, <BaseName>-2, ...)' -Default ([string](& $seedVal 'BaseName' 'WinVM'))
$vhdxDir      = Read-Default -Prompt 'VHDX storage folder (relative to repo or full path)'               -Default ([string](& $seedVal 'VhdxDir' 'VMs'))
$channelName  = Read-Default -Prompt 'Host-Guest SMB channel share name'                                -Default ([string](& $seedVal 'ChannelShareName' 'VMChannel'))
$macPrefix    = Read-Default -Prompt 'Static MAC 4-octet prefix (IEEE locally administered)'            -Default ([string](& $seedVal 'MacPrefix' '02-15-5D-00'))

$defaultSwitch = [string](& $seedVal 'DefaultSwitch' 'Default Switch')
if ($isAdmin -and $hvMod) {
    try {
        $switches = @(Get-VMSwitch -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        if ($switches.Count -gt 0) {
            Write-Info "Detected Hyper-V switches: $($switches -join ', ')"
            if ($switches -notcontains $defaultSwitch) { $defaultSwitch = $switches[0] }
        }
    } catch {}
}
$defaultSwitch = Read-Default -Prompt 'Default Hyper-V Virtual Switch' -Default $defaultSwitch

# 4. Hardware-aware VM resource limits
Write-Section '3. Default VM Resource Limits (Auto-Calculated for Your Host)'
Write-Info "Your host has ${totalRamGB} GB RAM and $logicalCpus logical CPUs."
Write-Info "We reserve ~8 GB RAM and ~2 CPU threads for Windows host + streaming overhead."

$targetVms = Read-IntDefault -Prompt 'How many VMs do you plan to run concurrently?' -Default 2 -Min 1 -Max 16
$rec = Get-RecommendedVmLimits -TotalRamGB $totalRamGB -LogicalCpus $logicalCpus -TargetConcurrentVms $targetVms

Write-Info "Recommended per-VM limits for $targetVms concurrent VM(s):"
Write-Info "  vCPUs: $($rec.CpuCount) | CPU Max: $($rec.CpuMax)% | CPU Reserve: $($rec.CpuReserve)% | Startup RAM: $($rec.MemoryMB) MB"

$defCpuCount = Read-IntDefault -Prompt 'Default vCPU Count per VM'      -Default $rec.CpuCount   -Min 1   -Max $logicalCpus
$defCpuMax   = Read-IntDefault -Prompt 'Default CPU Max Limit (%)'      -Default $rec.CpuMax     -Min 5   -Max 100
$defCpuRes   = Read-IntDefault -Prompt 'Default CPU Reserve (%)'        -Default $rec.CpuReserve -Min 0   -Max $defCpuMax
$defMemMB    = Read-IntDefault -Prompt 'Default Startup RAM (MB)'       -Default $rec.MemoryMB   -Min 512 -Max 65536
$defResX     = Read-IntDefault -Prompt 'Default Display Width (px)'     -Default ([int](& $seedVal 'DefaultResolutionX' 1920)) -Min 800 -Max 7680
$defResY     = Read-IntDefault -Prompt 'Default Display Height (px)'    -Default ([int](& $seedVal 'DefaultResolutionY' 1080)) -Min 600 -Max 4320

# 5. Guest automation & optional shared Steam/Apps folder
Write-Section '4. Guest Automation & Optional Shared Folders'
$enableParsec = Read-YesNo -Prompt 'Enable automated Parsec sign-in on cloned VMs?' -Default $true
$enableSteam  = Read-YesNo -Prompt 'Enable host Steam client/library symlink sync on VMs?' -Default $true

$additionalShares = New-Object System.Collections.Generic.List[object]
$mappedShares     = New-Object System.Collections.Generic.List[object]
$steamSourceDir   = 'Z:\Steam'

# Preserve any existing AdditionalShares from config.json when re-running
if ($seed -and ($seed.PSObject.Properties.Name -contains 'AdditionalShares') -and $null -ne $seed.AdditionalShares) {
    foreach ($sh in @($seed.AdditionalShares)) {
        $additionalShares.Add($sh)
        if ($sh.PSObject.Properties.Name -contains 'DriveLetter' -and -not [string]::IsNullOrWhiteSpace([string]$sh.DriveLetter)) {
            $mappedShares.Add([ordered]@{ Drive = [string]$sh.DriveLetter; Share = [string]$sh.Name })
        }
    }
} elseif ($enableSteam -and -not $NonInteractive) {
    if (Read-YesNo -Prompt 'Do you want to configure a read-only host folder share for Steam / shared apps (mapped to Z: inside VMs only — not on host)?' -Default $false) {
        $steamHostPath = Read-Default -Prompt 'Host folder containing your Steam directory (e.g. C:\SharedApps or D:\Games)' -Default 'C:\SharedApps'
        $shareName     = Read-Default -Prompt 'SMB Share name for that folder' -Default 'SharedApps'
        $additionalShares.Add([ordered]@{
            Name        = $shareName
            Path        = $steamHostPath
            Access      = 'ReadOnly'
            DriveLetter = 'Z:'
            Description = 'Shared host apps & Steam library'
        })
        $mappedShares.Add([ordered]@{ Drive = 'Z:'; Share = $shareName })
        $steamSourceDir = Read-Default -Prompt 'Steam folder path as seen from inside the VM' -Default 'Z:\Steam'
    }
}

# 6. Write config.json & VMChannel/guest-config.json
Write-Section '5. Writing Configuration Files'
$originVhdxName   = "${baseName}Origin.vhdx"
$templateVhdxName = "${baseName}Template.vhdx"
$disksDirName     = "${baseName}Disks"
$originGuestName  = "${baseName}-99"

$resolvedVhdxDir   = Resolve-PathRelative -PathValue $vhdxDir -BaseDir $WorkspaceRoot
$resolvedOrigin    = Join-Path $resolvedVhdxDir $originVhdxName
$resolvedDisksDir  = Join-Path $resolvedVhdxDir $disksDirName
$resolvedChanDir   = Join-Path $WorkspaceRoot 'VMChannel'

foreach ($d in @($resolvedVhdxDir, $resolvedDisksDir, $resolvedChanDir, (Join-Path $resolvedChanDir 'logs'))) {
    if (-not (Test-Path -LiteralPath $d)) {
        New-Item -Path $d -ItemType Directory -Force | Out-Null
    }
}

$hostConfig = [ordered]@{
    BaseName           = $baseName
    VhdxDir            = $vhdxDir
    OriginVhdxName     = $originVhdxName
    TemplateVhdxName   = $templateVhdxName
    DisksDirName       = $disksDirName
    ChannelDir         = 'VMChannel'
    ChannelShareName   = $channelName
    AdditionalShares   = @($additionalShares)
    DefaultSwitch      = $defaultSwitch
    DefaultCpuCount    = $defCpuCount
    DefaultCpuMax      = $defCpuMax
    DefaultCpuReserve  = $defCpuRes
    DefaultMemoryMB    = $defMemMB
    DefaultResolutionX = $defResX
    DefaultResolutionY = $defResY
    MacPrefix          = $macPrefix
    LowMmioBytes       = [int64]1GB
    HighMmioBytes      = [int64]32GB
    Guest              = [ordered]@{
        HostName              = $env:COMPUTERNAME
        OriginGuestName       = $originGuestName
        EnableParsecAutoLogin = $enableParsec
        EnableSteamSync       = $enableSteam
        SteamSourceDir        = $steamSourceDir
    }
}

$hostConfig | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
Write-Ok "Wrote $ConfigPath"

$guestConfig = [ordered]@{
    HostName              = $env:COMPUTERNAME
    BaseName              = $baseName
    OriginGuestName       = $originGuestName
    ChannelShareName      = $channelName
    MappedShares          = @($mappedShares)
    EnableParsecAutoLogin = $enableParsec
    EnableSteamSync       = $enableSteam
    SteamSourceDir        = $steamSourceDir
}

$guestCfgPaths = @(
    (Join-Path $resolvedChanDir 'guest-config.json'),
    (Join-Path $resolvedChanDir 'MultiVMSetup\guest-config.json')
)
foreach ($gcp in $guestCfgPaths) {
    $parent = Split-Path -Parent $gcp
    if (Test-Path -LiteralPath $parent) {
        $guestConfig | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $gcp -Encoding UTF8
        Write-Ok "Wrote $gcp"
    }
}

# Create VMChannel/.env from template if missing (never overwrite existing credentials)
$envPath     = Join-Path $resolvedChanDir '.env'
$envExPath   = Join-Path $resolvedChanDir '.env.example'
if ($enableParsec -and -not (Test-Path -LiteralPath $envPath) -and (Test-Path -LiteralPath $envExPath)) {
    Copy-Item -LiteralPath $envExPath -Destination $envPath -Force
    Write-Ok "Created $envPath from template — edit this file with your Parsec credentials."
} elseif (Test-Path -LiteralPath $envPath) {
    Write-Ok "Existing $envPath preserved."
}

# 7. Windows ISO / Origin Base Image helper
Write-Section '6. Base Windows Image (Origin VHDX)'
if (Test-Path -LiteralPath $resolvedOrigin) {
    Write-Ok "Origin VHDX already exists: $resolvedOrigin"
} elseif (-not $NonInteractive) {
    Write-Info "Cloned VMs are provisioned from a master disk at: $resolvedOrigin"
    Write-Host "  1) Use my own local Windows .iso (optionally create ${baseName}Origin VM now)"
    Write-Host "  2) Copy an existing pre-built Windows .vhdx into $originVhdxName"
    Write-Host "  3) Open official Microsoft Windows 11 ISO download page in browser"
    Write-Host "  4) Open UUP dump (latest updated Windows builds) in browser"
    Write-Host "  5) Skip for now (set up later)"
    $isoChoice = Read-Default -Prompt 'Choose an option (1-5)' -Default '5'

    switch ($isoChoice) {
        '1' {
            $isoPath = (Read-Host 'Enter full path to your Windows .iso file').Trim().Trim('"')
            if ($isoPath -and (Test-Path -LiteralPath $isoPath)) {
                Write-Ok "Found ISO: $isoPath"
                if ($isAdmin -and $hvMod -and (Read-YesNo -Prompt "Create Generation 2 Hyper-V VM '${baseName}Origin' attached to this ISO now?" -Default $true)) {
                    $diskGB = Read-IntDefault -Prompt 'Origin VHDX max size (GB)' -Default 80 -Min 30 -Max 1000
                    $origVmName = "${baseName}Origin"
                    if (-not (Get-VM -Name $origVmName -ErrorAction SilentlyContinue)) {
                        New-VHD -Path $resolvedOrigin -SizeBytes ($diskGB * 1GB) -Dynamic | Out-Null
                        New-VM -Name $origVmName -Generation 2 -MemoryStartupBytes ([int64]$defMemMB * 1MB) -VHDPath $resolvedOrigin -SwitchName $defaultSwitch | Out-Null
                        Set-VMProcessor -VMName $origVmName -Count $defCpuCount
                        Set-VMFirmware -VMName $origVmName -EnableSecureBoot On
                        Add-VMDvdDrive -VMName $origVmName -Path $isoPath | Out-Null
                        $dvd = Get-VMDvdDrive -VMName $origVmName
                        Set-VMFirmware -VMName $origVmName -FirstBootDevice $dvd
                        Write-Ok "Created Origin VM '$origVmName' with $diskGB GB VHDX and ISO attached! Start it in Hyper-V Manager to install Windows."
                    } else {
                        Write-Warn "VM '$origVmName' already exists in Hyper-V."
                    }
                } else {
                    Write-Info "Create a Gen 2 VM in Hyper-V Manager using VHDX path '$resolvedOrigin' and attach '$isoPath'."
                }
            } else {
                Write-Warn "ISO file not found at '$isoPath'. Skipping Origin VM creation."
            }
        }
        '2' {
            $srcVhdx = (Read-Host 'Enter full path to your existing Windows .vhdx file').Trim().Trim('"')
            if ($srcVhdx -and (Test-Path -LiteralPath $srcVhdx)) {
                Write-Info "Copying '$srcVhdx' -> '$resolvedOrigin' (this may take a moment)..."
                Copy-Item -LiteralPath $srcVhdx -Destination $resolvedOrigin -Force
                Write-Ok "Copied Origin VHDX to $resolvedOrigin"
            } else {
                Write-Warn "VHDX file not found at '$srcVhdx'."
            }
        }
        '3' {
            Start-Process 'https://www.microsoft.com/software-download/windows11'
            Write-Info 'Opened Microsoft Windows 11 download page. Re-run .\Setup.ps1 once downloaded if you want help creating the Origin VM.'
        }
        '4' {
            Start-Process 'https://uupdump.net/'
            Write-Info 'Opened UUP dump. Re-run .\Setup.ps1 once your ISO is built if you want help creating the Origin VM.'
        }
        default {
            Write-Info "Skipped. Place your base Windows image at '$resolvedOrigin' when ready."
        }
    }
}

# 8. Configure SMB shares
Write-Section '7. Host SMB Share Setup'
if (Test-Path -LiteralPath $SmbScript) {
    if ($isAdmin) {
        & $SmbScript -NoElevate
    } elseif (-not $NonInteractive -and -not $NoElevate) {
        if (Read-YesNo -Prompt 'Launch elevated Setup-SmbShares.ps1 to create/update host SMB shares now?' -Default $true) {
            & $SmbScript
        } else {
            Write-Info 'Skipped SMB share setup. Run .\Setup-SmbShares.ps1 as Administrator later.'
        }
    } else {
        Write-Warn 'Skipping SMB share creation (requires Administrator). Run .\Setup-SmbShares.ps1 as Administrator.'
    }
}

# 9. Optional Start Menu shortcut
Write-Section '8. Start Menu Shortcut'
if (-not $NonInteractive -and $pwshCmd) {
    if (Read-YesNo -Prompt 'Create an elevated Start Menu shortcut for HyperV-MultiVM?' -Default $true) {
        try {
            $shortcutDir = if ($isAdmin) {
                'C:\ProgramData\Microsoft\Windows\Start Menu\Programs'
            } else {
                Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
            }
            $lnkPath = Join-Path $shortcutDir 'HyperV-MultiVM.lnk'
            $wsh = New-Object -ComObject WScript.Shell
            $sc  = $wsh.CreateShortcut($lnkPath)
            $sc.TargetPath       = $pwshCmd.Source
            $sc.Arguments        = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $WorkspaceRoot 'VM-Manager.ps1')`""
            $sc.WorkingDirectory = $WorkspaceRoot
            $sc.Description      = 'HyperV-MultiVM Interactive TUI'
            $sc.Save()

            # Set RunAs flag (byte 0x15 bit 0x20) in .lnk header
            $bytes = [System.IO.File]::ReadAllBytes($lnkPath)
            $bytes[0x15] = $bytes[0x15] -bor 0x20
            [System.IO.File]::WriteAllBytes($lnkPath, $bytes)
            Write-Ok "Created elevated Start Menu shortcut: $lnkPath"
        } catch {
            Write-Warn "Could not create Start Menu shortcut: $($_.Exception.Message)"
        }
    }
}

Write-Section 'Setup Complete!'
Write-Host @"
Next steps:
  1. If using Parsec auto-login, edit:
       $envPath
  2. Prepare your base Windows Origin VM ($resolvedOrigin):
       - Install Windows inside the Origin VM
       - Run this ONE command inside the Origin VM (auto-installs Parsec/AHK, registers boot task, renames to $originGuestName, and shuts down):
           powershell -ExecutionPolicy Bypass -File "\\$env:COMPUTERNAME\$channelName\MultiVMSetup\Setup-OriginVM.ps1"
  3. Launch the TUI on your host:
       .\Launch-VM-Manager.cmd   (or pwsh -File .\VM-Manager.ps1)
"@ -ForegroundColor White

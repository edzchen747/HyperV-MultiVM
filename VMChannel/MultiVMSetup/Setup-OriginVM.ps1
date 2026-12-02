#Requires -Version 5.1
<#
.SYNOPSIS
    One-command automated setup script to run inside your base (Origin) Windows VM.
.DESCRIPTION
    Run this once inside your newly installed Origin VM directly from the host VMChannel share:
        powershell -ExecutionPolicy Bypass -File "\\YOUR-HOST-PC\VMChannel\MultiVMSetup\Setup-OriginVM.ps1"

    Automatically:
      1. Detects host & guest-config.json from the UNC path
      2. Copies MultiVMSetup into Documents\MultiVMSetup and registers the "MultiVM Bootstrap" logon task
      3. Installs Parsec and AutoHotkey v2 via winget (if EnableParsecAutoLogin is enabled)
      4. Maps configured guest SMB shares (inside the VM only)
      5. Renames the Origin VM to <OriginGuestName> (e.g. WinVM-99) and offers to shut down
.EXAMPLE
    .\Setup-OriginVM.ps1
.EXAMPLE
    .\Setup-OriginVM.ps1 -HostName MY-DESKTOP -SkipWinget
#>
[CmdletBinding()]
param(
    [string]$HostName = '',
    [string]$ChannelShareName = 'VMChannel',
    [switch]$SkipWinget,
    [switch]$NoShutdown,
    [switch]$NoElevate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Self-elevate to Administrator if needed
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    if (-not $NoElevate) {
        $exe = (Get-Process -Id $PID).Path
        $argList = @('-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
        if ($HostName)         { $argList += @('-HostName', "`"$HostName`"") }
        if ($ChannelShareName) { $argList += @('-ChannelShareName', "`"$ChannelShareName`"") }
        if ($SkipWinget)       { $argList += '-SkipWinget' }
        if ($NoShutdown)       { $argList += '-NoShutdown' }
        Start-Process -FilePath $exe -ArgumentList $argList -Verb RunAs
        exit 0
    }
    throw 'Administrator privileges are required to set up the Origin VM.'
}

function Write-Step { param([string]$Msg) Write-Host "`n=== $Msg ===" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Msg) Write-Host "  [OK]   $Msg" -ForegroundColor Green }
function Write-Warn { param([string]$Msg) Write-Host "  [WARN] $Msg" -ForegroundColor Yellow }
function Write-Info { param([string]$Msg) Write-Host "  [INFO] $Msg" -ForegroundColor Gray }

Write-Host @"
============================================================
  HyperV-MultiVM — Origin VM Automated Setup
============================================================
"@ -ForegroundColor Magenta

# 1. Detect HostName & ChannelShareName
Write-Step '1. Detecting Host & Guest Configuration'

$sourceDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($HostName) -and $sourceDir -match '^\\\\([^\\]+)\\([^\\]+)') {
    $HostName = $Matches[1]
    $ChannelShareName = $Matches[2]
}

$identityScript = Join-Path $sourceDir 'VMIdentity.ps1'
if (Test-Path -LiteralPath $identityScript) {
    . $identityScript
    $cfg = Get-GuestConfig -SearchDir $sourceDir
    if ([string]::IsNullOrWhiteSpace($HostName) -and -not [string]::IsNullOrWhiteSpace($cfg.HostName)) {
        $HostName = $cfg.HostName
    }
    if (-not [string]::IsNullOrWhiteSpace($cfg.ChannelShareName)) {
        $ChannelShareName = $cfg.ChannelShareName
    }
} else {
    $cfg = [pscustomobject]@{
        HostName              = $HostName
        BaseName              = 'WinVM'
        OriginGuestName       = 'WinVM-99'
        ChannelShareName      = $ChannelShareName
        MappedShares          = @()
        EnableParsecAutoLogin = $true
        EnableSteamSync       = $true
    }
}

if ([string]::IsNullOrWhiteSpace($HostName)) {
    $HostName = (Read-Host 'Enter your Hyper-V host computer name (e.g. MY-DESKTOP)').Trim()
}
if ([string]::IsNullOrWhiteSpace($HostName)) {
    throw 'HostName is required so this VM can sync from the host VMChannel share.'
}

$originGuestName = if (-not [string]::IsNullOrWhiteSpace($cfg.OriginGuestName)) { $cfg.OriginGuestName } else { "$($cfg.BaseName)-99" }
Write-Ok "Host: \\$HostName\$ChannelShareName | BaseName: $($cfg.BaseName) | Origin Name: $originGuestName"

# 2. Copy MultiVMSetup locally into Documents\MultiVMSetup
Write-Step '2. Installing MultiVMSetup Locally & Registering Boot Task'

$docsRoot = [Environment]::GetFolderPath('MyDocuments')
if ([string]::IsNullOrWhiteSpace($docsRoot)) {
    $docsRoot = Join-Path $env:USERPROFILE 'Documents'
}
$localDest = Join-Path $docsRoot 'MultiVMSetup'
if (-not (Test-Path -LiteralPath $localDest)) {
    New-Item -Path $localDest -ItemType Directory -Force | Out-Null
}

$normSrc  = [System.IO.Path]::GetFullPath($sourceDir).TrimEnd('\')
$normDest = [System.IO.Path]::GetFullPath($localDest).TrimEnd('\')
if ($normSrc -ine $normDest) {
    $roboOut = & robocopy $sourceDir $localDest /MIR /XD .git logs /XF .env *.log *.log.old *.waiting /R:2 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1
    if ($LASTEXITCODE -ge 8) {
        throw "Failed to copy MultiVMSetup to '$localDest' (robocopy exit $LASTEXITCODE): $($roboOut -join ' ')"
    }
    Write-Ok "Copied MultiVMSetup -> $localDest"
} else {
    Write-Ok "Already running from $localDest"
}

$regTaskScript = Join-Path $localDest 'Register-BootTask.ps1'
if (-not (Test-Path -LiteralPath $regTaskScript)) {
    throw "Register-BootTask.ps1 not found at '$regTaskScript'."
}
& $regTaskScript -HostName $HostName -ChannelShareName $ChannelShareName

# 3. Map configured guest SMB shares
Write-Step '3. Mapping Guest SMB Shares'
$mapScript = Join-Path $localDest 'Map-SmbShares.ps1'
if (Test-Path -LiteralPath $mapScript) {
    try {
        & $mapScript
        Write-Ok 'Mapped configured guest SMB shares.'
    } catch {
        Write-Warn "Map-SmbShares.ps1 reported an issue: $($_.Exception.Message)"
    }
}

# 4. Install Parsec & AutoHotkey v2 via winget (when Parsec auto-login is enabled)
Write-Step '4. Installing Guest Streaming Dependencies'
if ($SkipWinget) {
    Write-Info 'Skipping winget package installation (-SkipWinget).'
} elseif (-not [bool]$cfg.EnableParsecAutoLogin) {
    Write-Info 'Parsec auto-login is disabled in guest-config.json; skipping Parsec & AutoHotkey installation.'
} else {
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    $parsecExe = 'C:\Program Files\Parsec\parsecd.exe'
    $ahkExe    = 'C:\Program Files\AutoHotkey\v2\AutoHotkey64.exe'

    if (Test-Path -LiteralPath $parsecExe) {
        Write-Ok 'Parsec is already installed.'
    } elseif ($winget) {
        Write-Info 'Installing Parsec via winget...'
        & $winget.Source install --id Parsec.Parsec --silent --accept-source-agreements --accept-package-agreements
        if (Test-Path -LiteralPath $parsecExe) {
            Write-Ok 'Installed Parsec.'
        } else {
            Write-Warn 'Parsec install did not place parsecd.exe at the expected path — install manually from https://parsec.app/downloads if needed.'
        }
    } else {
        Write-Warn 'winget not found. Install Parsec manually from https://parsec.app/downloads'
    }

    if (Test-Path -LiteralPath $ahkExe) {
        Write-Ok 'AutoHotkey v2 is already installed.'
    } elseif ($winget) {
        Write-Info 'Installing AutoHotkey v2 via winget...'
        & $winget.Source install --id AutoHotkey.AutoHotkey --silent --accept-source-agreements --accept-package-agreements
        if (Test-Path -LiteralPath $ahkExe) {
            Write-Ok 'Installed AutoHotkey v2.'
        } else {
            Write-Warn 'AutoHotkey v2 not found at expected path — install manually from https://www.autohotkey.com/ if needed.'
        }
    } else {
        Write-Warn 'winget not found. Install AutoHotkey v2 manually from https://www.autohotkey.com/'
    }
}

# Clear any Parsec session on Origin so clones always start clean
$userBin = 'C:\ProgramData\Parsec\user.bin'
if (Test-Path -LiteralPath $userBin) {
    Stop-Service -Name 'Parsec' -Force -ErrorAction SilentlyContinue
    Get-Process -Name 'pservice', 'parsecd' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $userBin -Force -ErrorAction SilentlyContinue
    Write-Ok 'Cleared Parsec user.bin so cloned VMs always sign in cleanly.'
}

# 5. Rename Origin VM to <OriginGuestName> (e.g. WinVM-99)
Write-Step '5. Setting Origin VM Computer Name'
$renamed = $false
if ($env:COMPUTERNAME -ine $originGuestName) {
    Write-Info "Renaming computer '$env:COMPUTERNAME' -> '$originGuestName'..."
    Rename-Computer -NewName $originGuestName -Force
    $renamed = $true
    Write-Ok "Computer renamed to '$originGuestName' (takes effect on next boot)."
} else {
    Write-Ok "Computer name is already '$originGuestName'."
}

Write-Step 'Origin VM Setup Complete!'
Write-Host @"
This Origin VM is now ready to be cloned by HyperV-MultiVM.
Next steps on your HOST machine:
  1. Shut down this Origin VM completely
  2. Launch VM-Manager (.\Launch-VM-Manager.cmd)
  3. Press [O] -> Stage NVIDIA GPU Drivers into Origin VHDX
  4. Press [C] -> Batch Create Multiple VMs
"@ -ForegroundColor White

if (-not $NoShutdown) {
    $ans = Read-Host 'Shut down this Origin VM now so it is ready for cloning? [Y/n]'
    if ([string]::IsNullOrWhiteSpace($ans) -or $ans.Trim() -match '^(y|yes)$') {
        Stop-Computer -Force
    }
}

# Boot bootstrapper for MultiVMSetup
# Triggered at logon by Scheduled Task "MultiVM Bootstrap"
# Syncs the latest MultiVMSetup scripts from \\<HostName>\<ChannelShareName>\MultiVMSetup
# into Documents\MultiVMSetup-temp and executes init.ps1 from there.

$ErrorActionPreference = "Continue"

$BootstrapDir = $PSScriptRoot
if (Test-Path -LiteralPath (Join-Path $BootstrapDir "VMIdentity.ps1")) {
    . (Join-Path $BootstrapDir "VMIdentity.ps1")
}

$GuestCfg = if (Get-Command Get-GuestConfig -ErrorAction SilentlyContinue) {
    Get-GuestConfig -SearchDir $BootstrapDir
} else {
    [pscustomobject]@{ HostName = ''; ChannelShareName = 'VMChannel'; BaseName = 'WinVM' }
}

$HostName         = [string]$GuestCfg.HostName
$ChannelShareName = if ([string]::IsNullOrWhiteSpace($GuestCfg.ChannelShareName)) { 'VMChannel' } else { [string]$GuestCfg.ChannelShareName }
$VMChannelDir     = if (-not [string]::IsNullOrWhiteSpace($HostName)) { "\\$HostName\$ChannelShareName" } else { '' }
$RemoteSourceDir  = if ($VMChannelDir) { Join-Path $VMChannelDir "MultiVMSetup" } else { '' }
$RemoteInitScript = if ($RemoteSourceDir) { Join-Path $RemoteSourceDir "init.ps1" } else { '' }
$LogDir           = if ($VMChannelDir) { Join-Path $VMChannelDir "logs" } else { '' }
$FallbackLogDir   = Join-Path $env:ProgramData "MultiVMSetup\logs"
# Log file names are resolved after sync from VMIdentity.ps1 (<BaseName>-<LastMACSection>)
$LogFile          = $null
$FallbackLogFile  = $null

$DocumentsRoot = [Environment]::GetFolderPath("MyDocuments")
if ([string]::IsNullOrWhiteSpace($DocumentsRoot)) {
    $DocumentsRoot = Split-Path -Parent $BootstrapDir
}
$TempDir        = Join-Path $DocumentsRoot "MultiVMSetup-temp"
$TempInitScript = Join-Path $TempDir "init.ps1"
$FallbackInit   = Join-Path $BootstrapDir "init.ps1"

$ShareWaitSeconds = 30

# Lines logged before the share sync / log-name resolution are buffered and flushed afterwards
$script:PendingLog = New-Object System.Collections.Generic.List[string]
$script:ShareChecked = $false

function Invoke-BootstrapLogRotation {
    try {
        if ($LogFile -and (Test-Path -LiteralPath $LogFile)) {
            $item = Get-Item -LiteralPath $LogFile -ErrorAction SilentlyContinue
            if ($item -and $item.Length -gt 1MB) {
                Move-Item -LiteralPath $LogFile -Destination "$LogFile.old" -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {}
}

function Write-LogLines {
    param([string[]]$Lines)
    try {
        if ($LogDir -and $LogFile) {
            if (-not (Test-Path -LiteralPath $LogDir)) {
                New-Item -ItemType Directory -Path $LogDir -Force -ErrorAction Stop | Out-Null
            }
            Add-Content -LiteralPath $LogFile -Value $Lines -Encoding UTF8 -ErrorAction Stop
            return
        }
    } catch {}
    try {
        if (-not (Test-Path -LiteralPath $FallbackLogDir)) {
            New-Item -ItemType Directory -Path $FallbackLogDir -Force | Out-Null
        }
        Add-Content -LiteralPath $FallbackLogFile -Value $Lines -Encoding UTF8
    } catch {}
}

function Write-BootstrapLog {
    param([string]$Message, [string]$Level = "INFO")
    $line = "[{0}] [{1}] [bootstrap] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Write-Host $line
    if (-not $script:ShareChecked) {
        $script:PendingLog.Add($line)
        return
    }
    Write-LogLines -Lines @($line)
}

function Complete-LogBuffer {
    $script:ShareChecked = $true
    if ($script:PendingLog.Count -gt 0) {
        Write-LogLines -Lines $script:PendingLog.ToArray()
        $script:PendingLog.Clear()
    }
}

Write-BootstrapLog "=== bootstrap.ps1 started on $env:COMPUTERNAME ==="

$synced = $false
if ([string]::IsNullOrWhiteSpace($VMChannelDir)) {
    Write-BootstrapLog "HostName is not configured in guest-config.json or host.json. Run Register-BootTask.ps1 -HostName <YourHostPC> on the base VM." "WARN"
} else {
    $env:MULTIVM_CHANNEL_DIR = $VMChannelDir

    # Wait for the SMB share to come online after logon/reboot
    $deadline = (Get-Date).AddSeconds($ShareWaitSeconds)
    $remoteReady = Test-Path -LiteralPath $RemoteInitScript
    while ((-not $remoteReady) -and ((Get-Date) -lt $deadline)) {
        Start-Sleep -Seconds 1
        $remoteReady = Test-Path -LiteralPath $RemoteInitScript
    }

    if ($remoteReady) {
        Write-BootstrapLog "Found remote MultiVMSetup at '$RemoteSourceDir'. Syncing to '$TempDir'..."
        try {
            if (-not (Test-Path -LiteralPath $TempDir)) {
                New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
            }

            $roboOut = & robocopy $RemoteSourceDir $TempDir /MIR /XD .git logs /XF .env *.log *.log.old *.waiting /R:2 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1
            $roboExit = $LASTEXITCODE

            if ($roboExit -lt 8) {
                Write-BootstrapLog "Sync completed (robocopy exit code $roboExit)."
                $synced = $true
            } else {
                Write-BootstrapLog "robocopy failed with exit code ${roboExit}: $($roboOut -join ' ')" "WARN"
            }
        } catch {
            Write-BootstrapLog "Failed to sync from '$RemoteSourceDir': $_" "WARN"
        }
    } else {
        Write-BootstrapLog "Remote '$RemoteInitScript' not reachable after ${ShareWaitSeconds}s." "WARN"
    }
}

# Resolve this VM's log name from its MAC (<BaseName>-<LastMACSection>), so a fresh clone
# still named <BaseName>-99 logs under its own name rather than the origin VM's.
$vmLogName = $env:COMPUTERNAME
foreach ($identityScript in @((Join-Path $TempDir "VMIdentity.ps1"), (Join-Path $BootstrapDir "VMIdentity.ps1"))) {
    if (Test-Path -LiteralPath $identityScript) {
        try {
            . $identityScript
            $vmLogName = Get-VMTargetName
            break
        } catch {
            Write-BootstrapLog "Failed to load '$identityScript': $_" "WARN"
        }
    }
}
$LogFile         = if ($LogDir) { Join-Path $LogDir "$vmLogName.log" } else { $null }
$FallbackLogFile = Join-Path $FallbackLogDir "$vmLogName.log"

Invoke-BootstrapLogRotation
Complete-LogBuffer

$targetScript = $null
if ($synced -and (Test-Path -LiteralPath $TempInitScript)) {
    $targetScript = $TempInitScript
} elseif (Test-Path -LiteralPath $TempInitScript) {
    Write-BootstrapLog "Falling back to cached '$TempInitScript'." "WARN"
    $targetScript = $TempInitScript
} elseif (Test-Path -LiteralPath $FallbackInit) {
    Write-BootstrapLog "Falling back to local '$FallbackInit'." "WARN"
    $targetScript = $FallbackInit
}

if (-not $targetScript) {
    Write-BootstrapLog "No init.ps1 found in '$TempDir' or '$BootstrapDir'. Aborting." "ERROR"
    exit 1
}

Write-BootstrapLog "Launching '$targetScript'..."
& $targetScript
Write-BootstrapLog "=== bootstrap.ps1 finished ==="

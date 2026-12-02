# Boot initialization script for cloned VM
# Triggered at logon by Scheduled Task "MultiVM Bootstrap"

$ErrorActionPreference = "Continue"

$DocumentsDir = $PSScriptRoot
. (Join-Path $DocumentsDir "VMIdentity.ps1")

$GuestCfg = Get-GuestConfig -SearchDir $DocumentsDir
$BaseName = $GuestCfg.BaseName

# Resolve VMChannel path from bootstrap env var or guest-config.json
$VMChannelDir = if (-not [string]::IsNullOrWhiteSpace($env:MULTIVM_CHANNEL_DIR)) {
    $env:MULTIVM_CHANNEL_DIR
} elseif (-not [string]::IsNullOrWhiteSpace($GuestCfg.HostName)) {
    "\\$($GuestCfg.HostName)\$($GuestCfg.ChannelShareName)"
} else {
    ''
}

# Logs are keyed by the MAC-derived name so a fresh clone (still named <BaseName>-99)
# writes to its own <BaseName>-<LastMACSection>.log instead of the origin VM's log.
$VMLogName             = Get-VMTargetName -BaseName $BaseName
$LogDir                = if ($VMChannelDir) { Join-Path $VMChannelDir "logs" } else { '' }
$LogFile               = if ($LogDir) { Join-Path $LogDir "$VMLogName.log" } else { '' }
$FallbackLogDir        = Join-Path $env:ProgramData "MultiVMSetup\logs"
$FallbackLogFile       = Join-Path $FallbackLogDir "$VMLogName.log"
$MapSmbSharesScript    = Join-Path $DocumentsDir "Map-SmbShares.ps1"
$SteamClientSyncScript = Join-Path $DocumentsDir "Sync-HostSteamClient.ps1"
$SteamLibraryScript    = Join-Path $DocumentsDir "Register-SteamHostLibrary.ps1"
$ParsecAhkScript       = Join-Path $DocumentsDir "parsec.ahk"
$AutoHotkeyExe         = "C:\Program Files\AutoHotkey\v2\AutoHotkey64.exe"
$SteamExe              = "C:\Program Files (x86)\Steam\steam.exe"
$ParsecUserBin         = "C:\ProgramData\Parsec\user.bin"
$ParsecTriggerFile     = if ($VMChannelDir) { Join-Path $VMChannelDir "parsec_login.trigger" } else { '' }
$ParsecWaitingFile     = if ($VMChannelDir) { Join-Path $VMChannelDir "$($env:COMPUTERNAME).waiting" } else { '' }
$OriginVMName          = $GuestCfg.OriginGuestName
$EnableParsecAutoLogin = [bool]$GuestCfg.EnableParsecAutoLogin
$EnableSteamSync       = [bool]$GuestCfg.EnableSteamSync
$SteamSourceDir        = if (-not [string]::IsNullOrWhiteSpace($GuestCfg.SteamSourceDir)) { $GuestCfg.SteamSourceDir } else { 'Z:\Steam' }

function Invoke-LogRotation {
    foreach ($path in @($LogFile, $FallbackLogFile)) {
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        try {
            if (Test-Path -LiteralPath $path) {
                $item = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
                if ($item -and $item.Length -gt 1MB) {
                    Move-Item -LiteralPath $path -Destination "$path.old" -Force -ErrorAction SilentlyContinue
                }
            }
        } catch {}
    }
}

# Logs go to \\<Host>\<VMChannel>\logs\<BaseName>-<LastMACSection>.log (shared with bootstrap.ps1).
# Falls back to C:\ProgramData\MultiVMSetup\logs\ if the share is unreachable.
function Write-InitLog {
    param([string]$Message, [string]$Level = "INFO")
    $line = "[{0}] [{1}] [init] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Write-Host $line
    try {
        if ($LogDir -and $LogFile) {
            if (-not (Test-Path -LiteralPath $LogDir)) {
                New-Item -ItemType Directory -Path $LogDir -Force -ErrorAction Stop | Out-Null
            }
            Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
            return
        }
    } catch {}
    try {
        if (-not (Test-Path -LiteralPath $FallbackLogDir)) {
            New-Item -ItemType Directory -Path $FallbackLogDir -Force -ErrorAction Stop | Out-Null
        }
        Add-Content -LiteralPath $FallbackLogFile -Value $line -Encoding UTF8
    } catch {}
}

function Test-ParsecSignedIn {
    try {
        if (Test-Path -LiteralPath $ParsecUserBin) {
            $item = Get-Item -LiteralPath $ParsecUserBin -ErrorAction SilentlyContinue
            return ($null -ne $item -and $item.Length -gt 0)
        }
    } catch {}
    return $false
}

function Stop-ParsecAll {
    Stop-Service -Name "Parsec" -Force -ErrorAction SilentlyContinue
    Get-Process -Name "pservice", "parsecd" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

    $deadline = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Name "pservice", "parsecd" -ErrorAction SilentlyContinue)) {
            return
        }
        Start-Sleep -Milliseconds 250
    }
    Write-InitLog "Timed out waiting for Parsec processes to exit." "WARN"
}

function Get-TriggerTimestamp {
    param([string]$Path)
    try {
        if (Test-Path -LiteralPath $Path) {
            return (Get-Item -LiteralPath $Path -ErrorAction Stop).LastWriteTimeUtc
        }
    } catch {}
    return $null
}

function Set-ParsecWaitingStatus {
    try {
        if (Test-Path -LiteralPath $VMChannelDir) {
            $status = "STATUS=WAITING_FOR_PARSEC_LOGIN`r`nVM=$($env:COMPUTERNAME)`r`nTIMESTAMP=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
            Set-Content -LiteralPath $ParsecWaitingFile -Value $status -Encoding UTF8 -Force
            Write-InitLog "Created waiting status file: $ParsecWaitingFile"
            return $true
        } else {
            Write-InitLog "VMChannel '$VMChannelDir' not reachable; skipping waiting status file." "WARN"
            return $false
        }
    } catch {
        Write-InitLog "Failed to write waiting status file '$ParsecWaitingFile': $_" "WARN"
        return $false
    }
}

function Clear-ParsecWaitingStatus {
    try {
        if (Test-Path -LiteralPath $ParsecWaitingFile) {
            Remove-Item -LiteralPath $ParsecWaitingFile -Force -ErrorAction SilentlyContinue
            Write-InitLog "Cleared waiting status file: $ParsecWaitingFile"
        }
    } catch {
        Write-InitLog "Failed to remove waiting status file '$ParsecWaitingFile': $_" "WARN"
    }
}


# Step 1: Rename computer to <BaseName>-<LastMACSection> on first boot
function Set-ComputerNameToMACLastSection {
    $MACAddress = Get-PrimaryMacAddress
    if (-not $MACAddress) {
        Write-InitLog "Could not detect a valid MAC address." "WARN"
        return $false
    }

    $lastSection = ($MACAddress.Split('-'))[-1].ToUpperInvariant()
    $currentName = $env:COMPUTERNAME
    $newComputerName = "${BaseName}-$lastSection"

    if ($currentName -ne $newComputerName) {
        Write-InitLog "First boot detected (MAC $MACAddress): renaming '$currentName' -> '$newComputerName'."

        # Clear any cloned Parsec session so this VM signs in fresh with its unique hostname after reboot
        if (Test-Path -LiteralPath $ParsecUserBin) {
            Write-InitLog "Removing cloned Parsec user.bin so fresh login happens under '$newComputerName'."
            Stop-ParsecAll
            Remove-Item -LiteralPath $ParsecUserBin -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $ParsecUserBin) {
                Write-InitLog "Failed to delete cloned '$ParsecUserBin' (file still exists)." "ERROR"
            }
        }

        Write-InitLog "Renaming computer to '$newComputerName' and restarting..."
        try {
            Rename-Computer -NewName $newComputerName -Force -Restart -ErrorAction Stop
            return $true
        } catch {
            Write-InitLog "Rename-Computer failed: $_" "ERROR"
            return $false
        }
    }

    Write-InitLog "Computer name is already '$currentName'."
    return $false
}

# Step 1.5: Disable all Visual Effects except "Show window contents while dragging"
function Set-VMVisualEffects {
    try {
        $regUpdates = @(
            @{ Path = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects"; Name = "VisualFXSetting"; Value = 3; Type = "DWord" }
            @{ Path = "HKCU:\Control Panel\Desktop"; Name = "UserPreferencesMask"; Value = ([byte[]](0x90, 0x12, 0x03, 0x80, 0x10, 0x00, 0x00, 0x00)); Type = "Binary" }
            @{ Path = "HKCU:\Control Panel\Desktop"; Name = "DragFullWindows"; Value = "1"; Type = "String" }
            @{ Path = "HKCU:\Control Panel\Desktop"; Name = "FontSmoothing"; Value = "0"; Type = "String" }
            @{ Path = "HKCU:\Control Panel\Desktop\WindowMetrics"; Name = "MinAnimate"; Value = "0"; Type = "String" }
            @{ Path = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"; Name = "ListviewAlphaSelect"; Value = 0; Type = "DWord" }
            @{ Path = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"; Name = "ListviewShadow"; Value = 0; Type = "DWord" }
            @{ Path = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"; Name = "TaskbarAnimations"; Value = 0; Type = "DWord" }
            @{ Path = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"; Name = "IconsOnly"; Value = 1; Type = "DWord" }
            @{ Path = "HKCU:\Software\Microsoft\Windows\DWM"; Name = "EnableAeroPeek"; Value = 0; Type = "DWord" }
            @{ Path = "HKCU:\Software\Microsoft\Windows\DWM"; Name = "AlwaysHibernateThumbnails"; Value = 0; Type = "DWord" }
            @{ Path = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"; Name = "EnableTransparency"; Value = 0; Type = "DWord" }
        )

        foreach ($entry in $regUpdates) {
            if (-not (Test-Path -LiteralPath $entry.Path)) {
                New-Item -Path $entry.Path -Force | Out-Null
            }
            New-ItemProperty -Path $entry.Path -Name $entry.Name -Value $entry.Value -PropertyType $entry.Type -Force | Out-Null
        }

        # Apply visual effects immediately to the live desktop session
        if (-not ("VisualEffectsNative" -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class VisualEffectsNative {
    [StructLayout(LayoutKind.Sequential)]
    public struct ANIMATIONINFO {
        public uint cbSize;
        public int iMinAnimate;
    }

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, IntPtr pvParam, uint fWinIni);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, ref ANIMATIONINFO pvParam, uint fWinIni);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
}
"@ -ErrorAction Stop
        }

        $spif = [uint32]0x03 # SPIF_UPDATEINIFILE | SPIF_SENDCHANGE
        [VisualEffectsNative]::SystemParametersInfo(0x103F, 0, [IntPtr]::Zero, $spif) | Out-Null # SPI_SETUIEFFECTS = false
        [VisualEffectsNative]::SystemParametersInfo(0x0025, 1, [IntPtr]::Zero, $spif) | Out-Null # SPI_SETDRAGFULLWINDOWS = true
        [VisualEffectsNative]::SystemParametersInfo(0x004B, 0, [IntPtr]::Zero, $spif) | Out-Null # SPI_SETFONTSMOOTHING = false
        [VisualEffectsNative]::SystemParametersInfo(0x1043, 0, [IntPtr]::Zero, $spif) | Out-Null # SPI_SETCLIENTAREAANIMATION = false
        [VisualEffectsNative]::SystemParametersInfo(0x1025, 0, [IntPtr]::Zero, $spif) | Out-Null # SPI_SETDROPSHADOW = false

        $anim = New-Object VisualEffectsNative+ANIMATIONINFO
        $anim.cbSize = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf($anim)
        $anim.iMinAnimate = 0
        [VisualEffectsNative]::SystemParametersInfo(0x0049, $anim.cbSize, [ref]$anim, $spif) | Out-Null # SPI_SETANIMATION = false

        $msgResult = [UIntPtr]::Zero
        [VisualEffectsNative]::SendMessageTimeout([IntPtr]0xFFFF, 0x001A, [UIntPtr]::Zero, "Policy", 0x0002, 2000, [ref]$msgResult) | Out-Null

        Write-InitLog "Visual effects set to Custom (all disabled except 'Show window contents while dragging')."
    } catch {
        Write-InitLog "Failed to configure visual effects: $_" "WARN"
    }
}

# Step 2: Sync Steam client from host ($SteamSourceDir) and register read-only host Steam library
function Invoke-SteamHostLibrarySetup {
    if (-not $EnableSteamSync) {
        Write-InitLog "Steam host sync disabled in guest-config.json; skipping."
        return
    }
    if (-not (Test-Path -LiteralPath $SteamSourceDir)) {
        Write-InitLog "Host Steam directory '$SteamSourceDir' not found; skipping host Steam sync."
        return
    }

    if (Test-Path -LiteralPath $SteamClientSyncScript) {
        try {
            Write-InitLog "Running Sync-HostSteamClient.ps1 from '$SteamSourceDir' (RestartSteam=false)..."
            & $SteamClientSyncScript -SourceSteamDir $SteamSourceDir -RestartSteam $false *>&1 | ForEach-Object {
                Write-InitLog ([string]$_)
            }
            Write-InitLog "Sync-HostSteamClient.ps1 completed."
        } catch {
            Write-InitLog "Sync-HostSteamClient.ps1 failed: $_" "WARN"
        }
    } else {
        Write-InitLog "Steam client sync script not found at '$SteamClientSyncScript'." "WARN"
    }

    if (-not (Test-Path -LiteralPath $SteamExe)) {
        Write-InitLog "Steam still not found after host sync; falling back to winget..."
        winget install Valve.steam --silent --accept-source-agreements --accept-package-agreements --source winget *>&1 |
            ForEach-Object { Write-InitLog ([string]$_) }
        if ($LASTEXITCODE -ne 0 -or (-not (Test-Path -LiteralPath $SteamExe))) {
            Write-InitLog "Steam installation failed or steam.exe still missing (exit code $LASTEXITCODE)." "ERROR"
            return
        }
        Start-Sleep -Seconds 2
    }

    if (-not (Test-Path -LiteralPath $SteamLibraryScript)) {
        Write-InitLog "Steam library script not found at '$SteamLibraryScript'." "WARN"
        return
    }

    $sourceSteamApps = Join-Path $SteamSourceDir "steamapps"
    try {
        Write-InitLog "Running Register-SteamHostLibrary.ps1 from '$sourceSteamApps' (RestartSteam=false)..."
        & $SteamLibraryScript -SourceSteamApps $sourceSteamApps -RestartSteam $false *>&1 | ForEach-Object {
            Write-InitLog ([string]$_)
        }
        Write-InitLog "Register-SteamHostLibrary.ps1 completed."
    } catch {
        Write-InitLog "Register-SteamHostLibrary.ps1 failed: $_" "ERROR"
    }
}

# Step 3: Ensure Parsec is signed in (with host trigger file retry for email IP approval)
function Invoke-ParsecLoginAttempt {
    Write-InitLog "Stopping Parsec processes for a clean login attempt..."
    Stop-ParsecAll

    Write-InitLog "Launching hardened parsec.ahk..."
    # Do NOT use Start-Process -Wait: in Windows PowerShell 5.1 it waits for the entire
    # descendant process tree (including parsecd.exe spawned by parsec.ahk), which hangs
    # indefinitely when Parsec stays open on the login/error screen after parsec.ahk exits.
    $ahkArgs = if ($VMChannelDir) { "`"$ParsecAhkScript`" `"$VMChannelDir`"" } else { "`"$ParsecAhkScript`"" }
    $proc = Start-Process -FilePath $AutoHotkeyExe -ArgumentList $ahkArgs -PassThru
    # Cache handle in PS 5.1 so ExitCode is populated reliably after WaitForExit
    $null = $proc.Handle
    if (-not $proc.WaitForExit(120000)) {
        Write-InitLog "parsec.ahk timed out after 120s; terminating AutoHotkey process." "WARN"
        try { $proc.Kill() } catch {}
        $proc.WaitForExit(5000) | Out-Null
    }
    Write-InitLog "parsec.ahk exited with code $($proc.ExitCode)."

    return (Test-ParsecSignedIn)
}

function Start-ParsecServiceCleanly {
    # Allow parsecd.exe to finish flushing user.bin before stopping the standalone process
    Start-Sleep -Milliseconds 1500
    # Stop any standalone parsecd.exe launched by parsec.ahk so the Windows Service owns the single daemon cleanly
    Stop-ParsecAll
    Start-Service -Name "Parsec" -ErrorAction SilentlyContinue
}

function Ensure-ParsecSignedIn {
    if (-not $EnableParsecAutoLogin) {
        Write-InitLog "Parsec auto-login disabled in guest-config.json; skipping."
        return
    }
    if ($env:COMPUTERNAME -eq $OriginVMName) {
        Write-InitLog "Origin VM ($env:COMPUTERNAME) detected; skipping Parsec sign-in."
        Clear-ParsecWaitingStatus
        return
    }

    if (Test-ParsecSignedIn) {
        Write-InitLog "Parsec is already signed in (user.bin present)."
        Clear-ParsecWaitingStatus
        Start-Service -Name "Parsec" -ErrorAction SilentlyContinue
        return
    }

    if (-not (Test-Path -LiteralPath $AutoHotkeyExe)) {
        Write-InitLog "AutoHotkey v2 not found at '$AutoHotkeyExe'; cannot automate Parsec login." "ERROR"
        return
    }
    if (-not (Test-Path -LiteralPath $ParsecAhkScript)) {
        Write-InitLog "Parsec AHK script not found at '$ParsecAhkScript'; cannot automate Parsec login." "ERROR"
        return
    }

    Write-InitLog "Parsec is NOT signed in (user.bin missing). Starting login flow..."

    # Wait briefly for VMChannel to come online so baseline trigger snapshot & status file work reliably
    $channelWaitEnd = (Get-Date).AddSeconds(15)
    while ((-not (Test-Path -LiteralPath $VMChannelDir)) -and ((Get-Date) -lt $channelWaitEnd)) {
        Start-Sleep -Seconds 1
    }

    $channelInitialized = (Test-Path -LiteralPath $VMChannelDir)
    $lastTriggerTime = if ($channelInitialized) { Get-TriggerTimestamp -Path $ParsecTriggerFile } else { $null }

    # Initial login attempt on boot
    if (Invoke-ParsecLoginAttempt) {
        Write-InitLog "Parsec signed in successfully!"
        Clear-ParsecWaitingStatus
        Start-ParsecServiceCleanly
        return
    }

    if (-not $channelInitialized -and (Test-Path -LiteralPath $VMChannelDir)) {
        $channelInitialized = $true
        $lastTriggerTime = Get-TriggerTimestamp -Path $ParsecTriggerFile
        Write-InitLog "VMChannel came online; baselined trigger timestamp ($lastTriggerTime)."
    }

    $waitingFileCreated = Set-ParsecWaitingStatus
    Write-InitLog "Parsec still not signed in (e.g. awaiting email IP approval). Polling for '$ParsecTriggerFile' or user.bin..."

    while (-not (Test-ParsecSignedIn)) {
        Start-Sleep -Seconds 2

        if (Test-ParsecSignedIn) {
            break
        }

        if (Test-Path -LiteralPath $VMChannelDir) {
            # If VMChannel just came online after boot, baseline any pre-existing trigger file without false-firing
            if (-not $channelInitialized) {
                $channelInitialized = $true
                $lastTriggerTime = Get-TriggerTimestamp -Path $ParsecTriggerFile
                Write-InitLog "VMChannel came online; baselined trigger timestamp ($lastTriggerTime)."
            }
            if (-not $waitingFileCreated) {
                $waitingFileCreated = Set-ParsecWaitingStatus
            }
        }

        $currentTriggerTime = Get-TriggerTimestamp -Path $ParsecTriggerFile
        $triggered = $false

        if ($channelInitialized -and ($null -ne $currentTriggerTime)) {
            if ($null -eq $lastTriggerTime -or $currentTriggerTime -gt $lastTriggerTime) {
                $triggered = $true
            }
        }

        if ($triggered) {
            Write-InitLog "Host trigger detected ($ParsecTriggerFile updated at $currentTriggerTime). Retrying Parsec login..."
            $lastTriggerTime = $currentTriggerTime

            if (Invoke-ParsecLoginAttempt) {
                Write-InitLog "Parsec signed in successfully after host trigger!"
                break
            }

            $waitingFileCreated = Set-ParsecWaitingStatus
            Write-InitLog "Login attempt did not produce user.bin yet. Continuing to watch '$ParsecTriggerFile'..."
        }
    }

    Clear-ParsecWaitingStatus
    Start-ParsecServiceCleanly
    Write-InitLog "Parsec is signed in and Windows service is running cleanly."
}

# --- Main ---
Invoke-LogRotation
Write-InitLog "=== init.ps1 started on $env:COMPUTERNAME ==="

$willRestart = Set-ComputerNameToMACLastSection
if ($willRestart) {
    exit 0
}

# Wait briefly for network drives / desktop to settle on logon
Start-Sleep -Seconds 3

if (Test-Path -LiteralPath $MapSmbSharesScript) {
    try { & $MapSmbSharesScript } catch { Write-InitLog "Map-SmbShares.ps1 failed: $_" "WARN" }
}

Set-VMVisualEffects
Invoke-SteamHostLibrarySetup
Ensure-ParsecSignedIn

if (Test-Path -LiteralPath $SteamExe) {
    if (-not (Get-Process -Name "steam" -ErrorAction SilentlyContinue)) {
        Write-InitLog "Starting Steam silently after setup..."
        Start-Process -FilePath $SteamExe -ArgumentList "-silent"
    } else {
        Write-InitLog "Steam is already running."
    }
} else {
    Write-InitLog "Steam executable not found at '$SteamExe'; skipping Steam launch." "WARN"
}

Write-InitLog "=== init.ps1 finished ==="

<#
.SYNOPSIS
    Syncs a lightweight local Steam client installation (C:\Program Files (x86)\Steam)
    from a read-only host Steam directory (Z:\Steam) using symlinks for static client
    files/folders and local writable directories for per-VM state.

.DESCRIPTION
    Avoids downloading ~300 MB of Steam client packages over Wi-Fi, decompressing ~1.18 GB
    on CPU, and writing ~1.43 GB per VM on first boot.

    On every boot, this script dynamically discovers all top-level directories and files
    in Z:\Steam using a denylist of per-VM/private/mutable entries so it remains resilient
    across Steam client updates and long periods of VM inactivity:
      - Local writable directories (never shared with host):
        appcache, config, depotcache, dumps, logs, package, steamapps, userdata
      - Excluded host files (never shared with host):
        ssfn*, steam.cfg, *.old, *.log, *.dmp, *.mdmp, .crash,
        update_hosts_cached.vdf, .cef-dev-tools-size.vdf
      - Copied locally (synced when size or timestamp changes):
        steam.exe (~5.8 MB), package\steam_client_*.{manifest,installed} (~520 KB)
      - Symlinked dynamically to Z:\Steam:
        All other directories (bin, steamui, clientui, public, resource, etc.)
        and root files (DLLs, helper EXEs, JSON/signatures, etc.)
      - Local steam.cfg:
        Writes BootStrapperInhibitAll=enable and BootStrapperForceSelfUpdate=disable
        so VMs do not attempt to self-update over read-only symlinks.
      - Windows integration:
        Ensures Steam registry keys, steam:// protocol handler, Desktop/Start Menu
        shortcuts, and Steam Client Service are registered.

    The script is idempotent and safe to run on every VM boot.

.PARAMETER SourceSteamDir
    Path to the read-only host Steam installation directory. Default: Z:\Steam

.PARAMETER LocalSteamDir
    Path to the local Steam installation directory. Default: C:\Program Files (x86)\Steam

.PARAMETER WaitTimeoutSeconds
    Seconds to wait for SourceSteamDir\steam.exe to become available. Default: 30

.PARAMETER RestartSteam
    If Steam was running before the script ran, restart it automatically afterward. Default: $false

.PARAMETER ReplaceLocalStaticItems
    If $true, replaces existing real local static directories/files (e.g. from a prior full
    Steam install) with symlinks and removes leftover local package\*.zip* archives. Default: $true
#>
[CmdletBinding()]
param(
    [string]$SourceSteamDir = "Z:\Steam",
    [string]$LocalSteamDir = "C:\Program Files (x86)\Steam",
    [int]$WaitTimeoutSeconds = 30,
    [bool]$RestartSteam = $false,
    [bool]$ReplaceLocalStaticItems = $true
)

$ErrorActionPreference = "Stop"

#region Constants

$LocalOnlyDirs = @(
    "appcache",
    "config",
    "depotcache",
    "dumps",
    "htmlcache",
    "logs",
    "package",
    "steamapps",
    "userdata"
)

$LocalOnlyDirSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($d in $LocalOnlyDirs) { [void]$LocalOnlyDirSet.Add($d) }

$ExcludedExactFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($f in @("steam.cfg", "update_hosts_cached.vdf", ".cef-dev-tools-size.vdf", ".crash")) {
    [void]$ExcludedExactFiles.Add($f)
}

$ExcludedFileWildcards = @(
    "ssfn*",
    "*.old",
    "*.log",
    "*.log.last",
    "*.tmp",
    "*.bak",
    "*.dmp",
    "*.mdmp"
)

#endregion

#region Helpers

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Write-Output "[$ts] [$Level] $Message"
}

function Ensure-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    if (Test-Path -LiteralPath $Path) {
        $attrs = [System.IO.File]::GetAttributes($Path)
        if ($attrs -band [System.IO.FileAttributes]::ReadOnly) {
            [System.IO.File]::SetAttributes($Path, ($attrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
        }
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Remove-ReparsePoint {
    param([System.IO.FileSystemInfo]$Item)
    if ($Item.Attributes -band [System.IO.FileAttributes]::Directory) {
        [System.IO.Directory]::Delete($Item.FullName)
    } else {
        [System.IO.File]::Delete($Item.FullName)
    }
}

function Remove-ReparsePointAtPath {
    param([string]$Path)
    try {
        $attrs = [System.IO.File]::GetAttributes($Path)
    } catch [System.IO.FileNotFoundException] {
        return $false
    } catch [System.IO.DirectoryNotFoundException] {
        return $false
    }
    if ($attrs -band [System.IO.FileAttributes]::ReparsePoint) {
        if ($attrs -band [System.IO.FileAttributes]::Directory) {
            [System.IO.Directory]::Delete($Path)
        } else {
            [System.IO.File]::Delete($Path)
        }
        return $true
    }
    return $false
}

function Test-IsExcludedRootFile {
    param([string]$FileName)
    if ($ExcludedExactFiles.Contains($FileName)) {
        return $true
    }
    foreach ($pattern in $ExcludedFileWildcards) {
        if ($FileName -like $pattern) {
            return $true
        }
    }
    return $false
}

function Copy-FileIfChanged {
    param(
        [System.IO.FileInfo]$SourceFile,
        [string]$DestPath
    )
    # Remove any symlink (including dangling symlinks where Test-Path returns $false in PS 5.1)
    [void](Remove-ReparsePointAtPath -Path $DestPath)

    $needsCopy = $true
    if (Test-Path -LiteralPath $DestPath) {
        $destItem = Get-Item -LiteralPath $DestPath -Force -ErrorAction SilentlyContinue
        if ($destItem) {
            if ($destItem.Attributes -band [System.IO.FileAttributes]::Directory) {
                Remove-Item -LiteralPath $DestPath -Recurse -Force
            } elseif (($destItem.Length -eq $SourceFile.Length) -and
                ([math]::Abs(($destItem.LastWriteTimeUtc - $SourceFile.LastWriteTimeUtc).TotalSeconds) -lt 2)) {
                $needsCopy = $false
            }
        }
    }

    if (-not $needsCopy) {
        return $false
    }

    if (Test-Path -LiteralPath $DestPath) {
        $attrs = [System.IO.File]::GetAttributes($DestPath)
        if ($attrs -band [System.IO.FileAttributes]::ReadOnly) {
            [System.IO.File]::SetAttributes($DestPath, ($attrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
        }
    }

    Copy-Item -LiteralPath $SourceFile.FullName -Destination $DestPath -Force
    $copiedAttrs = [System.IO.File]::GetAttributes($DestPath)
    if ($copiedAttrs -band [System.IO.FileAttributes]::ReadOnly) {
        [System.IO.File]::SetAttributes($DestPath, ($copiedAttrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
    }
    [System.IO.File]::SetLastWriteTimeUtc($DestPath, $SourceFile.LastWriteTimeUtc)
    return $true
}

function Stop-SteamAll {
    param([string]$SteamExe)
    $steamProcs = Get-Process -Name "steam" -ErrorAction SilentlyContinue
    $wasRunning = [bool]$steamProcs

    if ($wasRunning) {
        Write-Log "Steam is running. Shutting it down gracefully before syncing host Steam client..."
        if (Test-Path -LiteralPath $SteamExe) {
            Start-Process -FilePath $SteamExe -ArgumentList "-shutdown" -NoNewWindow -ErrorAction SilentlyContinue
        }

        $deadline = (Get-Date).AddSeconds(20)
        while ((Get-Date) -lt $deadline) {
            if (-not (Get-Process -Name "steam" -ErrorAction SilentlyContinue)) {
                Write-Log "Steam shut down cleanly."
                break
            }
            Start-Sleep -Milliseconds 500
        }
    }

    $lingering = Get-Process -Name "steam", "steamwebhelper", "steamerrorreporter", "steamerrorreporter64", "gameoverlayui", "gameoverlayui64" -ErrorAction SilentlyContinue
    if ($lingering) {
        Write-Log "Terminating lingering Steam processes..." "WARN"
        $lingering | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }

    # Stop Steam Client Service briefly if active so bin\SteamService.dll is not locked during conversion
    $svc = Get-Service -Name "Steam Client Service" -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
        try {
            Stop-Service -Name "Steam Client Service" -Force -ErrorAction Stop
            $svc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(10))
        } catch {
            Write-Log "Could not cleanly stop Steam Client Service: $_" "WARN"
        }
    }

    return $wasRunning
}

function Ensure-Shortcut {
    param(
        [string]$ShortcutPath,
        [string]$TargetPath,
        [string]$WorkingDirectory
    )
    if (Test-Path -LiteralPath $ShortcutPath) {
        return
    }
    try {
        Ensure-Directory -Path (Split-Path -Parent $ShortcutPath)
        $shell = New-Object -ComObject WScript.Shell
        $sc = $shell.CreateShortcut($ShortcutPath)
        $sc.TargetPath = $TargetPath
        $sc.WorkingDirectory = $WorkingDirectory
        $sc.IconLocation = "$TargetPath,0"
        $sc.Save()
        Write-Log "Created shortcut: $ShortcutPath"
    } catch {
        Write-Log "Could not create shortcut '$ShortcutPath': $_" "WARN"
    }
}

function Ensure-SteamRegistryAndIntegration {
    param([string]$SteamDir, [string]$SteamExePath)

    $normalizedDir = $SteamDir.TrimEnd("\")
    $forwardDir = $normalizedDir.Replace("\", "/").ToLowerInvariant()
    $forwardExe = $SteamExePath.Replace("\", "/").ToLowerInvariant()

    # HKLM InstallPath
    $hklmPath = "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam"
    if (-not (Test-Path -LiteralPath $hklmPath)) {
        New-Item -Path $hklmPath -Force | Out-Null
    }
    Set-ItemProperty -Path $hklmPath -Name "InstallPath" -Value $normalizedDir

    # HKCU SteamPath & SteamExe
    $hkcuPath = "HKCU:\Software\Valve\Steam"
    if (-not (Test-Path -LiteralPath $hkcuPath)) {
        New-Item -Path $hkcuPath -Force | Out-Null
    }
    Set-ItemProperty -Path $hkcuPath -Name "SteamPath" -Value $forwardDir
    Set-ItemProperty -Path $hkcuPath -Name "SteamExe"  -Value $forwardExe

    # steam:// URL protocol handler
    try {
        $protoRoot = "Registry::HKEY_CLASSES_ROOT\steam"
        if (-not (Test-Path -LiteralPath $protoRoot)) {
            New-Item -Path $protoRoot -Force | Out-Null
        }
        Set-ItemProperty -Path $protoRoot -Name "(Default)" -Value "URL:steam protocol"
        Set-ItemProperty -Path $protoRoot -Name "URL Protocol" -Value ""

        $protoIcon = "$protoRoot\DefaultIcon"
        if (-not (Test-Path -LiteralPath $protoIcon)) {
            New-Item -Path $protoIcon -Force | Out-Null
        }
        Set-ItemProperty -Path $protoIcon -Name "(Default)" -Value "`"$SteamExePath`",0"

        $protoCmd = "$protoRoot\shell\open\command"
        if (-not (Test-Path -LiteralPath $protoCmd)) {
            New-Item -Path $protoCmd -Force | Out-Null
        }
        Set-ItemProperty -Path $protoCmd -Name "(Default)" -Value "`"$SteamExePath`" -- `"%1`""
    } catch {
        Write-Log "Could not register steam:// protocol handler: $_" "WARN"
    }

    # Desktop & Start Menu shortcuts (only if missing)
    Ensure-Shortcut -ShortcutPath "C:\Users\Public\Desktop\Steam.lnk" -TargetPath $SteamExePath -WorkingDirectory $normalizedDir
    Ensure-Shortcut -ShortcutPath "C:\ProgramData\Microsoft\Windows\Start Menu\Programs\Steam\Steam.lnk" -TargetPath $SteamExePath -WorkingDirectory $normalizedDir

    # Register Steam Client Service if missing (e.g. fresh VM clone where winget never ran)
    $svc = Get-Service -Name "Steam Client Service" -ErrorAction SilentlyContinue
    if (-not $svc) {
        $serviceExe = Join-Path $normalizedDir "bin\SteamService.exe"
        if (Test-Path -LiteralPath $serviceExe) {
            try {
                Write-Log "Steam Client Service not registered; installing via '$serviceExe /install'..."
                $proc = Start-Process -FilePath $serviceExe -ArgumentList "/install" -NoNewWindow -PassThru
                # Cache handle in PS 5.1 so ExitCode is populated after WaitForExit
                $null = $proc.Handle
                if (-not $proc.WaitForExit(15000)) {
                    Write-Log "Timed out waiting for SteamService.exe /install." "WARN"
                } else {
                    Write-Log "SteamService.exe /install exited with code $($proc.ExitCode)."
                }
            } catch {
                Write-Log "Failed to install Steam Client Service: $_" "WARN"
            }
        }
    }
}

#endregion

$SourceSteamDir = $SourceSteamDir.TrimEnd("\")
$LocalSteamDir  = $LocalSteamDir.TrimEnd("\")
$sourceSteamExe = Join-Path $SourceSteamDir "steam.exe"
$localSteamExe  = Join-Path $LocalSteamDir "steam.exe"

# 1. Wait for host Steam share to become available
$waitEnd = (Get-Date).AddSeconds($WaitTimeoutSeconds)
while (-not (Test-Path -LiteralPath $sourceSteamExe)) {
    if ((Get-Date) -ge $waitEnd) {
        throw "Source Steam executable '$sourceSteamExe' was not accessible after $WaitTimeoutSeconds seconds."
    }
    Write-Log "Waiting for '$sourceSteamExe' to become available..."
    Start-Sleep -Seconds 2
}
Write-Log "Found host Steam installation: $SourceSteamDir"

# 2. Ensure Local-to-Remote symlink evaluation is enabled
try {
    $symlinkPolicy = (fsutil behavior query SymlinkEvaluation) -join "`n"
    if ($symlinkPolicy -match "Local-to-remote symbolic link evaluation is:\s*DISABLED") {
        Write-Log "Enabling Local-to-Remote symlink evaluation (L2R)..."
        fsutil behavior set SymlinkEvaluation L2R:1 | Out-Null
    }
} catch {
    Write-Log "Could not verify/set SymlinkEvaluation policy: $_" "WARN"
}

# 3. Stop Steam if running before modifying symlinks/binaries
$wasSteamRunning = Stop-SteamAll -SteamExe $localSteamExe

# 4. Enumerate host directories and files BEFORE mutating local state (abort on any SMB error)
$sourceDirs  = @(Get-ChildItem -LiteralPath $SourceSteamDir -Directory)
$sourceFiles = @(Get-ChildItem -LiteralPath $SourceSteamDir -File)

$sourcePkgDir = Join-Path $SourceSteamDir "package"
$sourcePkgManifests = @()
$pkgEnumerated = $false
if ($sourceDirs | Where-Object { $_.Name -ieq "package" }) {
    # Do NOT use Test-Path here: enumerate directly so any transient SMB error aborts instead of wiping manifests
    $sourcePkgManifests = @(
        Get-ChildItem -LiteralPath $sourcePkgDir -File |
        Where-Object { $_.Name -like "steam_client_*.manifest" -or $_.Name -like "steam_client_*.installed" }
    )
    $pkgEnumerated = $true
}

# 5. Prepare local Steam root and per-VM writable directories
Ensure-Directory -Path $LocalSteamDir
foreach ($dirName in $LocalOnlyDirs) {
    $localDirPath = Join-Path $LocalSteamDir $dirName
    # Remove any symlink (including dangling symlinks where Test-Path returns $false in PS 5.1)
    [void](Remove-ReparsePointAtPath -Path $localDirPath)
    Ensure-Directory -Path $localDirPath
}

# Build map of existing top-level items in LocalSteamDir (Force catches dangling symlinks in PS 5.1)
$existingItems = @{}
foreach ($item in @(Get-ChildItem -LiteralPath $LocalSteamDir -Force -ErrorAction SilentlyContinue)) {
    $existingItems[$item.Name.ToLowerInvariant()] = $item
}

# 6. Sync static client directories as symlinks
$linkedDirs = 0
$expectedDirNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

foreach ($dir in $sourceDirs) {
    if ($LocalOnlyDirSet.Contains($dir.Name)) {
        continue
    }
    [void]$expectedDirNames.Add($dir.Name)
    $linkPath = Join-Path $LocalSteamDir $dir.Name
    $lowerName = $dir.Name.ToLowerInvariant()

    if ($existingItems.ContainsKey($lowerName)) {
        $existing = $existingItems[$lowerName]
        if ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            $currentTarget = ($existing.Target | Select-Object -First 1)
            if (($existing.Attributes -band [System.IO.FileAttributes]::Directory) -and ($currentTarget -ieq $dir.FullName)) {
                continue
            }
            Remove-ReparsePoint -Item $existing
        } elseif ($ReplaceLocalStaticItems) {
            Write-Log "Replacing local static directory with symlink: $linkPath"
            Remove-Item -LiteralPath $existing.FullName -Recurse -Force
        } else {
            Write-Log "Skipping '$linkPath' because a real local directory already exists." "WARN"
            continue
        }
    }

    New-Item -ItemType SymbolicLink -Path $linkPath -Target $dir.FullName -Force | Out-Null
    $linkedDirs++
}

# 7. Sync root files (copy steam.exe locally; symlink all other non-excluded files)
$linkedFiles = 0
$expectedFileNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

foreach ($file in $sourceFiles) {
    if (Test-IsExcludedRootFile -FileName $file.Name) {
        continue
    }
    [void]$expectedFileNames.Add($file.Name)
    $destPath = Join-Path $LocalSteamDir $file.Name
    $lowerName = $file.Name.ToLowerInvariant()

    if ($file.Name -ieq "steam.exe") {
        if (Copy-FileIfChanged -SourceFile $file -DestPath $destPath) {
            Write-Log "Synced local steam.exe from host ($($file.Length) bytes)."
        }
        continue
    }

    if ($existingItems.ContainsKey($lowerName)) {
        $existing = $existingItems[$lowerName]
        if ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            $currentTarget = ($existing.Target | Select-Object -First 1)
            if ((-not ($existing.Attributes -band [System.IO.FileAttributes]::Directory)) -and ($currentTarget -ieq $file.FullName)) {
                continue
            }
            Remove-ReparsePoint -Item $existing
        } elseif ($ReplaceLocalStaticItems) {
            if ($existing.Attributes -band [System.IO.FileAttributes]::Directory) {
                Remove-Item -LiteralPath $existing.FullName -Recurse -Force
            } else {
                Remove-Item -LiteralPath $existing.FullName -Force
            }
        } else {
            Write-Log "Skipping '$destPath' because a real local file already exists." "WARN"
            continue
        }
    }

    New-Item -ItemType SymbolicLink -Path $destPath -Target $file.FullName -Force | Out-Null
    $linkedFiles++
}

# 8. Prune stale symlinks in LocalSteamDir that no longer exist on Z:\Steam
$prunedCount = 0
foreach ($kv in $existingItems.GetEnumerator()) {
    $item = $kv.Value
    if (-not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        continue
    }
    # Check both sets so an item that switched between file and directory in Steps 6/7 is never deleted here
    if ((-not $expectedDirNames.Contains($item.Name)) -and (-not $expectedFileNames.Contains($item.Name))) {
        Remove-ReparsePoint -Item $item
        $prunedCount++
        $kind = if ($item.Attributes -band [System.IO.FileAttributes]::Directory) { "directory" } else { "file" }
        Write-Log "Removed stale $kind symlink: $($item.FullName)"
    }
}

Write-Log "Client sync summary: $linkedDirs dir(s) linked, $linkedFiles file(s) linked, $prunedCount stale symlink(s) pruned."

# 9. Sync package\steam_client_*.{manifest,installed} locally (writable, ~520 KB; skip *.zip* archives)
$localPkgDir = Join-Path $LocalSteamDir "package"
Ensure-Directory -Path $localPkgDir

$validPkgNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$copiedManifests = 0
foreach ($mf in $sourcePkgManifests) {
    [void]$validPkgNames.Add($mf.Name)
    $destMf = Join-Path $localPkgDir $mf.Name
    if (Copy-FileIfChanged -SourceFile $mf -DestPath $destMf) {
        $copiedManifests++
    }
}

foreach ($localMf in @(Get-ChildItem -LiteralPath $localPkgDir -File -ErrorAction SilentlyContinue)) {
    if ($pkgEnumerated -and ($validPkgNames.Count -gt 0) -and
        ($localMf.Name -like "steam_client_*.manifest" -or $localMf.Name -like "steam_client_*.installed") -and
        (-not $validPkgNames.Contains($localMf.Name))) {
        Remove-Item -LiteralPath $localMf.FullName -Force
        Write-Log "Removed stale package manifest: $($localMf.Name)"
    } elseif ($ReplaceLocalStaticItems -and ($localMf.Name -like "*.zip*")) {
        Remove-Item -LiteralPath $localMf.FullName -Force
    }
}
if ($copiedManifests -gt 0) {
    Write-Log "Updated $copiedManifests package manifest file(s) in '$localPkgDir'."
}

# 10. Write local steam.cfg so Steam does not attempt to self-update over read-only symlinks
$steamCfgPath = Join-Path $LocalSteamDir "steam.cfg"
$steamCfgContent = "BootStrapperInhibitAll=enable`r`nBootStrapperForceSelfUpdate=disable`r`n"
Write-Utf8NoBom -Path $steamCfgPath -Content $steamCfgContent

# 11. Ensure registry keys, steam:// protocol handler, shortcuts, and Steam Client Service
Ensure-SteamRegistryAndIntegration -SteamDir $LocalSteamDir -SteamExePath $localSteamExe

# 12. Restart Steam if it was previously running and caller requested restart
if ($wasSteamRunning -and $RestartSteam -and (Test-Path -LiteralPath $localSteamExe)) {
    Write-Log "Restarting Steam..."
    Start-Process -FilePath $localSteamExe
}

Write-Log "Done! Host Steam client is synced to '$LocalSteamDir'."
